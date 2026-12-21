package calls

import (
	"context"
	"errors"
	"log/slog"
	"sync/atomic"
	"time"

	"simlink/gateway/internal/audio"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/numbers"
	"simlink/gateway/internal/store"
)

// call is one call and its actor. Fields below the mailbox are owned by
// the actor goroutine; everything else touches them only through post or
// exec.
type call struct {
	m        *Manager
	id       string
	incoming bool
	log      *slog.Logger

	box    *mailbox
	exited chan struct{} // closed when the actor has stopped

	// down is the channel downlink audio goes to; the audio goroutine
	// reads it for every frame.
	down atomic.Pointer[channel]

	// --- actor state ---
	number    string // as dialled or as the module reported it
	phase     string // ringing, dialing, alerting, active, ended
	answering bool   // incoming: an answer is under way on the module
	answered  bool   // the call was connected
	owner     string // device that dialled or answered
	ownerCh   *channel
	chans     map[*channel]struct{}
	result    string // final result (record), set when ended
	cause     string

	modemHas   bool // the module has (or had) this call
	modemEnded bool // the module reported the end
	shutting   bool // the manager is stopping: do not wait for the module
	released   bool

	dialPending   bool
	dialCancel    context.CancelFunc
	answerPending bool
	answerCancel  context.CancelFunc
	audioCancel   context.CancelFunc
	dtmfCancel    context.CancelFunc
	dtmfQ         chan string

	grace        *time.Timer
	graceGen     int
	releaseTimer *time.Timer
}

func newCall(m *Manager, id string, incoming bool, number string) *call {
	return &call{
		m: m, id: id, incoming: incoming, number: number,
		log:    m.log.With("call", id),
		box:    newMailbox(),
		exited: make(chan struct{}),
		chans:  map[*channel]struct{}{},
	}
}

func (c *call) start() { go c.run() }

func (c *call) run() {
	defer close(c.exited)
	for {
		<-c.box.wake
		for _, f := range c.box.take() {
			f()
			if c.released {
				return
			}
		}
	}
}

// exec runs f on the actor and waits for it. errGone means the actor had
// already stopped and f did not run.
func (c *call) exec(ctx context.Context, f func()) error {
	done := make(chan struct{})
	c.box.post(func() {
		defer close(done)
		f()
	})
	select {
	case <-done:
		return nil
	case <-c.exited:
		select {
		case <-done:
			return nil
		default:
			return errGone
		}
	case <-ctx.Done():
		return ctx.Err()
	}
}

// post runs f on the actor later; dropped if the actor has stopped.
func (c *call) post(f func()) { c.box.post(f) }

func (c *call) ended() bool { return c.phase == stateEnded }

// claimed reports whether the call belongs to one device now: an outgoing
// call always (its dialler), an incoming one once a device answers.
func (c *call) claimed() bool { return !c.incoming || c.answering || c.answered }

func (c *call) state() stateMsg { return newState(c.id, c.phase, c.result, c.cause) }

// --- channels ---

// attach adds ch to the call and sends the current state. A device other
// than the one holding a claimed call is told answered_elsewhere; the
// holder's new channel takes over (re-attach after a channel loss). It
// reports whether ch stays attached.
func (c *call) attach(ch *channel) bool {
	if c.ended() {
		ch.finish(c.state())
		return false
	}
	if c.claimed() && ch.dev != c.owner {
		ch.finish(newState(c.id, stateEnded, resultAnsweredElsewhere, ""))
		return false
	}
	c.chans[ch] = struct{}{}
	ch.send(c.state())
	if c.claimed() {
		if old := c.ownerCh; old != nil && old != ch {
			// The app reconnected before we noticed the old channel die.
			delete(c.chans, old)
			old.uplink.Store(false)
			old.closeWith(1000, "replaced by a newer channel")
		}
		c.setOwnerChannel(ch)
		c.log.Info("calls: owner channel attached", "device", ch.dev)
	} else {
		c.log.Info("calls: device attached", "device", ch.dev, "devices", len(c.chans))
	}
	return true
}

// setOwnerChannel routes audio to and from ch (nil: nowhere). The state
// message has already been queued, so it reaches the app before audio.
func (c *call) setOwnerChannel(ch *channel) {
	if old := c.ownerCh; old != nil && old != ch {
		old.uplink.Store(false)
	}
	c.ownerCh = ch
	c.down.Store(ch)
	if ch != nil {
		c.stopGrace()
		ch.uplink.Store(!c.ended())
	}
}

// detach handles a channel that is gone. Losing the owner's channel of a
// claimed call starts the grace period; other channels just leave.
func (c *call) detach(ch *channel) {
	if _, ok := c.chans[ch]; !ok {
		return
	}
	delete(c.chans, ch)
	ch.uplink.Store(false)
	if ch != c.ownerCh {
		return
	}
	c.ownerCh = nil
	c.down.CompareAndSwap(ch, nil)
	if c.ended() {
		return
	}
	c.log.Info("calls: owner channel lost; holding the call", "grace", c.m.cfg.Grace)
	c.startGrace()
}

func (c *call) startGrace() {
	c.stopGrace()
	c.graceGen++
	gen := c.graceGen
	c.grace = time.AfterFunc(c.m.cfg.Grace, func() {
		c.post(func() {
			if gen != c.graceGen || c.ownerCh != nil || c.ended() {
				return
			}
			c.log.Info("calls: nobody re-attached within the grace period; hanging up")
			c.finish("", "channel_lost", true)
		})
	})
}

func (c *call) stopGrace() {
	if c.grace != nil {
		c.grace.Stop()
		c.grace = nil
	}
	c.graceGen++
}

// lose ends ch's part in the call: the call goes on elsewhere.
func (c *call) lose(ch *channel) {
	delete(c.chans, ch)
	ch.uplink.Store(false)
	ch.finish(newState(c.id, stateEnded, resultAnsweredElsewhere, ""))
}

// dismiss removes a channel that is not the owner's once the call is
// claimed: another device's hears answered_elsewhere; a stale second
// channel of the owner's device is just closed.
func (c *call) dismiss(ch *channel) {
	if ch.dev != c.owner {
		c.lose(ch)
		return
	}
	delete(c.chans, ch)
	ch.uplink.Store(false)
	ch.closeWith(1000, "replaced by a newer channel")
}

// control applies one control message from an attached channel.
func (c *call) control(ch *channel, msg inMsg) {
	if _, ok := c.chans[ch]; !ok {
		return // detached or replaced meanwhile
	}
	switch msg.T {
	case msgAnswer:
		c.answer(ch)
	case msgHangup:
		c.hangupFrom(ch, msg.Reason)
	case msgDTMF:
		c.dtmf(ch, msg.Digits)
	case msgAttach, msgDial:
		c.log.Debug("calls: ignoring a second attach/dial on a channel")
	default:
		c.log.Debug("calls: ignoring unknown control message", "t", msg.T)
	}
}

// --- incoming ---

// answer: the first device to answer wins; any other attached device is
// told answered_elsewhere at once, so its phone stops ringing while the
// module picks up (which can take seconds right after another call).
func (c *call) answer(ch *channel) {
	if !c.incoming || c.ended() {
		return
	}
	if c.claimed() {
		if ch.dev != c.owner {
			c.lose(ch)
		}
		return
	}
	c.answering = true
	c.owner = ch.dev
	// Persist the owner at once so that HTTP hangup from another device
	// is refused (not_owner) while the module is still picking up.
	if _, err := c.m.svc.UpdateCall(c.m.bg, c.id, func(r *store.Call) error {
		r.Owner = ch.dev
		return nil
	}); err != nil {
		c.log.Error("calls: cannot record the answering device", "err", err)
	}
	for other := range c.chans {
		if other != ch {
			c.dismiss(other)
		}
	}
	c.setOwnerChannel(ch)
	c.startAudio() // frames flow as soon as the module opens the audio path
	c.log.Info("calls: answering", "device", ch.dev)

	ctx, cancel := context.WithTimeout(c.m.bg, c.m.cfg.ModemTimeout)
	c.answerPending, c.answerCancel = true, cancel
	c.m.goBG(func(context.Context) {
		err := c.m.mdm.Answer(ctx)
		cancel()
		c.post(func() { c.answerDone(err) })
	})
}

func (c *call) answerDone(err error) {
	c.answerPending, c.answerCancel = false, nil
	switch {
	case c.ended():
		if err == nil {
			// Ended (hung up, rejected) while the module was picking up.
			c.m.hangupModem("answered after the call ended")
		}
	case err != nil:
		c.log.Warn("calls: answer failed", "err", err)
		// ErrNoCall: the caller gave up meanwhile; the module's end event
		// follows, and the result is the same.
		c.finish("", "answer_failed", !errors.Is(err, modem.ErrNoCall))
	default:
		c.becomeActive()
	}
	c.maybeRelease()
}

// reject is POST /v1/calls/{id}/reject on a call in progress.
func (c *call) reject(deviceID string) error {
	if c.ended() {
		return nil
	}
	if !c.incoming {
		return &core.Error{Status: core.ErrConflict.Status, Code: core.ErrConflict.Code, Message: "去电不能拒接"}
	}
	if c.answering || c.answered {
		return &core.Error{Status: core.ErrConflict.Status, Code: core.ErrConflict.Code, Message: "通话已被接听"}
	}
	c.log.Info("calls: rejected over HTTP", "device", deviceID)
	c.finish(store.ResultRejected, "rejected", true)
	return nil
}

// --- outgoing ---

// startDial asks the module to dial without waiting for it: the real
// driver may hold the call for seconds after the previous one, and the app
// must see "dialing" at once and be able to hang up meanwhile.
func (c *call) startDial() {
	c.startAudio() // early media: ringback and announcements
	ctx, cancel := context.WithTimeout(c.m.bg, c.m.cfg.ModemTimeout)
	c.dialPending, c.dialCancel = true, cancel
	number := c.number
	c.log.Info("calls: dialling", "peer", numbers.Mask(number))
	c.m.goBG(func(context.Context) {
		var err error
		if err = ctx.Err(); err == nil {
			err = c.m.mdm.Dial(ctx, number)
		}
		cancel()
		c.post(func() { c.dialDone(err) })
	})
}

func (c *call) dialDone(err error) {
	c.dialPending, c.dialCancel = false, nil
	switch {
	case err == nil:
		c.modemHas = true
		if c.ended() {
			// Hung up while the module was placing the call.
			c.m.hangupModem("dialled after the call ended")
		}
	case !c.ended():
		c.log.Warn("calls: dial failed", "err", err)
		c.finish(store.ResultFailed, "dial_failed", false)
	}
	c.maybeRelease()
}

// --- both directions ---

// hangupFrom is a "hangup" message. Before anyone answers an incoming
// call, decline and busy reject it for every device; other reasons end it
// as missed (docs/api.md 3.8). On a claimed call only the holder ends it.
func (c *call) hangupFrom(ch *channel, reason string) {
	if c.ended() {
		return
	}
	if !c.claimed() {
		res := store.ResultMissed
		if reason == reasonDecline || reason == reasonBusy {
			res = store.ResultRejected
		}
		c.log.Info("calls: hung up before answer", "device", ch.dev, "reason", reason)
		c.finish(res, "hangup_"+safeReason(reason), true)
		return
	}
	if ch.dev != c.owner {
		c.lose(ch)
		return
	}
	c.log.Info("calls: hung up by the app", "reason", reason)
	c.finish("", "hangup_"+safeReason(reason), true)
}

// hangupHTTP is POST /v1/calls/{id}/hangup on a call in progress.
func (c *call) hangupHTTP(deviceID string) {
	if c.ended() {
		return
	}
	c.log.Info("calls: hung up over HTTP", "device", deviceID)
	c.finish("", "hangup", true)
}

// readyState is the answer to POST /v1/calls/{id}/ready.
func (c *call) readyState(deviceID string) (string, string) {
	switch {
	case c.ended():
		return stateEnded, c.result
	case c.incoming && c.claimed() && deviceID != c.owner:
		return stateEnded, resultAnsweredElsewhere
	}
	return c.phase, ""
}

func safeReason(r string) string {
	switch r {
	case reasonNormal, reasonDecline, reasonBusy, reasonFailed:
		return r
	case "":
		return reasonNormal
	}
	return "other"
}

func (c *call) dtmf(ch *channel, digits string) {
	if ch != c.ownerCh || c.phase != stateActive {
		c.log.Debug("calls: DTMF ignored outside the owner's active call")
		return
	}
	if !validDTMF(digits) {
		c.log.Info("calls: invalid DTMF ignored")
		return
	}
	if c.dtmfQ == nil {
		ctx, cancel := context.WithCancel(c.m.bg)
		c.dtmfCancel = cancel
		q := make(chan string, 16)
		c.dtmfQ = q
		// One goroutine plays digits in order; AT+VTS takes a moment per
		// digit and must not hold up the actor.
		c.m.goBG(func(context.Context) {
			for {
				select {
				case <-ctx.Done():
					return
				case d := <-q:
					if err := c.m.mdm.SendDTMF(ctx, d); err != nil && ctx.Err() == nil {
						c.log.Warn("calls: DTMF failed", "digits", len(d), "err", err)
					}
				}
			}
		})
	}
	select {
	case c.dtmfQ <- digits:
	default:
		c.log.Warn("calls: DTMF queue full; digits dropped", "digits", len(digits))
	}
}

// onModem applies a module call event (at: when core received it).
func (c *call) onModem(mc modem.Call, at int64) {
	if c.modemEnded {
		// The module has already ended this call, so the event is about
		// the next one (it can ring while we finish an in-flight Answer).
		c.m.nextCallEvent(mc, at)
		return
	}
	if mc.State == modem.CallEnded {
		c.modemEnded = true
		if !c.ended() {
			res := c.endResult(mc)
			c.log.Info("calls: module ended the call", "reason", mc.Reason.String(), "result", res)
			c.finish(res, "module_"+mc.Reason.String(), false)
		}
		c.maybeRelease()
		return
	}
	c.modemHas = true
	if c.ended() {
		return
	}
	switch mc.State {
	case modem.CallRinging:
		if c.incoming && c.number == "" && mc.Number != "" {
			// The number came after the first report (RING before +CLIP).
			c.number = mc.Number
			if _, err := c.m.svc.UpdateCall(c.m.bg, c.id, func(r *store.Call) error {
				r.Peer = mc.Number
				return nil
			}); err != nil {
				c.log.Error("calls: cannot record the caller's number", "err", err)
			}
		}
	case modem.CallAlerting:
		if !c.incoming && c.phase == stateDialing {
			c.phase = stateAlerting
			c.broadcast()
		}
	case modem.CallActive:
		c.becomeActive()
	}
}

// endResult maps the module's end of a call we had not ended ourselves to
// a record result (docs/api.md 3.6, 6.3 point 5).
func (c *call) endResult(mc modem.Call) string {
	if c.answered || mc.WasActive {
		return store.ResultAnswered
	}
	if c.incoming {
		// Whatever ended it (the caller gave up, the network, the module
		// going away), nobody took the call: it is a missed call, and the
		// missed-call push is the user's only trace of it.
		return store.ResultMissed
	}
	switch mc.Reason {
	case modem.EndBusy:
		return store.ResultBusy
	case modem.EndLocal:
		return store.ResultCancelled
	}
	return store.ResultFailed // no answer, unreachable, rejected, module lost
}

// becomeActive marks the call connected: the record gets answer_ts and its
// owner, the owner's channel hears "active", anyone else still attached
// to an incoming call hears answered_elsewhere.
func (c *call) becomeActive() {
	if c.ended() || c.phase == stateActive {
		return
	}
	c.phase = stateActive
	c.answered = true
	c.answering = false
	if c.incoming && c.ownerCh == nil && c.owner == "" {
		c.log.Warn("calls: module connected a call nobody answered")
	}
	if _, err := c.m.svc.MarkCallAnswered(c.m.bg, c.id, c.owner); err != nil {
		c.log.Error("calls: cannot record the answer", "err", err)
	}
	for ch := range c.chans {
		if ch == c.ownerCh {
			ch.send(c.state())
		} else {
			c.dismiss(ch)
		}
	}
	c.log.Info("calls: connected")
}

func (c *call) broadcast() {
	st := c.state()
	for ch := range c.chans {
		ch.send(st)
	}
}

// finish ends the call: result "" applies the rules of docs/api.md 3.8
// (answered if connected, else missed for incoming and cancelled for
// outgoing). With hangup the module is told to drop the call. Every
// attached channel gets "ended" and is closed.
func (c *call) finish(result, cause string, hangup bool) {
	if c.ended() {
		return
	}
	c.phase = stateEnded
	c.cause = cause
	c.stopGrace()
	if c.audioCancel != nil {
		c.audioCancel()
		c.audioCancel = nil
	}
	if c.dtmfCancel != nil {
		c.dtmfCancel()
		c.dtmfCancel = nil
	}
	c.down.Store(nil)
	if c.dialCancel != nil {
		c.dialCancel() // stops a dial the driver is still holding back
	}
	if c.answerCancel != nil {
		c.answerCancel()
	}
	if hangup && (c.modemHas || c.dialPending || c.answerPending) {
		c.m.hangupModem(cause)
	}
	rec, err := c.m.svc.EndCall(c.m.bg, c.id, result)
	if err != nil {
		if r, gerr := c.m.svc.GetCall(c.m.bg, c.id); gerr == nil && !r.Live() {
			rec, err = r, nil
		}
	}
	if err != nil {
		c.log.Error("calls: cannot record the end of the call", "err", err)
		rec.Result = result
		if rec.Result == "" {
			rec.Result = c.defaultResult()
		}
	}
	c.result = rec.Result
	st := c.state()
	for ch := range c.chans {
		ch.uplink.Store(false)
		ch.finish(st)
	}
	clear(c.chans)
	c.ownerCh = nil
	c.log.Info("calls: call ended", "result", c.result, "cause", cause)
	c.maybeRelease()
}

func (c *call) defaultResult() string {
	switch {
	case c.answered:
		return store.ResultAnswered
	case c.incoming:
		return store.ResultMissed
	}
	return store.ResultCancelled
}

// shutdown ends the call because the gateway is stopping. A ringing call
// nobody answered is left to ring out on the module (hanging up would
// reject the caller); anything else is hung up, since nobody can hear it.
func (c *call) shutdown() {
	c.shutting = true
	c.finish("", "shutdown", c.claimed())
	c.maybeRelease()
}

// maybeRelease frees the module slot once the call has ended, no module
// operation is in flight, and the module has confirmed the end (or we
// gave up waiting), so the next call never meets this one's tail.
func (c *call) maybeRelease() {
	if !c.ended() || c.released || c.dialPending || c.answerPending {
		return
	}
	if c.modemHas && !c.modemEnded && !c.shutting {
		if c.releaseTimer == nil {
			c.releaseTimer = time.AfterFunc(c.m.cfg.ReleaseTimeout, func() {
				c.post(func() {
					if !c.modemEnded {
						c.log.Warn("calls: module did not confirm the end of the call; releasing anyway")
						c.modemEnded = true
					}
					c.maybeRelease()
				})
			})
		}
		return
	}
	if c.releaseTimer != nil {
		c.releaseTimer.Stop()
	}
	c.released = true
	c.m.release(c)
}

// --- audio ---

// startAudio starts the downlink pump for this call (once). It polls until
// the module opens the audio path, which for an outgoing call may only
// happen after the driver's pause between calls.
func (c *call) startAudio() {
	if c.audioCancel != nil {
		return
	}
	ctx, cancel := context.WithCancel(c.m.bg)
	c.audioCancel = cancel
	c.m.goBG(func(context.Context) { c.pumpDown(ctx) })
}

// pumpDown reads the module's downlink and offers each frame to the owning
// channel. It never waits for a channel: a frame the channel cannot take
// right now is dropped and counted (the channel's liveness rules decide
// whether it is dead).
func (c *call) pumpDown(ctx context.Context) {
	var frames, idle int64
	defer func() {
		c.log.Debug("calls: downlink stopped", "frames", frames, "unrouted", idle)
	}()
	payload := make([]byte, 0, audio.FrameBytes)
	poll := time.NewTimer(0)
	defer poll.Stop()
	for {
		f, err := c.m.mdm.ReadAudio(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			// No audio path yet (or any more): look again shortly.
			poll.Reset(ptimeMS * time.Millisecond)
			select {
			case <-ctx.Done():
				return
			case <-poll.C:
			}
			continue
		}
		frames++
		ch := c.down.Load()
		if ch == nil {
			idle++
			continue
		}
		payload = audio.EncodeFrame(payload[:0], &f)
		ch.offerAudio(payload)
	}
}
