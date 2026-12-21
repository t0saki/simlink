// Package sim is an in-memory modem.Modem for tests and development. It
// behaves like the ec20 driver as seen from above (same events, same errors,
// one call at a time, 20 ms audio) and has a control API to make things
// happen: incoming SMS as real PDUs, incoming calls, status changes.
//
// Outgoing calls follow the Python mock's convention, by the dialled
// number's last four digits:
//
//	…0000  far end rings, then is busy (alerting at 1.5 s, busy at 2 s)
//	…0001  far end rings and never answers (no answer after NoAnswerAfter)
//	other  alerting at 1.5 s, answered at 4 s
package sim

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"sort"
	"strings"
	"sync"
	"time"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/pdu"
)

// Options configure a Sim. Zero values pick the defaults.
type Options struct {
	Logger *slog.Logger
	// TimeScale multiplies every scripted call delay (not the 20 ms audio
	// clock). 1 is real time; tests use something like 0.01. Default 1.
	TimeScale float64
	// ScanInterval is how often stored parts are announced again, as the
	// real driver's periodic scan does. Default 30 s; negative disables.
	ScanInterval time.Duration
	// NoAnswerAfter is when a …0001 call gives up. Default 45 s (scaled).
	NoAnswerAfter time.Duration
	// SendDelay is how long the network takes to accept one SMS part.
	// Default 400 ms (scaled), as measured on the real module.
	SendDelay time.Duration
	// Echo starts in echo mode: downlink is the uplink delayed by EchoDelay.
	Echo      bool
	EchoDelay time.Duration // default 1 s
	// Offline starts the module offline.
	Offline bool
}

// SentSMS is a message the Sim was asked to send.
type SentSMS struct {
	To    string
	Text  string
	Parts [][]byte // the SMS-SUBMIT PDUs, SMSC prefix included
	At    time.Time
}

// Sim is the simulated module. All methods are safe for concurrent use.
type Sim struct {
	opts   Options
	log    *slog.Logger
	events *eventQueue
	stop   chan struct{}
	wg     sync.WaitGroup
	closed sync.Once

	mu      sync.Mutex
	status  modem.Status
	call    *simCall
	store   map[string]map[int][]byte
	sent    []SentSMS
	sendErr error
	echo    bool
	ref     uint8
	dtmf    strings.Builder
}

type simCall struct {
	call   modem.Call
	timers []*time.Timer
	audio  *audio
}

var _ modem.Modem = (*Sim)(nil)

// New starts a Sim, online with IMS registered unless Options.Offline.
func New(opts Options) *Sim {
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.DiscardHandler)
	}
	if opts.TimeScale <= 0 {
		opts.TimeScale = 1
	}
	if opts.ScanInterval == 0 {
		opts.ScanInterval = 30 * time.Second
	}
	if opts.NoAnswerAfter <= 0 {
		opts.NoAnswerAfter = 45 * time.Second
	}
	if opts.SendDelay <= 0 {
		opts.SendDelay = 400 * time.Millisecond
	}
	if opts.EchoDelay <= 0 {
		opts.EchoDelay = time.Second
	}
	s := &Sim{
		opts:   opts,
		log:    opts.Logger,
		events: newEventQueue(),
		stop:   make(chan struct{}),
		store:  map[string]map[int][]byte{"ME": {}, "SM": {}},
		echo:   opts.Echo,
		status: modem.Status{
			Online: true, Operator: "EXAMPLE MOBILE", RAT: "LTE", SignalBars: 4,
			IMSRegistered: true, SMSUsed: 0, SMSTotal: 255,
		},
	}
	if opts.Offline {
		s.status.Online, s.status.IMSRegistered = false, false
	}
	go s.events.run(s.stop)
	if opts.ScanInterval > 0 {
		s.wg.Add(1)
		go s.rescan()
	}
	return s
}

func (s *Sim) scaled(d time.Duration) time.Duration {
	return time.Duration(float64(d) * s.opts.TimeScale)
}

func (s *Sim) Events() <-chan modem.Event { return s.events.out }

func (s *Sim) Status() modem.Status {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.status
}

// Close ends any call and closes Events.
func (s *Sim) Close() error {
	s.closed.Do(func() {
		s.mu.Lock()
		if c := s.call; c != nil {
			s.endLocked(c, modem.EndModemLost, "closed")
		}
		s.mu.Unlock()
		close(s.stop)
		s.wg.Wait()
		<-s.events.done
	})
	return nil
}

func (s *Sim) setStatusLocked(fn func(*modem.Status)) {
	old := s.status
	fn(&s.status)
	if s.status != old {
		s.events.push(modem.StatusEvent{Status: s.status})
	}
}

// SetOnline switches registration. Going offline ends a call as the real
// module losing its port would.
func (s *Sim) SetOnline(online bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !online && s.call != nil {
		s.endLocked(s.call, modem.EndModemLost, "offline")
	}
	s.setStatusLocked(func(st *modem.Status) {
		st.Online = online
		if !online {
			st.IMSRegistered = false
		}
	})
}

// SetIMS switches VoLTE registration; without it calls fail with ErrOffline.
func (s *Sim) SetIMS(registered bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.setStatusLocked(func(st *modem.Status) { st.IMSRegistered = registered })
}

// SetSignal sets the signal bars (0–5, -1 unknown).
func (s *Sim) SetSignal(bars int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.setStatusLocked(func(st *modem.Status) { st.SignalBars = bars })
}

// SetEcho switches the downlink between a 440 Hz tone and the delayed uplink.
func (s *Sim) SetEcho(on bool) {
	s.mu.Lock()
	s.echo = on
	s.mu.Unlock()
}

// FailSMS makes every following SendSMS fail with err; nil restores success.
func (s *Sim) FailSMS(err error) {
	s.mu.Lock()
	s.sendErr = err
	s.mu.Unlock()
}

// Sent returns the messages sent so far.
func (s *Sim) Sent() []SentSMS {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]SentSMS(nil), s.sent...)
}

// DTMF returns the digits sent into calls so far.
func (s *Sim) DTMF() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.dtmf.String()
}

// Stored returns the parts held in simulated storage.
func (s *Sim) Stored() []modem.SMSPart {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.storedLocked()
}

func (s *Sim) storedLocked() []modem.SMSPart {
	var out []modem.SMSPart
	for _, name := range []string{"SM", "ME"} {
		idx := make([]int, 0, len(s.store[name]))
		for i := range s.store[name] {
			idx = append(idx, i)
		}
		sort.Ints(idx)
		for _, i := range idx {
			out = append(out, modem.SMSPart{Store: name, Index: i, PDU: append([]byte(nil), s.store[name][i]...)})
		}
	}
	return out
}

func (s *Sim) countLocked() {
	n := len(s.store["ME"])
	s.setStatusLocked(func(st *modem.Status) { st.SMSUsed = n })
}

// SMSOptions shape an injected message.
type SMSOptions struct {
	Time    time.Time // service centre time stamp; default now
	Store   string    // "ME" (default) or "SM"
	Reverse bool      // the last part arrives first, as seen on the real module
}

// InjectSMS delivers a message from a number or alphanumeric sender. Long
// text arrives as several real SMS-DELIVER parts; each one is stored and
// announced on its own, like +CMTI followed by a scan.
func (s *Sim) InjectSMS(from, text string, o SMSOptions) ([]modem.SMSPart, error) {
	if o.Time.IsZero() {
		o.Time = time.Now()
	}
	if o.Store == "" {
		o.Store = "ME"
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	st, ok := s.store[o.Store]
	if !ok {
		return nil, fmt.Errorf("sim: unknown store %q", o.Store)
	}
	s.ref++
	pdus, err := pdu.EncodeDeliver(pdu.DeliverParams{SMSC: "+8613800100500", From: from, Text: text, Time: o.Time, Ref: s.ref})
	if err != nil {
		return nil, err
	}
	if o.Reverse {
		for i, j := 0, len(pdus)-1; i < j; i, j = i+1, j-1 {
			pdus[i], pdus[j] = pdus[j], pdus[i]
		}
	}
	var parts []modem.SMSPart
	for _, p := range pdus {
		idx := 0
		for {
			if _, used := st[idx]; !used {
				break
			}
			idx++
		}
		st[idx] = p
		parts = append(parts, modem.SMSPart{Store: o.Store, Index: idx, PDU: append([]byte(nil), p...)})
		s.events.push(modem.SMSEvent{Parts: s.storedLocked()})
	}
	s.countLocked()
	return parts, nil
}

func (s *Sim) rescan() {
	defer s.wg.Done()
	t := time.NewTicker(s.opts.ScanInterval)
	defer t.Stop()
	for {
		select {
		case <-s.stop:
			return
		case <-t.C:
		}
		s.mu.Lock()
		if parts := s.storedLocked(); len(parts) > 0 && s.status.Online {
			s.events.push(modem.SMSEvent{Parts: parts})
		}
		s.mu.Unlock()
	}
}

func (s *Sim) SendSMS(ctx context.Context, to, text string) error {
	s.mu.Lock()
	online, failure := s.status.Online, s.sendErr
	s.ref++
	ref := s.ref
	s.mu.Unlock()
	if !online {
		return modem.ErrOffline
	}
	parts, err := pdu.EncodeSubmit(to, text, ref)
	if err != nil {
		return fmt.Errorf("sim: %w", err)
	}
	pdus := make([][]byte, len(parts))
	for i := range parts {
		select {
		case <-ctx.Done():
			return fmt.Errorf("sim: sms part %d of %d not sent: %w", i+1, len(parts), ctx.Err())
		case <-time.After(s.scaled(s.opts.SendDelay)):
		}
		if failure != nil {
			return fmt.Errorf("sim: sms part %d of %d failed: %w", i+1, len(parts), failure)
		}
		pdus[i] = parts[i].PDU
	}
	s.mu.Lock()
	s.sent = append(s.sent, SentSMS{To: to, Text: text, Parts: pdus, At: time.Now()})
	s.mu.Unlock()
	return nil
}

// DeleteSMS removes p if its slot still holds p.PDU, like the real driver.
func (s *Sim) DeleteSMS(ctx context.Context, p modem.SMSPart) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	st, ok := s.store[p.Store]
	if !ok || p.Index < 0 || len(p.PDU) == 0 {
		return errors.New("sim: invalid SMS location")
	}
	if held, ok := st[p.Index]; !ok || !bytes.Equal(held, p.PDU) {
		return nil // empty, or refilled with another message since p was listed
	}
	delete(st, p.Index)
	s.countLocked()
	return nil
}

func validNumber(n string) bool {
	if n == "" || len(n) > 40 {
		return false
	}
	for i := 0; i < len(n); i++ {
		c := n[i]
		if (c < '0' || c > '9') && c != '+' && c != '*' && c != '#' {
			return false
		}
	}
	return true
}

// emitLocked announces c's current state.
func (s *Sim) emitLocked(c *simCall) {
	s.events.push(modem.CallEvent{Call: c.call})
}

// after runs fn under the lock in d (scaled), unless c is no longer the
// current call by then.
func (s *Sim) afterLocked(c *simCall, d time.Duration, fn func()) {
	c.timers = append(c.timers, time.AfterFunc(s.scaled(d), func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.call == c {
			fn()
		}
	}))
}

func (s *Sim) newCallLocked(c modem.Call) *simCall {
	sc := &simCall{call: c}
	s.call = sc
	s.setStatusLocked(func(st *modem.Status) { st.InCall = true })
	return sc
}

func (s *Sim) endLocked(c *simCall, reason modem.EndReason, detail string) {
	if s.call != c {
		return
	}
	for _, t := range c.timers {
		t.Stop()
	}
	if c.audio != nil {
		c.audio.close()
		c.audio = nil
	}
	c.call.State = modem.CallEnded
	c.call.Reason = reason
	c.call.Detail = detail
	s.emitLocked(c)
	s.call = nil
	s.setStatusLocked(func(st *modem.Status) { st.InCall = false })
	s.log.Info("sim: call ended", "reason", reason.String())
}

func (s *Sim) setStateLocked(c *simCall, st modem.CallState) {
	c.call.State = st
	if st == modem.CallActive {
		c.call.WasActive = true
	}
	if c.audio != nil {
		c.audio.setState(st)
	}
	s.emitLocked(c)
}

func (s *Sim) Dial(ctx context.Context, number string) error {
	if !validNumber(number) {
		return errors.New("sim: invalid number")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.status.Online || !s.status.IMSRegistered {
		return modem.ErrOffline
	}
	if s.call != nil {
		return modem.ErrBusy
	}
	c := s.newCallLocked(modem.Call{State: modem.CallDialing, Number: number})
	c.audio = s.newAudio(modem.CallDialing)
	s.emitLocked(c)
	s.afterLocked(c, 1500*time.Millisecond, func() { s.setStateLocked(c, modem.CallAlerting) })
	switch {
	case strings.HasSuffix(number, "0000"):
		s.afterLocked(c, 2*time.Second, func() { s.endLocked(c, modem.EndBusy, "BUSY") })
	case strings.HasSuffix(number, "0001"):
		s.afterLocked(c, s.opts.NoAnswerAfter, func() { s.endLocked(c, modem.EndNoAnswer, "NO ANSWER") })
	default:
		s.afterLocked(c, 4*time.Second, func() { s.setStateLocked(c, modem.CallActive) })
	}
	return nil
}

// IncomingCall rings with number ("" for a withheld one). If nobody answers
// within ring, the caller gives up (EndRemote). It fails with ErrBusy
// during another call and ErrOffline without network or IMS.
func (s *Sim) IncomingCall(number string, ring time.Duration) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.status.Online || !s.status.IMSRegistered {
		return modem.ErrOffline
	}
	if s.call != nil {
		return modem.ErrBusy
	}
	c := s.newCallLocked(modem.Call{State: modem.CallRinging, Incoming: true, Number: number})
	s.emitLocked(c)
	s.afterLocked(c, ring, func() {
		if c.call.State == modem.CallRinging {
			s.endLocked(c, modem.EndRemote, "NO CARRIER")
		}
	})
	return nil
}

// RemoteHangup makes the far end hang up the current call.
func (s *Sim) RemoteHangup() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.call == nil {
		return modem.ErrNoCall
	}
	s.endLocked(s.call, modem.EndRemote, "NO CARRIER")
	return nil
}

func (s *Sim) Answer(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	c := s.call
	if c == nil || !c.call.Incoming {
		return modem.ErrNoCall
	}
	if c.call.State == modem.CallActive {
		return nil
	}
	c.audio = s.newAudio(modem.CallActive)
	s.setStateLocked(c, modem.CallActive)
	return nil
}

func (s *Sim) Hangup(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.call != nil {
		s.endLocked(s.call, modem.EndLocal, "local")
	}
	return nil
}

func (s *Sim) SendDTMF(ctx context.Context, digits string) error {
	for i := 0; i < len(digits); i++ {
		if !strings.ContainsRune("0123456789*#", rune(digits[i])) {
			return errors.New("sim: invalid DTMF digit")
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.call == nil || s.call.call.State != modem.CallActive {
		return modem.ErrNoCall
	}
	s.dtmf.WriteString(digits)
	return nil
}

func (s *Sim) currentAudio() *audio {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.call == nil {
		return nil
	}
	return s.call.audio
}

func (s *Sim) ReadAudio(ctx context.Context) (modem.Frame, error) {
	a := s.currentAudio()
	if a == nil {
		return modem.Frame{}, modem.ErrNoCall
	}
	return a.read(ctx)
}

func (s *Sim) WriteAudio(f modem.Frame) {
	if a := s.currentAudio(); a != nil {
		a.write(f)
	}
}

// audio generates one call's downlink on a real 20 ms clock.
type audio struct {
	s     *Sim
	down  chan modem.Frame
	done  chan struct{}
	once  sync.Once
	mu    sync.Mutex
	state modem.CallState
	up    []stamped // uplink frames kept for echo
}

type stamped struct {
	at time.Time
	f  modem.Frame
}

const downBuffer = 50

func (s *Sim) newAudio(st modem.CallState) *audio {
	a := &audio{s: s, down: make(chan modem.Frame, downBuffer), done: make(chan struct{}), state: st}
	go a.run()
	return a
}

func (a *audio) setState(st modem.CallState) {
	a.mu.Lock()
	a.state = st
	a.mu.Unlock()
}

func (a *audio) close() { a.once.Do(func() { close(a.done) }) }

func (a *audio) read(ctx context.Context) (modem.Frame, error) {
	select {
	case f := <-a.down:
		return f, nil
	case <-a.done:
		return modem.Frame{}, modem.ErrNoCall
	case <-ctx.Done():
		return modem.Frame{}, ctx.Err()
	}
}

func (a *audio) write(f modem.Frame) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.up = append(a.up, stamped{time.Now(), f})
	if over := len(a.up) - 5*downBuffer; over > 0 {
		a.up = a.up[over:]
	}
}

func (a *audio) run() {
	t := time.NewTicker(20 * time.Millisecond)
	defer t.Stop()
	var n int // samples generated, for continuous phase
	for {
		select {
		case <-a.done:
			return
		case now := <-t.C:
			f := a.frame(now, n)
			n += len(f)
			select {
			case a.down <- f:
			default: // reader is slow: drop the oldest
				select {
				case <-a.down:
				default:
				}
				a.down <- f
			}
		}
	}
}

func tone(f *modem.Frame, hz float64, start int, amp float64) {
	for i := range f {
		f[i] = int16(amp * math.Sin(2*math.Pi*hz*float64(start+i)/8000))
	}
}

// frame builds the downlink for the current state: silence while dialling,
// a 450 Hz ringback (1 s on, 4 s off) while alerting, then a 440 Hz tone or,
// in echo mode, what was written EchoDelay ago.
func (a *audio) frame(now time.Time, n int) modem.Frame {
	a.s.mu.Lock()
	echo, delay := a.s.echo, a.s.opts.EchoDelay
	a.s.mu.Unlock()
	a.mu.Lock()
	defer a.mu.Unlock()
	var f modem.Frame
	switch a.state {
	case modem.CallAlerting:
		if (n/8000)%5 == 0 {
			tone(&f, 450, n, 6000)
		}
	case modem.CallActive:
		if !echo {
			tone(&f, 440, n, 8000)
			return f
		}
		// One due frame per tick; if a backlog built up, skip to the
		// newest frames so the delay stays at EchoDelay.
		cut := now.Add(-delay)
		due := 0
		for due < len(a.up) && !a.up[due].at.After(cut) {
			due++
		}
		if due == 0 {
			return f
		}
		if due > 5 {
			a.up = a.up[due-1:]
		}
		f = a.up[0].f
		a.up = a.up[1:]
	}
	return f
}
