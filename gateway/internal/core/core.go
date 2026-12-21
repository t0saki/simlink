// Package core is the gateway's business logic behind docs/api.md: pairing
// and devices, the change log and sync, sending and receiving SMS, call
// records, the event hub and the hooks for push notifications and call
// control. HTTP lives in package httpapi, call orchestration in package
// calls, APNs in package push; core defines the small interfaces they plug
// into.
//
// Service.Run is the only reader of modem.Events().
package core

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/store"
)

// Config holds the service's tunables. Zero values mean the default.
type Config struct {
	SMSMaxChars        int           // limits.sms_max_chars, Unicode code points; default 1000
	BlockEmergency     bool          // refuse to dial emergency numbers (6.3); default false
	PairingCodeTTL     time.Duration // default 10 min
	ReassemblyTimeout  time.Duration // deliver an incomplete long SMS this long after its last part; default 2 min
	SendTimeout        time.Duration // give up waiting for the module to send one SMS; default 3 min
	SendDrain          time.Duration // on shutdown, let an SMS being sent finish for this long; default 8 s (the daemon waits 10 s for core)
	ClientIDRetention  time.Duration // send idempotency keys; default 30 days, never below 7 days
	TombstoneRetention time.Duration // delete markers in the change log; default 90 days
	PairPerMinute      int           // pairing attempts per source per minute; default 5
	SendPerMinute      int           // new outgoing SMS per device per minute; default 30
	SyncCoalesce       time.Duration // merge sync events within this window; default 100 ms
	StreamBuffer       int           // events buffered per stream; default 64
	Version            string        // reported in /v1/status
}

func (c Config) withDefaults() Config {
	def := func(d *time.Duration, v time.Duration) {
		if *d <= 0 {
			*d = v
		}
	}
	if c.SMSMaxChars <= 0 {
		c.SMSMaxChars = 1000
	}
	def(&c.PairingCodeTTL, 10*time.Minute)
	def(&c.ReassemblyTimeout, 2*time.Minute)
	def(&c.SendTimeout, 3*time.Minute)
	def(&c.SendDrain, 8*time.Second)
	def(&c.ClientIDRetention, 30*24*time.Hour)
	if c.ClientIDRetention < 7*24*time.Hour {
		c.ClientIDRetention = 7 * 24 * time.Hour // docs/api.md 3.4: at least 7 days
	}
	def(&c.TombstoneRetention, 90*24*time.Hour)
	if c.PairPerMinute <= 0 {
		c.PairPerMinute = 5
	}
	if c.SendPerMinute <= 0 {
		c.SendPerMinute = 30
	}
	def(&c.SyncCoalesce, 100*time.Millisecond)
	if c.StreamBuffer <= 0 {
		c.StreamBuffer = 64
	}
	return c
}

// Deps are the service's collaborators. Store and Modem are required.
type Deps struct {
	Store    *store.Store
	Modem    modem.Modem
	Clock    modem.Clock    // nil: system clock
	Logger   *slog.Logger   // nil: discard
	Notifier Notifier       // nil: no pushes
	Calls    CallController // nil: see CallReady and friends; can be set later
}

type systemClock struct{}

func (systemClock) Now() time.Time { return time.Now() }

// Service is the gateway core. Create it with New, then call Run.
type Service struct {
	st    *store.Store
	mdm   modem.Modem
	clock modem.Clock
	log   *slog.Logger
	cfg   Config
	hub   *Hub

	notifier atomic.Pointer[Notifier]
	calls    atomic.Pointer[CallController]
	callSink atomic.Pointer[func(modem.Call)]
	unpaired atomic.Pointer[func(deviceID string, staticKey []byte)]

	statusMu sync.Mutex
	status   modem.Status

	pairLimit *rateLimiter
	sendLimit *rateLimiter

	sendWake chan struct{}
	notifyQ  chan func(context.Context)
	running  atomic.Bool
	bg       sync.WaitGroup
	bgCtx    context.Context
	bgCancel context.CancelFunc

	seenMu sync.Mutex
	seen   map[string]int64 // device id → last_seen written, to throttle writes
}

// New creates the service. It also repairs what an earlier run left
// behind: outgoing messages still queued or sending are marked failed. A
// message that was sending may or may not have gone out, and a duplicate
// SMS is worse than a visible failure; one still queued was never handed
// to the module, and sending it late after a restart would surprise.
func New(ctx context.Context, d Deps, cfg Config) (*Service, error) {
	if d.Store == nil || d.Modem == nil {
		return nil, errors.New("core: Store and Modem are required")
	}
	cfg = cfg.withDefaults()
	s := &Service{
		st:        d.Store,
		mdm:       d.Modem,
		clock:     d.Clock,
		log:       d.Logger,
		cfg:       cfg,
		hub:       NewHub(cfg.SyncCoalesce, cfg.StreamBuffer),
		sendWake:  make(chan struct{}, 1),
		notifyQ:   make(chan func(context.Context), 256),
		seen:      map[string]int64{},
		pairLimit: newRateLimiter(cfg.PairPerMinute, time.Minute),
		sendLimit: newRateLimiter(cfg.SendPerMinute, time.Minute),
	}
	if s.clock == nil {
		s.clock = systemClock{}
	}
	if s.log == nil {
		s.log = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	s.st.SetClock(s.clock.Now)
	s.bgCtx, s.bgCancel = context.WithCancel(context.Background())
	s.goBG(s.runNotifications)
	if d.Notifier != nil {
		s.SetNotifier(d.Notifier)
	}
	if d.Calls != nil {
		s.SetCallController(d.Calls)
	}
	s.status = d.Modem.Status()
	if err := s.failInterruptedSends(ctx); err != nil {
		return nil, err
	}
	return s, nil
}

// Config returns the effective configuration.
func (s *Service) Config() Config { return s.cfg }

// Store gives other packages access to the database.
func (s *Service) Store() *store.Store { return s.st }

// Hub returns the event hub.
func (s *Service) Hub() *Hub { return s.hub }

// Logger returns the service logger.
func (s *Service) Logger() *slog.Logger { return s.log }

// Now is the service clock.
func (s *Service) Now() time.Time { return s.clock.Now() }

func (s *Service) nowMS() int64 { return s.clock.Now().UnixMilli() }

// SetNotifier installs (or with nil removes) the push notifier.
func (s *Service) SetNotifier(n Notifier) {
	if n == nil {
		s.notifier.Store(nil)
		return
	}
	s.notifier.Store(&n)
}

// SetCallController installs (or with nil removes) the call controller the
// HTTP call-control endpoints delegate to.
func (s *Service) SetCallController(c CallController) {
	if c == nil {
		s.calls.Store(nil)
		return
	}
	s.calls.Store(&c)
}

// SetCallSink registers the receiver of the module's call events. Run
// calls it synchronously, in event order, so it must not block.
func (s *Service) SetCallSink(f func(modem.Call)) {
	if f == nil {
		s.callSink.Store(nil)
		return
	}
	s.callSink.Store(&f)
}

// SetUnpairHook registers a function called after a device is unpaired or
// revoked, with its static key (nil in plaintext mode), so the sealed
// transport can drop that device's sessions at once.
func (s *Service) SetUnpairHook(f func(deviceID string, staticKey []byte)) {
	if f == nil {
		s.unpaired.Store(nil)
		return
	}
	s.unpaired.Store(&f)
}

func (s *Service) callController() CallController {
	if p := s.calls.Load(); p != nil {
		return *p
	}
	return nil
}

// goBG runs f in the background, tied to the service lifetime.
func (s *Service) goBG(f func(ctx context.Context)) {
	s.bg.Add(1)
	go func() {
		defer s.bg.Done()
		f(s.bgCtx)
	}()
}

// Close stops the background work New started. Run calls it on return;
// call it directly only for a service that was never run.
func (s *Service) Close() {
	s.bgCancel()
	s.hub.Close()
	s.bg.Wait()
}

// Run reads the module's events until ctx is cancelled, drives the SMS
// sender and does periodic housekeeping. It returns ctx.Err() after
// waiting for background work to finish.
func (s *Service) Run(ctx context.Context) error {
	if !s.running.CompareAndSwap(false, true) {
		return errors.New("core: Run called twice")
	}
	defer s.Close()

	senderDone := make(chan struct{})
	go func() {
		defer close(senderDone)
		s.runSender(ctx)
	}()
	defer func() { <-senderDone }()

	s.housekeeping(ctx)
	reassembly := time.NewTimer(time.Hour)
	defer reassembly.Stop()
	s.armReassembly(ctx, reassembly)
	maintenance := time.NewTicker(time.Hour)
	defer maintenance.Stop()

	events := s.mdm.Events()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case ev, ok := <-events:
			if !ok {
				// The interface promises this never happens; if a driver
				// does it anyway, stop selecting on the closed channel
				// instead of spinning.
				s.log.Error("modem event channel closed")
				events = nil
				continue
			}
			switch e := ev.(type) {
			case modem.StatusEvent:
				s.onStatus(e.Status)
			case modem.SMSEvent:
				s.ingestParts(ctx, e.Parts)
				s.armReassembly(ctx, reassembly)
			case modem.CallEvent:
				if f := s.callSink.Load(); f != nil {
					(*f)(e.Call)
				} else {
					s.log.Warn("call event with no call handler", "state", e.Call.State.String())
				}
			}
		case <-reassembly.C:
			s.armReassembly(ctx, reassembly)
		case <-maintenance.C:
			s.housekeeping(ctx)
		}
	}
}

// housekeeping prunes what the database no longer needs to keep.
func (s *Service) housekeeping(ctx context.Context) {
	now := s.clock.Now()
	err := s.st.Update(ctx, func(tx *store.Tx) error {
		if _, err := tx.PruneClientIDs(ctx, now.Add(-s.cfg.ClientIDRetention).UnixMilli()); err != nil {
			return err
		}
		n, err := tx.PruneTombstones(ctx, now.Add(-s.cfg.TombstoneRetention).UnixMilli())
		if err != nil {
			return err
		}
		if n > 0 {
			s.log.Info("pruned old delete markers from the change log", "count", n)
		}
		if err := tx.PrunePairingCodes(ctx, now.UnixMilli()); err != nil {
			return err
		}
		return tx.PruneVoIPPushes(ctx, now.Add(-24*time.Hour).UnixMilli())
	})
	if err != nil && ctx.Err() == nil {
		s.log.Error("housekeeping failed", "err", err)
	}
	s.pairLimit.prune(now)
	s.sendLimit.prune(now)
}

// appendAndNotify runs fn in a write transaction and, after it commits,
// announces the new head of the change log if fn appended to it.
func (s *Service) appendAndNotify(ctx context.Context, fn func(tx *store.Tx) error) error {
	var before, after int64
	err := s.st.Update(ctx, func(tx *store.Tx) error {
		var err error
		if before, err = tx.HeadSeq(ctx); err != nil {
			return err
		}
		if err := fn(tx); err != nil {
			return err
		}
		after, err = tx.HeadSeq(ctx)
		return err
	})
	if err != nil {
		return err
	}
	if after > before {
		s.hub.NotifySync(after)
	}
	return nil
}

// Publish sends a stream event to every connected device.
func (s *Service) Publish(name string, data any) {
	ev, err := NewEvent(name, data)
	if err != nil {
		s.log.Error("encode stream event", "event", name, "err", err)
		return
	}
	s.hub.Publish(ev)
}

// PublishTo sends a stream event to one device's streams.
func (s *Service) PublishTo(deviceID, name string, data any) {
	ev, err := NewEvent(name, data)
	if err != nil {
		s.log.Error("encode stream event", "event", name, "err", err)
		return
	}
	s.hub.PublishTo(deviceID, ev)
}

// Subscribe registers an event stream for a device.
func (s *Service) Subscribe(deviceID string) (<-chan Event, func()) {
	return s.hub.Subscribe(deviceID)
}
