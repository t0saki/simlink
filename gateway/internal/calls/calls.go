// Package calls runs voice calls: it turns the module's call events into
// call records, lets paired devices claim, answer, decline and place calls
// over call channels (docs/transport.md section 6, docs/api.md section 6),
// bridges audio between the module and the channel that owns the call, and
// backs the HTTP call-control endpoints of docs/api.md 3.8.
//
// One Manager drives one module, which has at most one call at a time.
// Each call is a small actor: one goroutine owns its state and runs the
// work posted to it, so modem events, channel messages, HTTP requests and
// timers are applied one at a time and in order. Nothing that can take
// long runs on that goroutine: Dial, Answer and Hangup on the module (which
// the real driver may hold for several seconds) run in their own goroutines
// and report back by posting to the actor; audio runs in its own goroutine
// and never waits for a channel.
//
// All state changes go through core (CreateCall, UpdateCall,
// MarkCallAnswered, EndCall), which appends call.upsert, publishes the
// "call" stream event and fires the VoIP and missed-call pushes.
package calls

import (
	"context"
	"errors"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"

	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/numbers"
	"simlink/gateway/internal/store"
)

// Config holds the tunables. Zero values mean the default.
type Config struct {
	// Grace is how long a call outlives the channel that owns it, waiting
	// for the app to re-attach (transport.md 6.4). Default 10 s.
	Grace time.Duration
	// Liveness is how long a channel may stay silent before it is
	// considered dead (transport.md 6.2). Default 15 s.
	Liveness time.Duration
	// ReleaseTimeout bounds the wait for the module to confirm that a call
	// we ended is gone before the next call may start. Default 10 s.
	ReleaseTimeout time.Duration
	// ModemTimeout bounds a Dial or Answer, including any pause the driver
	// enforces after the previous call. Default 45 s.
	ModemTimeout time.Duration
	// HangupTimeout bounds a Hangup on the module. Default 10 s.
	HangupTimeout time.Duration
	// AudioQueue is how many downlink frames may wait for a slow channel
	// before frames are dropped. Default 10 (200 ms).
	AudioQueue int
	// Logger; default discards.
	Logger *slog.Logger
}

func (c Config) withDefaults() Config {
	def := func(d *time.Duration, v time.Duration) {
		if *d <= 0 {
			*d = v
		}
	}
	def(&c.Grace, 10*time.Second)
	def(&c.Liveness, 15*time.Second)
	def(&c.ReleaseTimeout, 10*time.Second)
	def(&c.ModemTimeout, 45*time.Second)
	def(&c.HangupTimeout, 10*time.Second)
	if c.AudioQueue <= 0 {
		c.AudioQueue = 10
	}
	if c.Logger == nil {
		c.Logger = slog.New(slog.DiscardHandler)
	}
	return c
}

// errGone means a call's actor has finished; its record is final.
var errGone = errors.New("calls: call already released")

// Manager orchestrates calls. Create it with New and run it with Run. It
// implements core.CallController and callconn.Handler.
type Manager struct {
	svc *core.Service
	mdm modem.Modem
	cfg Config
	log *slog.Logger

	inbox   *mailbox      // modem events, applied by Run in order
	ready   chan struct{} // closed once Run has settled leftovers
	stopped chan struct{} // closed when Run has returned
	running atomic.Bool

	// bg is the context for work that must outlive any one request: modem
	// operations, store writes from timers, audio. It ends after Run.
	bg       context.Context
	bgCancel context.CancelFunc
	wgMu     sync.Mutex // orders goBG against shutdown's Wait
	wgClosed bool
	wg       sync.WaitGroup

	mu      sync.Mutex
	cur     *call // the call the module has (or is about to have)
	pending *pendingRing
	chans   map[*channel]struct{}
	closed  bool
}

// pendingRing is an incoming call the module reported while an outgoing
// call we accepted had not reached it yet; the module will refuse the dial,
// and the ring is taken up once that call is released.
type pendingRing struct {
	call modem.Call
	at   int64 // ms
}

var (
	_ core.CallController = (*Manager)(nil)
	_ callconn.Handler    = (*Manager)(nil)
)

// New creates the manager and registers it with svc as the receiver of the
// module's call events and as the HTTP call controller. Events that arrive
// before Run starts are queued, so it is safe to start core's Run first.
func New(svc *core.Service, mdm modem.Modem, cfg Config) *Manager {
	cfg = cfg.withDefaults()
	m := &Manager{
		svc:     svc,
		mdm:     mdm,
		cfg:     cfg,
		log:     cfg.Logger,
		inbox:   newMailbox(),
		ready:   make(chan struct{}),
		stopped: make(chan struct{}),
		chans:   map[*channel]struct{}{},
	}
	m.bg, m.bgCancel = context.WithCancel(context.Background())
	svc.SetCallSink(m.onModemCall)
	svc.SetCallController(m)
	return m
}

// Run first closes call records an earlier run left unfinished, then
// applies the module's call events until ctx ends. On return the current
// call is ended (the module is hung up unless the call was still ringing
// unanswered), every channel is closed and the manager unregisters itself.
func (m *Manager) Run(ctx context.Context) error {
	if !m.running.CompareAndSwap(false, true) {
		return errors.New("calls: Run called twice")
	}
	defer m.shutdown()
	m.settleLeftovers(ctx)
	close(m.ready)
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-m.inbox.wake:
			for _, f := range m.inbox.take() {
				f()
			}
		}
	}
}

// settleLeftovers ends records still marked in progress. Nothing can be
// in progress across a restart: the module's call (if any) is reported
// afresh by the driver and gets a new record.
func (m *Manager) settleLeftovers(ctx context.Context) {
	live, err := m.svc.LiveCalls(ctx)
	if err != nil {
		if ctx.Err() == nil {
			m.log.Error("calls: cannot list unfinished calls", "err", err)
		}
		return
	}
	for _, rec := range live {
		res := leftoverResult(rec)
		if _, err := m.svc.EndCall(ctx, rec.ID, res); err != nil && !errors.Is(err, core.ErrCallEnded) {
			m.log.Error("calls: cannot close unfinished call", "call", rec.ID, "err", err)
			continue
		}
		m.log.Info("calls: closed call left unfinished by an earlier run", "call", rec.ID, "result", res)
	}
}

// leftoverResult is the result for a record nobody is driving any more:
// answered if it was, missed for an incoming call (the caller did ring and
// the user should hear about it), failed for an outgoing one (the user did
// not cancel it).
func leftoverResult(rec store.Call) string {
	switch {
	case rec.AnswerTS != 0:
		return store.ResultAnswered
	case rec.Direction == store.DirIn:
		return store.ResultMissed
	default:
		return store.ResultFailed
	}
}

func (m *Manager) shutdown() {
	m.mu.Lock()
	m.closed = true
	c := m.cur
	chans := make([]*channel, 0, len(m.chans))
	for ch := range m.chans {
		chans = append(chans, ch)
	}
	m.mu.Unlock()
	m.svc.SetCallController(nil)

	if c != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		if err := c.exec(ctx, c.shutdown); err == nil {
			select {
			case <-c.exited:
			case <-ctx.Done():
				m.log.Warn("calls: call did not wind down in time", "call", c.id)
			}
		}
		cancel()
	}
	// Only now: the module's events for the call just wound up still have
	// a receiver (they go unread), so core does not log them as unhandled.
	m.svc.SetCallSink(nil)
	for _, ch := range chans {
		_ = ch.conn.Close(1001, "gateway shutting down")
	}
	m.wgMu.Lock()
	m.wgClosed = true
	m.wgMu.Unlock()
	done := make(chan struct{})
	go func() {
		m.wg.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(m.cfg.HangupTimeout + time.Second):
		m.log.Warn("calls: background work still running at shutdown")
	}
	m.bgCancel()
	close(m.stopped)
}

// goBG runs f in the background with the manager's lifetime context.
// After shutdown has started waiting, nothing new is started.
func (m *Manager) goBG(f func(ctx context.Context)) {
	m.wgMu.Lock()
	defer m.wgMu.Unlock()
	if m.wgClosed {
		return
	}
	m.wg.Add(1)
	go func() {
		defer m.wg.Done()
		f(m.bg)
	}()
}

// waitReady waits until Run has settled leftovers. It fails once the
// manager has stopped.
func (m *Manager) waitReady(ctx context.Context) error {
	select {
	case <-m.stopped:
		return core.ErrModemOffline
	default:
	}
	select {
	case <-m.ready:
	case <-m.stopped:
		return core.ErrModemOffline
	case <-ctx.Done():
		return ctx.Err()
	}
	m.mu.Lock()
	closed := m.closed
	m.mu.Unlock()
	if closed {
		return core.ErrModemOffline
	}
	return nil
}

// hangupModem asks the module to end its call, in the background.
func (m *Manager) hangupModem(why string) {
	m.goBG(func(ctx context.Context) {
		hctx, cancel := context.WithTimeout(ctx, m.cfg.HangupTimeout)
		defer cancel()
		if err := m.mdm.Hangup(hctx); err != nil {
			m.log.Warn("calls: module hangup failed", "why", why, "err", err)
		}
	})
}

// --- modem events ---

// onModemCall is the call sink: core's event loop calls it synchronously,
// so it only queues.
func (m *Manager) onModemCall(mc modem.Call) {
	at := m.svc.Now().UnixMilli()
	m.inbox.post(func() { m.dispatch(mc, at) })
}

// dispatch routes one module call event (on Run's goroutine). The module
// has a single call, so an event belongs to the current call when the
// directions match; a ringing call with no current call is a new one.
//
// It waits for the call to apply the event: the end of one call must have
// released the slot before the next event (possibly the next call ringing)
// is routed. The actor never waits for Run, so this cannot deadlock.
func (m *Manager) dispatch(mc modem.Call, at int64) {
	for {
		m.mu.Lock()
		c := m.cur
		if c == nil || c.incoming != mc.Incoming {
			m.dispatchLocked(c, mc, at) // unlocks
			return
		}
		m.mu.Unlock()
		if err := c.exec(m.bg, func() { c.onModem(mc, at) }); !errors.Is(err, errGone) {
			return
		}
		// Released meanwhile: route the event again.
	}
}

// dispatchLocked handles an event that is not for the current call. It
// is called with m.mu held and releases it.
func (m *Manager) dispatchLocked(c *call, mc modem.Call, at int64) {
	switch {
	case c == nil && mc.Incoming && mc.State == modem.CallRinging:
		if !m.closed {
			m.startIncomingLocked(mc, at)
		}
		m.mu.Unlock()
		return
	case c != nil && !c.incoming && mc.Incoming:
		// The module took an incoming call before our dial reached it.
		m.mu.Unlock()
		m.nextCallEvent(mc, at)
		return
	case c == nil && mc.State != modem.CallEnded:
		m.mu.Unlock()
		// A call nobody here placed or claimed (left over from before a
		// restart, or a confirmation that came after we gave up waiting).
		// Nobody can hear it, so release the module.
		m.log.Warn("calls: module has a call nobody owns; hanging up", "state", mc.State.String(), "incoming", mc.Incoming)
		m.hangupModem("orphan call")
		return
	}
	m.mu.Unlock()
	m.log.Debug("calls: ignoring module call event", "state", mc.State.String(), "incoming", mc.Incoming)
}

// nextCallEvent handles an event about a call the module has while the
// current call still holds the slot: our dial had not reached the module
// yet, or the module already ended the current call and we are finishing
// it. A ring is held back and taken up on release; if it ends first, it is
// recorded as missed.
func (m *Manager) nextCallEvent(mc modem.Call, at int64) {
	if !mc.Incoming {
		m.log.Warn("calls: unexpected outgoing call event for no call of ours", "state", mc.State.String())
		return
	}
	m.mu.Lock()
	switch mc.State {
	case modem.CallRinging:
		if m.pending == nil {
			m.pending = &pendingRing{call: mc, at: at}
		} else if mc.Number != "" {
			m.pending.call.Number = mc.Number
		}
		m.mu.Unlock()
		m.log.Info("calls: incoming call while the module is still taken; held back", "peer", numbers.Mask(numbers.Normalize(mc.Number)))
	case modem.CallEnded:
		p := m.pending
		m.pending = nil
		m.mu.Unlock()
		if p != nil {
			m.recordMissed(p, mc)
		}
	default:
		m.mu.Unlock()
		m.log.Warn("calls: unexpected incoming call state while the module is taken", "state", mc.State.String())
	}
}

// startIncomingLocked records a new ringing call and starts its actor.
// The record makes core send the VoIP pushes (docs/api.md 6.1 point 1).
func (m *Manager) startIncomingLocked(mc modem.Call, at int64) {
	rec, err := m.svc.CreateCall(m.bg, store.Call{ID: core.NewCallID(), Peer: mc.Number, Direction: store.DirIn, StartTS: at})
	if err != nil {
		m.log.Error("calls: cannot record incoming call; it will ring unclaimed", "err", err)
		return
	}
	c := newCall(m, rec.ID, true, mc.Number)
	c.phase = stateRinging
	c.modemHas = true
	m.cur = c
	c.start()
	m.log.Info("calls: incoming call", "call", rec.ID, "peer", numbers.Mask(rec.Peer))
}

// recordMissed records a call that rang and ended while the module was
// being claimed by an outgoing call of ours.
func (m *Manager) recordMissed(p *pendingRing, end modem.Call) {
	number := p.call.Number
	if number == "" {
		number = end.Number
	}
	now := m.svc.Now().UnixMilli()
	_, err := m.svc.CreateCall(m.bg, store.Call{ID: core.NewCallID(), Peer: number, Direction: store.DirIn,
		StartTS: p.at, EndTS: now, Result: store.ResultMissed})
	if err != nil {
		m.log.Error("calls: cannot record missed call", "err", err)
	}
}

// release frees the module slot once c is fully over, and takes up a ring
// that was held back.
func (m *Manager) release(c *call) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.cur != c {
		return
	}
	m.cur = nil
	if p := m.pending; p != nil {
		m.pending = nil
		if !m.closed {
			m.startIncomingLocked(p.call, p.at)
		}
	}
}

// --- lookups ---

// lookup returns the current call with this id, or else its record, which
// is made final if nothing drives it any more. It holds the lock across
// the store access so a call being created at the same moment cannot be
// mistaken for a leftover.
func (m *Manager) lookup(ctx context.Context, id string) (*call, store.Call, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if c := m.cur; c != nil && c.id == id {
		return c, store.Call{}, nil
	}
	rec, err := m.svc.GetCall(ctx, id)
	if err != nil {
		return nil, store.Call{}, err
	}
	if rec.Live() {
		rec, err = m.endOrphanLocked(ctx, rec)
	}
	return nil, rec, err
}

// endOrphanLocked closes a record that claims to be in progress although
// no call drives it.
func (m *Manager) endOrphanLocked(ctx context.Context, rec store.Call) (store.Call, error) {
	res := leftoverResult(rec)
	out, err := m.svc.EndCall(ctx, rec.ID, res)
	if errors.Is(err, core.ErrCallEnded) {
		return m.svc.GetCall(ctx, rec.ID)
	}
	if err != nil {
		return store.Call{}, err
	}
	m.log.Warn("calls: closed a call record nothing was driving", "call", rec.ID, "result", res)
	return out, nil
}

// withCall runs f on the current call with this id, or returns its final
// record when there is no such call (any more).
func (m *Manager) withCall(ctx context.Context, id string, f func(c *call)) (rec store.Call, live bool, err error) {
	if err := m.waitReady(ctx); err != nil {
		return store.Call{}, false, err
	}
	for range 2 {
		c, rec, err := m.lookup(ctx, id)
		if err != nil || c == nil {
			return rec, false, err
		}
		err = c.exec(ctx, func() { f(c) })
		if !errors.Is(err, errGone) {
			return store.Call{}, err == nil, err
		}
		// The call was released while we waited: its record is final now.
	}
	_, rec, err = m.lookup(ctx, id)
	return rec, false, err
}

// CurrentCall returns the id of the call holding the module, or "" when
// a new call may start. A call that has ended keeps the module until the
// module confirms the end (at most Config.ReleaseTimeout), so a dial in
// that moment is refused with busy.
func (m *Manager) CurrentCall() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.cur == nil {
		return ""
	}
	return m.cur.id
}

// DropDevice closes every call channel of a device, e.g. right after it
// was unpaired or revoked (core.Service.SetUnpairHook): a plaintext
// WebSocket authenticated before the revocation would otherwise stay
// open. A call it owned then runs into the grace period and ends.
func (m *Manager) DropDevice(deviceID string) {
	m.mu.Lock()
	var drop []*channel
	for ch := range m.chans {
		if ch.dev == deviceID {
			drop = append(drop, ch)
		}
	}
	m.mu.Unlock()
	for _, ch := range drop {
		_ = ch.conn.Close(closePolicy, "device unpaired")
	}
}

// --- core.CallController ---

// Ready answers POST /v1/calls/{id}/ready for a call in progress: the
// channel state, or "ended" with answered_elsewhere for a device other
// than the one that took the call. It never acts on the call.
func (m *Manager) Ready(ctx context.Context, deviceID, callID string) (string, string, error) {
	var st, res string
	rec, live, err := m.withCall(ctx, callID, func(c *call) { st, res = c.readyState(deviceID) })
	if err != nil {
		return "", "", err
	}
	if !live {
		return stateEnded, rec.Result, nil
	}
	return st, res, nil
}

// Reject declines a ringing incoming call (result "rejected"). A call that
// is already being answered or was answered, and any outgoing call, is a
// conflict; a finished one is fine (idempotent).
func (m *Manager) Reject(ctx context.Context, deviceID, callID string) error {
	var cerr error
	_, _, err := m.withCall(ctx, callID, func(c *call) { cerr = c.reject(deviceID) })
	if err != nil {
		return err
	}
	return cerr
}

// Hangup ends the call in whatever phase it is (docs/api.md 3.8). Core has
// already refused devices that do not own the call.
func (m *Manager) Hangup(ctx context.Context, deviceID, callID string) error {
	_, _, err := m.withCall(ctx, callID, func(c *call) { c.hangupHTTP(deviceID) })
	return err
}
