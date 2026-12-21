package ec20

import (
	"context"
	"errors"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"simlink/gateway/internal/modem"
)

// initCommands are sent on every connect. None of them is a persistent
// module setting except AT+QURCCFG, which the module may or may not keep
// (docs/modem-notes.md: unverified), so it is simply set every time, and
// read back (setURCPort).
var initCommands = []string{
	"AT+CMEE=2",
	urcPortSet, // URCs go to the physical UART by default
	"AT+CLIP=1",
	`AT+QINDCFG="ccinfo",1`,
	"AT+CMGF=0",
	"AT+CNMI=2,1,0,0,0",
	"AT+QPCMV=0",
}

const (
	urcPortSet      = `AT+QURCCFG="urcport","usbat"`
	urcPortQuery    = `AT+QURCCFG="urcport"`
	urcPortAttempts = 3
	urcPortPause    = 500 * time.Millisecond
)

// session is one connection to the AT port, from open to loss.
type session struct {
	d   *Driver
	eng *engine
	log *slog.Logger
	ctx context.Context

	urcMu   sync.Mutex
	urcs    []string
	urcWake chan struct{}

	scanKick chan struct{}
	pollKick chan struct{}
	callKick chan struct{}
	initKick chan struct{}

	ready       atomic.Bool  // init done
	simReady    atomic.Bool  // AT+CPIN? said READY on the last poll
	scanPending atomic.Bool  // a scan was skipped and is owed
	callOps     atomic.Int32 // Dial/Answer/Hangup/DTMF in progress
	cnumDone    bool         // status goroutine only
	lastOffline string       // status goroutine only: why we are offline, logged on change

	// urcBlind: the module did not confirm that URCs go to the AT port, so
	// RING, +CLIP and ccinfo may never arrive; callLoop polls AT+CLCC for
	// incoming calls while it is set.
	urcBlind atomic.Bool
	// urcResets counts the set commands the status poll has sent for the
	// URC port in this session (status goroutine only; recheckURCPort).
	urcResets int

	// beforeATD, tests only, runs in Dial between opening the audio and
	// the last checks before ATD, which no timing reaches reliably.
	beforeATD func()

	wg sync.WaitGroup
}

func (d *Driver) newSession(port Port) *session {
	s := &session{
		d:        d,
		log:      d.log,
		urcWake:  make(chan struct{}, 1),
		scanKick: make(chan struct{}, 1),
		pollKick: make(chan struct{}, 1),
		callKick: make(chan struct{}, 1),
		initKick: make(chan struct{}, 1),

		lastOffline: "not polled yet",
	}
	s.eng = newEngine(port, d.log, s.queueURC)
	// The port is new, but the module may not be: a previous process can
	// have died with it at an AT+CMGS prompt. Resync (ESC first) before
	// the first command.
	s.eng.stale = true
	d.mu.Lock()
	d.sess = s
	d.mu.Unlock()
	return s
}

func kick(ch chan struct{}) {
	select {
	case ch <- struct{}{}:
	default:
	}
}

func (s *session) kickScan() { kick(s.scanKick) }
func (s *session) kickPoll() { kick(s.pollKick) }
func (s *session) kickCall() { kick(s.callKick) }

// queueURC is the engine's URC sink. It never blocks the engine: URCs are
// few, and losing one (a NO CARRIER) would be worse than holding many.
func (s *session) queueURC(line string) {
	s.urcMu.Lock()
	s.urcs = append(s.urcs, line)
	s.urcMu.Unlock()
	kick(s.urcWake)
}

// run serves the session until the port fails or ctx ends.
func (s *session) run(ctx context.Context) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	s.ctx = ctx
	engErr := make(chan error, 1)
	go func() { engErr <- s.eng.run(ctx) }()
	for _, loop := range []func(context.Context){s.urcLoop, s.statusLoop, s.scanLoop, s.callLoop, s.initLoop} {
		s.wg.Add(1)
		go func() {
			defer s.wg.Done()
			loop(ctx)
		}()
	}
	kick(s.initKick)
	err := <-engErr
	cancel()
	s.wg.Wait()
	return err
}

func (s *session) do(ctx context.Context, cmd string, prio int) ([]string, error) {
	return s.eng.Do(ctx, request{cmd: cmd, prio: prio, timeout: s.d.cfg.CommandTimeout})
}

// initLoop configures the module on connect and again when it reports a
// restart (RDY) without the port going away.
func (s *session) initLoop(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-s.initKick:
		}
		s.ready.Store(false)
		if err := s.initialize(ctx); err != nil {
			if ctx.Err() == nil && !errors.Is(err, errPortClosed) {
				s.log.Warn("ec20: module does not answer, reopening the port", "err", err)
				// A port that will not even take ATE0 is no use: drop it and
				// let the driver reopen it with backoff.
				s.eng.port.Close()
			}
			return
		}
		s.ready.Store(true)
		s.kickPoll()
	}
}

func (s *session) initialize(ctx context.Context) error {
	var err error
	for range 3 {
		// The first command after open can meet leftover input; retry.
		if _, err = s.eng.Do(ctx, request{cmd: "ATE0", prio: prioNormal, timeout: 2 * time.Second}); err == nil {
			break
		}
		if errors.Is(err, errPortClosed) {
			return err
		}
	}
	if err != nil {
		return err
	}
	for _, cmd := range initCommands {
		if cmd == urcPortSet {
			if err := s.setURCPort(ctx, urcPortAttempts); err != nil {
				return err
			}
			continue
		}
		if _, err := s.do(ctx, cmd, prioNormal); err != nil {
			if errors.Is(err, errPortClosed) {
				return err
			}
			s.log.Warn("ec20: init command failed", "cmd", cmd, "err", err)
		}
	}
	s.adoptCalls(ctx)
	s.log.Info("ec20: module initialised")
	return nil
}

// setURCPort routes URCs to the USB AT port and reads the setting back.
// Without it the module reports incoming calls only on its physical UART,
// and the gateway would never see one. When it cannot be confirmed after
// attempts tries, the session still goes ahead (SMS, outgoing calls and
// status work without URCs) and urcBlind makes callLoop poll AT+CLCC for
// incoming calls until a later status poll confirms the setting.
func (s *session) setURCPort(ctx context.Context, attempts int) error {
	var setErr, readErr error
	var read []string
	for i := range attempts {
		if i > 0 {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(urcPortPause):
			}
		}
		// A failed set is not the verdict: the read-back is.
		if _, setErr = s.do(ctx, urcPortSet, prioNormal); errors.Is(setErr, errPortClosed) {
			return setErr
		}
		if read, readErr = s.do(ctx, urcPortQuery, prioNormal); errors.Is(readErr, errPortClosed) {
			return readErr
		}
		if readErr == nil && urcPortUSB(read) {
			s.urcConfirmed()
			return nil
		}
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if !s.urcBlind.Swap(true) {
		s.log.Error("ec20: could not route URCs to the AT port; polling AT+CLCC for incoming calls instead",
			"set_err", setErr, "read_err", readErr, "read", read)
		s.kickCall() // start the idle AT+CLCC poll
	}
	return nil
}

// urcConfirmed ends the blind state once the read-back names usbat.
func (s *session) urcConfirmed() {
	if s.urcBlind.Swap(false) {
		s.log.Info("ec20: URC port confirmed; incoming calls are reported by the module again")
		s.kickCall() // stop the idle AT+CLCC poll
	}
}

// urcPortResets bounds the set commands the status poll sends per session
// for an unconfirmed URC port (recheckURCPort).
const urcPortResets = 3

// recheckURCPort is the status poll's look at an unconfirmed URC port. It
// only reads the setting back: the module may keep the setting in
// non-volatile memory and rewrite it on every set (not measured), and an
// answer we cannot read says nothing about the port. The set command is
// sent again only when the read-back clearly names another port, and at
// most urcPortResets times per session.
func (s *session) recheckURCPort(ctx context.Context) {
	read, err := s.do(ctx, urcPortQuery, prioNormal)
	if err != nil {
		return
	}
	if urcPortUSB(read) {
		s.urcConfirmed()
		return
	}
	port, ok := parseURCPort(read)
	if !ok || port == "usbat" || s.urcResets >= urcPortResets {
		return
	}
	s.urcResets++
	s.log.Warn("ec20: URC port reads back as another port; setting it again", "port", port, "try", s.urcResets)
	if _, err := s.do(ctx, urcPortSet, prioNormal); err != nil {
		return
	}
	if read, err := s.do(ctx, urcPortQuery, prioNormal); err == nil && urcPortUSB(read) {
		s.urcConfirmed()
	}
}

// urcPortUSB reports whether an AT+QURCCFG="urcport" answer names usbat,
// as in `+QURCCFG: "urcport","usbat"`.
func urcPortUSB(lines []string) bool {
	for _, l := range lines {
		if strings.HasPrefix(l, "+QURCCFG:") && strings.Contains(strings.ToLower(l), `"usbat"`) {
			return true
		}
	}
	return false
}

// parseURCPort returns the port an AT+QURCCFG="urcport" answer names, in
// lower case, when the answer has exactly the form
// `+QURCCFG: "urcport","<port>"` with a plain name; anything else is not
// a definite answer.
func parseURCPort(lines []string) (string, bool) {
	port, found := "", false
	for _, l := range lines {
		rest, ok := strings.CutPrefix(l, "+QURCCFG:")
		if !ok {
			continue
		}
		if found {
			return "", false // two answers: not definite
		}
		f := strings.Split(rest, ",")
		if len(f) != 2 || !strings.EqualFold(strings.TrimSpace(f[0]), `"urcport"`) {
			return "", false
		}
		v := strings.TrimSpace(f[1])
		if len(v) < 3 || v[0] != '"' || v[len(v)-1] != '"' {
			return "", false
		}
		v = strings.ToLower(v[1 : len(v)-1])
		for i := 0; i < len(v); i++ {
			if (v[i] < 'a' || v[i] > 'z') && (v[i] < '0' || v[i] > '9') {
				return "", false
			}
		}
		port, found = v, true
	}
	return port, found
}

// adoptCalls looks at calls the module already has after a (re)connect. A
// call still ringing is reported as a new incoming call; any other call
// was cut off from us (the gateway restarted or lost the port) and nobody
// can hear it, so it is hung up.
func (s *session) adoptCalls(ctx context.Context) {
	lines, err := s.do(ctx, "AT+CLCC", prioCall)
	if err != nil {
		return
	}
	orphan := false
	for _, e := range parseCLCC(lines) {
		if e.dir == 1 && e.stat == 4 {
			s.onCallInfo(e)
			continue
		}
		orphan = true
	}
	if orphan {
		s.log.Warn("ec20: hanging up a call left over from before the reconnect")
		s.do(ctx, "AT+CHUP", prioCall)
		// That call's end counts for the gap before the next call's audio,
		// also after a gateway restart, when nothing else has set it.
		s.d.mu.Lock()
		s.d.audioEnd = time.Now()
		s.d.mu.Unlock()
	}
}

func (s *session) urcLoop(ctx context.Context) {
	skipNext := false
	for {
		s.urcMu.Lock()
		batch := s.urcs
		s.urcs = nil
		s.urcMu.Unlock()
		for _, line := range batch {
			if skipNext { // the PDU line of a +CMT/+CDS
				skipNext = false
				continue
			}
			if strings.HasPrefix(line, "+CMT:") || strings.HasPrefix(line, "+CDS:") {
				skipNext = true
			}
			s.handleURC(line)
		}
		select {
		case <-ctx.Done():
			return
		case <-s.urcWake:
		}
	}
}

func (s *session) handleURC(line string) {
	switch {
	case line == "RING" || strings.HasPrefix(line, "+CRING:"):
		s.onRing("", false)
	case strings.HasPrefix(line, "+CLIP:"):
		if num, ok := parseCLIP(line); ok {
			s.onRing(num, true)
		}
	case strings.HasPrefix(line, "+QIND:"):
		if e, ok := parseCCInfo(line); ok {
			s.onCallInfo(e)
		} else if strings.Contains(line, "SMS DONE") {
			s.kickScan() // SIM storage became readable
		}
	case strings.HasPrefix(line, "+CMTI:"), strings.HasPrefix(line, "+CDSI:"),
		strings.HasPrefix(line, "+CMT:"), strings.HasPrefix(line, "+CDS:"):
		s.kickScan()
	case isCallResult(line):
		s.onCallResult(line)
	case strings.HasPrefix(line, "+CPIN:"), strings.HasPrefix(line, "+CEREG:"),
		strings.HasPrefix(line, "+CREG:"), strings.HasPrefix(line, "+CGREG:"),
		strings.HasPrefix(line, "+QUSIM:"), strings.HasPrefix(line, "+QSIMSTAT:"),
		strings.HasPrefix(line, "+CFUN:"):
		s.kickPoll()
	case line == "RDY":
		s.log.Warn("ec20: module restarted")
		kick(s.initKick)
	case line == "POWERED DOWN":
		s.log.Warn("ec20: module powered down")
	default:
		s.log.Debug("ec20: unhandled URC", "line", redactLine(line))
	}
}

func (s *session) statusLoop(ctx context.Context) {
	ticker := time.NewTicker(s.d.cfg.PollInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		case <-s.pollKick:
		}
		if !s.ready.Load() {
			continue
		}
		if s.urcBlind.Load() {
			s.recheckURCPort(ctx)
		}
		s.poll(ctx)
		s.kickScan() // every poll doubles as an SMS rescan
	}
}

// poll reads the module's status and publishes it if it changed.
func (s *session) poll(ctx context.Context) {
	lines, err := s.do(ctx, "AT+CPIN?", prioNormal)
	if errors.Is(err, errPortClosed) {
		return
	}
	pin := parseCPIN(lines)
	if pin != "READY" {
		s.simReady.Store(false)
		why := "SIM: " + pin
		if err != nil {
			why = "SIM: " + err.Error()
		}
		if why != s.lastOffline {
			s.log.Warn("ec20: offline", "reason", why)
			s.lastOffline = why
		}
		s.d.mu.Lock()
		s.d.setStatusLocked(func(st *modem.Status) {
			st.Online, st.IMSRegistered = false, false
			st.Operator, st.RAT = "", ""
		})
		s.d.mu.Unlock()
		return
	}
	s.simReady.Store(true) // the caller rescans after every poll

	st := offlineStatus()
	if lines, err := s.do(ctx, "AT+COPS?", prioNormal); err == nil {
		st.Operator, st.RAT = parseCOPS(lines)
	}
	if lines, err := s.do(ctx, "AT+CSQ", prioNormal); err == nil {
		if rssi, ok := parseCSQ(lines); ok {
			st.SignalBars = csqBars(rssi)
		}
	}
	registered := st.Operator != ""
	if lines, err := s.do(ctx, "AT+CEREG?", prioNormal); err == nil {
		if stat, ok := parseCEREG(lines); ok && (stat == 1 || stat == 5) {
			registered = true
		}
	}
	st.Online = registered
	if lines, err := s.do(ctx, "AT+CAVIMS?", prioNormal); err == nil {
		st.IMSRegistered, _ = parseCAVIMS(lines)
	} else if lines, err := s.do(ctx, `AT+QCFG="ims"`, prioNormal); err == nil {
		// Read form only: setting "ims" is a persistent change we never make.
		st.IMSRegistered, _ = parseQCFGIMS(lines)
	}
	if lines, err := s.do(ctx, "AT+CPMS?", prioNormal); err == nil {
		if used, total, ok := parseCPMS(lines); ok {
			st.SMSUsed, st.SMSTotal = used, total
		}
	}
	number := ""
	if !s.cnumDone {
		if lines, err := s.do(ctx, "AT+CNUM", prioNormal); err == nil {
			number = parseCNUM(lines)
			s.cnumDone = true
		}
	}
	if ctx.Err() != nil {
		return
	}

	why := ""
	switch {
	case !st.Online:
		why = "not registered"
	case !st.IMSRegistered:
		why = "IMS not registered (no voice)"
	}
	if why != s.lastOffline {
		if why == "" {
			s.log.Info("ec20: online", "operator", st.Operator, "rat", st.RAT, "bars", st.SignalBars)
		} else {
			s.log.Warn("ec20: degraded", "reason", why)
		}
		s.lastOffline = why
	}

	s.d.mu.Lock()
	s.d.setStatusLocked(func(cur *modem.Status) {
		if s.cnumDone && number == "" {
			number = cur.Number // read once per connection, keep it
		}
		st.Number = number
		st.InCall = cur.InCall
		*cur = st
	})
	s.d.mu.Unlock()
}
