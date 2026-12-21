// Package ec20 drives a Quectel EC20 over its USB AT port and serial PCM
// port, implementing modem.Modem. Behaviour follows docs/modem-notes.md,
// which records what the module actually does.
//
// One engine goroutine owns the AT port and runs commands by priority, so
// call control never waits behind a status poll or an SMS scan for longer
// than the command already in flight. The driver never changes persistent
// module settings (no AT+CPIN=, usbcfg, MBN, ims, AT&F or AT+CFUN); what it
// needs it sets again on every connect.
package ec20

import (
	"context"
	"errors"
	"log/slog"
	"math/rand/v2"
	"sync"
	"sync/atomic"
	"time"

	"simlink/gateway/internal/modem"
)

// Config configures a Driver. Zero values pick the defaults.
type Config struct {
	// Ports opens the module's ports. When nil, SerialPorts is used with
	// ATPath, PCMPath and Sysfs.
	Ports   Ports
	ATPath  string // e.g. /dev/ec20/at; empty: find by USB interface
	PCMPath string // e.g. /dev/ec20/pcm
	Sysfs   string

	Logger *slog.Logger

	PollInterval     time.Duration // status poll and SMS rescan, default 30 s
	CallPollFast     time.Duration // AT+CLCC before answer, default 300 ms
	CallPollSlow     time.Duration // AT+CLCC while active, default 1 s
	ReconnectMin     time.Duration // first retry after losing the port, default 1 s
	ReconnectMax     time.Duration // retry backoff cap, default 30 s
	CommandTimeout   time.Duration // default per-command timeout, default 5 s
	CallSetupTimeout time.Duration // ATD/ATA, default 15 s

	// CallPollIdle is the AT+CLCC poll for incoming calls with no call in
	// progress, default 2 s. It runs only while the module has not
	// confirmed that URCs reach the AT port (see setURCPort).
	CallPollIdle time.Duration

	// CallGap is the shortest pause between the end of one call and the
	// start of the next one's audio, default 8 s; negative disables it.
	// Measured on the real module: a call started within about 6 s of the
	// previous one has a dead uplink for its whole duration (the module
	// never reads the PCM port; the far end hears nothing), however the
	// PCM mode and port are handled in between. 10 s and more is fine.
	// Dial and Answer wait out the remainder before touching audio.
	CallGap time.Duration
}

func (c *Config) defaults() {
	if c.Ports == nil {
		c.Ports = SerialPorts{ATPath: c.ATPath, PCMPath: c.PCMPath, Sysfs: c.Sysfs}
	}
	if c.Logger == nil {
		c.Logger = slog.New(slog.DiscardHandler)
	}
	setDefault := func(d *time.Duration, v time.Duration) {
		if *d <= 0 {
			*d = v
		}
	}
	setDefault(&c.PollInterval, 30*time.Second)
	setDefault(&c.CallPollFast, 300*time.Millisecond)
	setDefault(&c.CallPollSlow, time.Second)
	setDefault(&c.CallPollIdle, 2*time.Second)
	setDefault(&c.ReconnectMin, time.Second)
	setDefault(&c.ReconnectMax, 30*time.Second)
	setDefault(&c.CommandTimeout, timeoutDefault)
	setDefault(&c.CallSetupTimeout, 15*time.Second)
	switch {
	case c.CallGap == 0:
		c.CallGap = 8 * time.Second
	case c.CallGap < 0:
		c.CallGap = 0
	}
}

// Driver is the EC20 implementation of modem.Modem.
type Driver struct {
	cfg    Config
	log    *slog.Logger
	events *eventQueue

	cancel   context.CancelFunc
	stopEvts chan struct{}
	wg       sync.WaitGroup
	closed   sync.Once

	smsRef  atomic.Uint32
	vtsForm atomic.Int32 // 0 unknown, 1 AT+VTS=1 works, 2 AT+VTS="1" needed

	mu sync.Mutex
	// audioEnd is when the last call's audio was closed (guarded by mu).
	audioEnd time.Time
	status   modem.Status
	sess     *session
	call     *callState
}

var _ modem.Modem = (*Driver)(nil)

// New starts a driver. It returns at once; the driver connects in the
// background, keeps retrying while the module is absent, and reports
// progress through Events.
func New(cfg Config) *Driver {
	cfg.defaults()
	ctx, cancel := context.WithCancel(context.Background())
	d := &Driver{
		cfg:      cfg,
		log:      cfg.Logger,
		events:   newEventQueue(),
		cancel:   cancel,
		stopEvts: make(chan struct{}),
		status:   offlineStatus(),
	}
	d.smsRef.Store(rand.Uint32N(256))
	go d.events.run(d.stopEvts)
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.run(ctx)
	}()
	return d
}

func offlineStatus() modem.Status {
	return modem.Status{SignalBars: -1, SMSUsed: -1, SMSTotal: -1}
}

func (d *Driver) Events() <-chan modem.Event { return d.events.out }

func (d *Driver) Status() modem.Status {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.status
}

// Close stops the driver, ending any call, and releases the ports. Events
// is closed afterwards.
func (d *Driver) Close() error {
	d.closed.Do(func() {
		d.cancel()
		d.wg.Wait()
		close(d.stopEvts)
		<-d.events.done
	})
	return nil
}

// AudioStats returns the current call's audio statistics; ok is false when
// no call has audio open.
func (d *Driver) AudioStats() (AudioStats, bool) {
	d.mu.Lock()
	var p *audioPump
	if d.call != nil {
		p = d.call.pump
	}
	d.mu.Unlock()
	if p == nil {
		return AudioStats{}, false
	}
	return p.Stats(), true
}

// setStatusLocked applies fn to the status and announces a change.
func (d *Driver) setStatusLocked(fn func(*modem.Status)) {
	old := d.status
	fn(&d.status)
	if d.status != old {
		d.events.push(modem.StatusEvent{Status: d.status})
	}
}

// run connects, serves one session until the port is lost, and repeats.
func (d *Driver) run(ctx context.Context) {
	backoff := d.cfg.ReconnectMin
	lastErr := ""
	for ctx.Err() == nil {
		port, err := d.cfg.Ports.OpenAT(ctx)
		if err != nil {
			// Say it once; a module that stays away would flood the log.
			if msg := err.Error(); msg != lastErr {
				d.log.Warn("ec20: AT port unavailable, retrying", "err", err)
				lastErr = msg
			} else {
				d.log.Debug("ec20: AT port still unavailable", "err", err)
			}
		} else {
			lastErr = ""
			d.log.Info("ec20: AT port open")
			started := time.Now()
			s := d.newSession(port)
			err := s.run(ctx)
			d.sessionEnded(s, err)
			if time.Since(started) > time.Minute {
				backoff = d.cfg.ReconnectMin
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
		backoff = min(backoff*2, d.cfg.ReconnectMax)
	}
}

// sessionEnded runs after the AT port is gone: the module is offline and
// any call is over.
func (d *Driver) sessionEnded(s *session, err error) {
	d.mu.Lock()
	if d.sess == s {
		d.sess = nil
	}
	c := d.call
	d.call = nil
	var pump *audioPump
	var pcm Port
	audio := false
	if c != nil {
		pump, pcm, audio = c.pump, c.pcm, c.audioOn || c.pump != nil
		c.pump, c.pcm, c.audioOn = nil, nil, false
		if audio {
			// Armed before anyone can see the call end; refined below
			// once the audio port is really closed.
			d.audioEnd = time.Now()
		}
		if c.announced {
			c.call.State = modem.CallEnded
			c.call.Reason = modem.EndModemLost
			c.call.Detail = "modem lost"
			d.events.push(modem.CallEvent{Call: c.call})
		}
	}
	d.setStatusLocked(func(st *modem.Status) { *st = offlineStatus() })
	d.mu.Unlock()
	if pump != nil {
		pump.stop()
	}
	if pcm != nil {
		pcm.Close()
	}
	if audio {
		// The module may well have survived (the port was only dropped after
		// timeouts) and the next call needs its gap after this one too.
		d.mu.Lock()
		d.audioEnd = time.Now()
		d.mu.Unlock()
	}
	if c != nil {
		d.log.Warn("ec20: call ended: modem lost", "number", MaskNumber(c.call.Number))
	}
	if errors.Is(err, context.Canceled) {
		d.log.Info("ec20: AT port closed")
	} else {
		d.log.Warn("ec20: AT port lost", "err", err)
	}
}

// mapErr turns engine errors into the modem package's errors where callers
// branch on them.
func mapErr(err error) error {
	if errors.Is(err, errPortClosed) {
		return modem.ErrOffline
	}
	return err
}

// current returns the live session, or ErrOffline.
func (d *Driver) current() (*session, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.sess == nil {
		return nil, modem.ErrOffline
	}
	return d.sess, nil
}
