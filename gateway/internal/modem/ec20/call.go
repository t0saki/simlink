package ec20

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"simlink/gateway/internal/modem"
)

// callState is the driver's single call. Fields are guarded by Driver.mu.
type callState struct {
	call      modem.Call
	id        int  // the module's call id, 0 until seen in +CLCC or ccinfo
	placed    bool // the module has the call: ATD accepted, or it rang in
	announced bool // a CallEvent has gone out
	answering bool
	hungUp    bool   // we asked for the hangup
	cause     string // what ended it: NO CARRIER, BUSY, released, gone, ...
	ending    bool
	misses    int // consecutive AT+CLCC polls without our call
	started   time.Time

	pump    *audioPump
	pcm     Port
	audioOn bool // AT+QPCMV=1,0 is in effect for this call
}

// errInvalidNumber is deliberately free of the number itself.
var errInvalidNumber = errors.New("ec20: invalid number")

func validDialNumber(n string) bool {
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

// emitLocked announces the call's current state.
func (d *Driver) emitLocked(c *callState) {
	c.announced = true
	d.events.push(modem.CallEvent{Call: c.call})
}

func (d *Driver) setCallLocked(c *callState) {
	d.call = c
	d.setStatusLocked(func(st *modem.Status) { st.InCall = c != nil })
}

// onRing handles RING (no number) and +CLIP (number, "" when withheld).
func (s *session) onRing(number string, haveNumber bool) {
	d := s.d
	d.mu.Lock()
	defer d.mu.Unlock()
	c := d.call
	if c == nil {
		c = &callState{call: modem.Call{State: modem.CallRinging, Incoming: true}, placed: true, started: time.Now()}
		d.setCallLocked(c)
		s.log.Info("ec20: incoming call", "number", MaskNumber(number))
		if haveNumber {
			c.call.Number = number
			d.emitLocked(c)
		} else {
			// RING carries no number and +CLIP may follow; an immediate
			// AT+CLCC tells us either way before we announce the call.
			s.kickCall()
		}
		return
	}
	if !c.call.Incoming || c.ending || c.call.State != modem.CallRinging {
		return // a waiting second call, or the tail of ours
	}
	if haveNumber && (!c.announced || c.call.Number != number) {
		c.call.Number = number
		d.emitLocked(c)
	}
}

// onCallInfo applies a call entry from +QIND "ccinfo" or AT+CLCC.
func (s *session) onCallInfo(e callEntry) {
	if e.mode != 0 {
		return // IMS bearers, not calls
	}
	d := s.d
	d.mu.Lock()
	defer d.mu.Unlock()
	c := d.call
	if c == nil {
		if e.dir == 1 && (e.stat == 4 || e.stat == 5) {
			c = &callState{
				call:   modem.Call{State: modem.CallRinging, Incoming: true, Number: e.number},
				id:     e.id,
				placed: true, started: time.Now(),
			}
			d.setCallLocked(c)
			s.log.Info("ec20: incoming call", "number", MaskNumber(e.number))
			d.emitLocked(c)
		}
		return
	}
	if !c.placed || c.ending || (e.dir == 1) != c.call.Incoming || (c.id != 0 && c.id != e.id) {
		return
	}
	c.id = e.id
	if e.stat == -1 {
		s.endCallLocked(c, "released")
		return
	}
	s.applyStatLocked(c, e.stat, e.number)
}

// applyStatLocked moves the call forward according to a 27.007 call state.
// States never move backwards, so a stale poll cannot undo a URC.
func (s *session) applyStatLocked(c *callState, stat int, number string) {
	var st modem.CallState
	switch stat {
	case 0, 1: // active, held
		st = modem.CallActive
	case 2:
		st = modem.CallDialing
	case 3:
		st = modem.CallAlerting
	case 4, 5:
		st = modem.CallRinging
	default:
		return
	}
	cur := c.call.State
	if c.call.Incoming {
		if st != modem.CallActive && st != modem.CallRinging {
			return
		}
	} else if st == modem.CallRinging {
		return
	}
	if cur == modem.CallActive || (cur == modem.CallAlerting && st == modem.CallDialing) {
		st = cur
	}
	changed := st != cur || !c.announced
	if c.call.Incoming && number != "" && c.call.Number == "" && st == modem.CallRinging {
		c.call.Number = number
		changed = true
	}
	if !changed {
		return
	}
	c.call.State = st
	if st == modem.CallActive && !c.call.WasActive {
		c.call.WasActive = true
		s.log.Info("ec20: call active", "number", MaskNumber(c.call.Number))
		if s.scanPending.Load() {
			s.kickScan()
		}
	}
	s.d.emitLocked(c)
}

// onCallResult handles NO CARRIER, BUSY, NO ANSWER and NO DIALTONE.
func (s *session) onCallResult(line string) {
	d := s.d
	d.mu.Lock()
	defer d.mu.Unlock()
	c := d.call
	if c == nil || !c.placed {
		return
	}
	if c.ending {
		// The release (ccinfo -1, or the call gone from AT+CLCC) can come
		// before the result line. Until finishCall has reported the end
		// (d.call is still c), a BUSY or NO ANSWER still says why.
		if (line == "BUSY" || line == "NO ANSWER") && (c.cause == "released" || c.cause == "gone") {
			c.cause = line
		}
		return
	}
	s.endCallLocked(c, line)
}

// endCallLocked starts the end-of-call sequence once.
func (s *session) endCallLocked(c *callState, cause string) {
	if c.ending {
		return
	}
	c.ending = true
	c.cause = cause
	s.wg.Add(1) // callers run on session goroutines, so the group is live
	go func() {
		defer s.wg.Done()
		s.finishCall(c)
	}()
}

// finishCall asks the module why the call ended, closes the audio path and
// reports the end.
func (s *session) finishCall(c *callState) {
	ctx, cancel := context.WithTimeout(s.ctx, 5*time.Second)
	defer cancel()
	lines, err := s.eng.Do(ctx, request{cmd: "AT+CEER", prio: prioCall, timeout: 3 * time.Second})
	ceer := ""
	if err == nil {
		ceer = parseCEER(lines)
	}
	s.stopAudio(c)

	d := s.d
	d.mu.Lock()
	if d.call != c {
		d.mu.Unlock()
		return // the session ended first and reported the call
	}
	c.call.Detail = c.cause
	if ceer != "" {
		c.call.Detail += "; CEER " + ceer
	}
	switch {
	case c.hungUp:
		c.call.Reason = modem.EndLocal
	case c.cause == "BUSY":
		c.call.Reason = modem.EndBusy
	case c.cause == "NO ANSWER":
		c.call.Reason = modem.EndNoAnswer
	case c.call.WasActive, c.call.Incoming:
		c.call.Reason = modem.EndRemote
	default:
		c.call.Reason = modem.EndFailed
	}
	if c.call.Incoming && !c.announced {
		d.emitLocked(c) // a missed call still deserves its ringing event
	}
	c.call.State = modem.CallEnded
	if c.announced {
		d.emitLocked(c)
	}
	d.setCallLocked(nil)
	d.mu.Unlock()
	s.log.Info("ec20: call ended", "number", MaskNumber(c.call.Number), "reason", c.call.Reason.String(),
		"detail", c.call.Detail, "secs", int(time.Since(c.started).Seconds()))
	if s.scanPending.Load() {
		s.kickScan()
	}
}

// callLoop polls AT+CLCC while there is a call: fast until it is answered
// (the module reports neither dialing nor alerting by URC), slower after.
func (s *session) callLoop(ctx context.Context) {
	timer := time.NewTimer(time.Hour)
	defer timer.Stop()
	for {
		d := s.d
		d.mu.Lock()
		c := d.call
		poll := c != nil && c.placed && !c.ending
		interval := s.d.cfg.CallPollFast
		if poll && c.call.State == modem.CallActive {
			interval = s.d.cfg.CallPollSlow
		}
		d.mu.Unlock()
		if !poll {
			select {
			case <-ctx.Done():
				return
			case <-s.callKick:
				// A kick means "look now": poll at once if there is a call.
				s.pollCalls(ctx)
				continue
			}
		}
		timer.Reset(interval)
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
		case <-s.callKick:
			timer.Stop() // Go 1.23+ timers: no stale tick can follow Stop
		}
		s.pollCalls(ctx)
	}
}

func (s *session) pollCalls(ctx context.Context) {
	d := s.d
	d.mu.Lock()
	c := d.call
	ok := c != nil && c.placed && !c.ending
	d.mu.Unlock()
	if !ok {
		return
	}
	lines, err := s.eng.Do(ctx, request{cmd: "AT+CLCC", prio: prioCallPoll, timeout: 3 * time.Second})
	if err != nil {
		return
	}
	entries := parseCLCC(lines)
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.call != c || c.ending {
		return
	}
	var found *callEntry
	for i := range entries {
		e := &entries[i]
		if (e.dir == 1) != c.call.Incoming {
			continue
		}
		if c.id == 0 || c.id == e.id {
			found = e
			break
		}
	}
	if found == nil {
		c.misses++
		if c.misses >= 2 {
			s.endCallLocked(c, "gone")
		} else if c.call.Incoming && !c.announced {
			d.emitLocked(c) // do not hold back a ringing call for long
		}
		return
	}
	c.misses = 0
	c.id = found.id
	s.applyStatLocked(c, found.stat, found.number)
}

// startAudio opens the PCM path for c: open and flush the port, switch the
// module's PCM on, and start the pump. The order is from the measured
// sequence: AT+QPCMV=1,0 before ATD or ATA.
func (s *session) startAudio(ctx context.Context, c *callState) error {
	if err := s.waitCallGap(ctx, c); err != nil {
		return err
	}
	pcm, err := s.d.cfg.Ports.OpenPCM(ctx)
	if err != nil {
		return fmt.Errorf("ec20: open PCM port: %w", err)
	}
	if err := pcm.Flush(); err != nil {
		s.log.Debug("ec20: PCM flush failed", "err", err)
	}
	if _, err := s.eng.Do(context.WithoutCancel(ctx), request{cmd: "AT+QPCMV=1,0", prio: prioCall, timeout: s.d.cfg.CommandTimeout}); err != nil {
		pcm.Close()
		return mapErr(err)
	}
	pump := newAudioPump(pcm, s.log)
	d := s.d
	d.mu.Lock()
	if d.call == c && !c.ending {
		c.pump, c.pcm, c.audioOn = pump, pcm, true
		d.mu.Unlock()
		return nil
	}
	// The call ended while we were opening its audio. Unless another call
	// owns the module by now, PCM mode is ours to switch off: hand the audio
	// to c and close it the measured way (stopAudio retries AT+QPCMV=0 and
	// arms the call gap). finishCall may be on its way to its own stopAudio;
	// stopAudio takes the fields under the lock, so only one of them acts.
	if d.call == c || d.call == nil {
		c.pump, c.pcm, c.audioOn = pump, pcm, true
		d.mu.Unlock()
		s.stopAudio(c)
		return modem.ErrNoCall
	}
	d.mu.Unlock()
	pump.stop()
	pcm.Close()
	return modem.ErrNoCall
}

// waitCallGap holds a new call back until Config.CallGap has passed since
// the previous call's audio closed. It gives up when the context ends, the
// call is hung up or ends, or the port is lost.
func (s *session) waitCallGap(ctx context.Context, c *callState) error {
	d := s.d
	for {
		d.mu.Lock()
		wait := d.cfg.CallGap - time.Since(d.audioEnd)
		if d.audioEnd.IsZero() {
			wait = 0
		}
		gone := d.call != c || c.ending || c.hungUp
		d.mu.Unlock()
		if gone {
			return modem.ErrNoCall
		}
		if wait <= 0 {
			return nil
		}
		s.log.Debug("ec20: holding the call for the gap after the previous one", "wait_ms", wait.Milliseconds())
		if wait > 100*time.Millisecond {
			wait = 100 * time.Millisecond // re-check hang-up often
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-s.ctx.Done():
			return modem.ErrOffline
		case <-time.After(wait):
		}
	}
}

// stopAudio closes c's audio path in the measured order: stop the pump,
// AT+QPCMV=0, close the port.
func (s *session) stopAudio(c *callState) {
	d := s.d
	d.mu.Lock()
	pump, pcm, on := c.pump, c.pcm, c.audioOn
	c.pump, c.pcm, c.audioOn = nil, nil, false
	d.mu.Unlock()
	if pump != nil {
		pump.stop()
	}
	if on {
		// The module answers ERROR when asked to leave PCM mode in the first
		// moments after a call is released (seen on the real module: ERROR
		// straight after the release, OK about half a second later). Leaving
		// it on makes the next call silent, so keep trying for a few seconds.
		ctx, cancel := context.WithTimeout(context.WithoutCancel(s.ctx), 5*time.Second)
		var err error
		for attempt := 0; attempt < 8; attempt++ {
			if _, err = s.do(ctx, "AT+QPCMV=0", prioCall); err == nil {
				break
			}
			var ce *CommandError
			if !errors.As(err, &ce) {
				break // port gone or timed out: retrying will not help
			}
			select {
			case <-ctx.Done():
			case <-time.After(300 * time.Millisecond):
				continue
			}
			break
		}
		if err != nil {
			s.log.Warn("ec20: AT+QPCMV=0 failed", "err", err)
		}
		cancel()
	}
	if pcm != nil {
		pcm.Close()
	}
	if on {
		d.mu.Lock()
		d.audioEnd = time.Now()
		d.mu.Unlock()
	}
	if pump != nil {
		st := pump.Stats()
		s.log.Info("ec20: call audio", "rx_bytes", st.RxBytes, "odd_reads", st.OddReads, "realigned", st.Realigned,
			"down_dropped", st.DownDropped, "tx_frames", st.TxFrames, "tx_silence", st.TxSilence,
			"tx_skipped", st.TxSkipped, "tx_partial", st.TxPartial, "tx_shed", st.TxShed,
			"resyncs", st.Resyncs, "max_read_gap_ms", st.MaxReadGap.Milliseconds())
	}
}

// Dial starts an outgoing call. It returns once the module accepted ATD;
// audio is already flowing then.
func (d *Driver) Dial(ctx context.Context, number string) error {
	if !validDialNumber(number) {
		return errInvalidNumber
	}
	d.mu.Lock()
	s := d.sess
	switch {
	case s == nil || !d.status.Online || !d.status.IMSRegistered:
		d.mu.Unlock()
		return modem.ErrOffline
	case d.call != nil:
		d.mu.Unlock()
		return modem.ErrBusy
	}
	c := &callState{call: modem.Call{State: modem.CallDialing, Number: number}, started: time.Now()}
	d.setCallLocked(c)
	d.mu.Unlock()
	s.beginCallOp()
	defer s.endCallOp()

	abort := func(err error) error {
		s.stopAudio(c)
		d.mu.Lock()
		if d.call == c {
			d.setCallLocked(nil)
		}
		d.mu.Unlock()
		return err
	}
	if err := s.startAudio(ctx, c); err != nil {
		return abort(err)
	}
	d.mu.Lock()
	hung := c.hungUp
	d.mu.Unlock()
	if hung {
		return abort(errors.New("ec20: call hung up before dialling"))
	}
	if err := ctx.Err(); err != nil {
		return abort(err)
	}
	s.log.Info("ec20: dialling", "number", MaskNumber(number))
	// Once ATD is written the module may place the call whatever we do, so
	// its answer is always awaited.
	_, err := s.eng.Do(context.WithoutCancel(ctx), request{cmd: "ATD" + number + ";", prio: prioCall, timeout: d.cfg.CallSetupTimeout})
	if err != nil {
		s.log.Warn("ec20: dial rejected", "err", err)
		if errors.Is(err, ErrTimeout) {
			s.do(context.WithoutCancel(ctx), "AT+CHUP", prioCall)
		}
		return abort(mapErr(err))
	}
	d.mu.Lock()
	lost := d.call != c
	if !lost && !c.ending {
		c.placed = true
		d.emitLocked(c)
	}
	hung = c.hungUp
	d.mu.Unlock()
	if lost {
		return abort(modem.ErrOffline) // the port went away under us
	}
	if hung {
		s.do(context.WithoutCancel(ctx), "AT+CHUP", prioCall)
	}
	s.kickCall()
	return nil
}

// Answer picks up the ringing call.
func (d *Driver) Answer(ctx context.Context) error {
	d.mu.Lock()
	s, c := d.sess, d.call
	switch {
	case c == nil || !c.call.Incoming || c.ending:
		d.mu.Unlock()
		return modem.ErrNoCall
	case c.call.State == modem.CallActive:
		d.mu.Unlock()
		return nil
	case s == nil:
		d.mu.Unlock()
		return modem.ErrOffline
	case c.answering:
		d.mu.Unlock()
		return errors.New("ec20: answer already in progress")
	}
	c.answering = true
	d.mu.Unlock()
	s.beginCallOp()
	defer s.endCallOp()
	done := func() {
		d.mu.Lock()
		c.answering = false
		d.mu.Unlock()
	}
	if err := s.startAudio(ctx, c); err != nil {
		done()
		return err
	}
	_, err := s.eng.Do(context.WithoutCancel(ctx), request{cmd: "ATA", prio: prioCall, timeout: d.cfg.CallSetupTimeout})
	if err != nil {
		done()
		d.mu.Lock()
		stillRinging := d.call == c && !c.ending
		d.mu.Unlock()
		if stillRinging {
			s.stopAudio(c)
		}
		s.log.Warn("ec20: answer failed", "err", err)
		return mapErr(err)
	}
	d.mu.Lock()
	c.answering = false
	if d.call == c && !c.ending {
		s.applyStatLocked(c, 0, "")
	}
	d.mu.Unlock()
	s.kickCall()
	return nil
}

// Hangup ends the call in any state: rejects it while ringing, cancels it
// while dialling.
func (d *Driver) Hangup(ctx context.Context) error {
	d.mu.Lock()
	s, c := d.sess, d.call
	if c == nil || c.ending {
		d.mu.Unlock()
		return nil
	}
	c.hungUp = true
	placed := c.placed
	d.mu.Unlock()
	if s == nil || !placed {
		return nil // Dial sees hungUp and stops before or right after ATD
	}
	s.beginCallOp()
	defer s.endCallOp()
	_, err := s.eng.Do(context.WithoutCancel(ctx), request{cmd: "AT+CHUP", prio: prioCall, timeout: d.cfg.CommandTimeout})
	s.kickCall() // confirm the end without waiting for the next poll
	if err != nil {
		d.mu.Lock()
		gone := d.call != c || c.ending
		d.mu.Unlock()
		if gone {
			return nil
		}
		return mapErr(err)
	}
	return nil
}

// SendDTMF plays digits one at a time with AT+VTS.
func (d *Driver) SendDTMF(ctx context.Context, digits string) error {
	for i := 0; i < len(digits); i++ {
		if !strings.ContainsRune("0123456789*#", rune(digits[i])) {
			return errors.New("ec20: invalid DTMF digit")
		}
	}
	for i := 0; i < len(digits); i++ {
		d.mu.Lock()
		s, c := d.sess, d.call
		active := c != nil && !c.ending && c.call.State == modem.CallActive
		d.mu.Unlock()
		if !active {
			return modem.ErrNoCall
		}
		if s == nil {
			return modem.ErrOffline
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if err := d.sendDigit(ctx, s, digits[i]); err != nil {
			return err
		}
	}
	return nil
}

// sendDigit tries AT+VTS=1 and, if the firmware rejects that, AT+VTS="1";
// the form that worked is remembered.
func (d *Driver) sendDigit(ctx context.Context, s *session, digit byte) error {
	s.beginCallOp()
	defer s.endCallOp()
	plain := "AT+VTS=" + string(digit)
	quoted := `AT+VTS="` + string(digit) + `"`
	form := d.vtsForm.Load()
	cmd := plain
	if form == 2 {
		cmd = quoted
	}
	_, err := s.do(ctx, cmd, prioCall)
	if err == nil {
		if form == 0 {
			d.vtsForm.Store(1)
		}
		return nil
	}
	var ce *CommandError
	if form != 0 || !errors.As(err, &ce) {
		return mapErr(err)
	}
	if _, err := s.do(ctx, quoted, prioCall); err != nil {
		return mapErr(err)
	}
	d.vtsForm.Store(2)
	return nil
}

func (d *Driver) pump() *audioPump {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.call == nil {
		return nil
	}
	return d.call.pump
}

// ReadAudio returns the next downlink frame of the current call.
func (d *Driver) ReadAudio(ctx context.Context) (modem.Frame, error) {
	p := d.pump()
	if p == nil {
		return modem.Frame{}, modem.ErrNoCall
	}
	return p.read(ctx)
}

// WriteAudio queues an uplink frame; without open audio it is dropped.
func (d *Driver) WriteAudio(f modem.Frame) {
	if p := d.pump(); p != nil {
		p.up.push(f)
	}
}
