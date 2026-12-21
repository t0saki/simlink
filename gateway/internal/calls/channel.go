package calls

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"

	"simlink/gateway/internal/audio"
	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/seal"
	"simlink/gateway/internal/store"
)

// WebSocket close codes used on call channels.
const (
	closeNormal        = 1000 // after "ended" or "error"
	closeGoingAway     = 1001
	closeProtocolError = 1002 // the first message was not attach or dial, or a message did not decode
	closePolicy        = 1008 // the device is no longer paired
	closeInternal      = 1011
	closeTryAgainLater = 1013 // the call service is not running
)

// controlQueue bounds control messages waiting for the transport. A few
// are normal; this many means the peer has stopped reading.
const controlQueue = 32

// channel is one call channel (one Conn). Control messages and audio go
// out through a sender goroutine fed by two queues: control is never
// dropped (a full queue means the peer is dead), audio is dropped when the
// peer cannot keep up, so nobody upstream ever waits for the network.
type channel struct {
	m    *Manager
	conn callconn.Conn
	dev  string
	log  *slog.Logger

	ctrl       chan outMsg
	audio      chan []byte
	stop       chan struct{}
	stopOnce   sync.Once
	senderDone chan struct{}
	finished   atomic.Bool // a final message or close is queued: send nothing more

	seq     atomic.Uint32 // next downlink audio seq; restarts at 0 per channel
	uplink  atomic.Bool   // uplink audio from this channel goes to the module
	sent    atomic.Int64
	dropped atomic.Int64
	upOK    atomic.Int64
	upBad   atomic.Int64
}

type outMsg struct {
	data      []byte
	closeCode int // after data (if any), close the channel with this code
	reason    string
}

func newChannel(m *Manager, conn callconn.Conn) *channel {
	return &channel{
		m: m, conn: conn, dev: conn.DeviceID(),
		log:        m.log.With("device", conn.DeviceID()),
		ctrl:       make(chan outMsg, controlQueue),
		audio:      make(chan []byte, m.cfg.AudioQueue),
		stop:       make(chan struct{}),
		senderDone: make(chan struct{}),
	}
}

// ServeCall runs one call channel (callconn.Handler): the first message
// must be attach or dial; after that control messages go to the call and
// uplink audio to the module, until the channel ends.
func (m *Manager) ServeCall(ctx context.Context, conn callconn.Conn) {
	ch := newChannel(m, conn)
	if err := m.waitReady(ctx); err != nil {
		_ = conn.Close(closeTryAgainLater, "calls unavailable")
		return
	}
	if !m.register(ch) {
		_ = conn.Close(closeGoingAway, "gateway shutting down")
		return
	}
	defer m.unregister(ch)
	go ch.sender(ctx)
	defer ch.teardown()

	raw, err := ch.recv(ctx)
	if err != nil {
		return
	}
	// When the channel is refused (or the call has ended), the reply is
	// queued with a close behind it; the loop below keeps reading until
	// the sender has delivered both and the Conn fails.
	var c *call
	if first, ok := ch.parseFirst(raw); ok {
		switch first.T {
		case msgAttach:
			c = m.bindAttach(ctx, ch, first)
		case msgDial:
			c = m.bindDial(ctx, ch, first)
		}
	}
	if c != nil {
		defer c.post(func() { c.detach(ch) })
	}

	for {
		raw, err := ch.recv(ctx)
		if err != nil {
			return
		}
		cm, err := seal.DecodeCallMessage(raw)
		if err != nil {
			ch.log.Info("calls: undecodable message; closing the channel", "err", err)
			_ = conn.Close(closeProtocolError, "malformed message")
			return
		}
		if cm.Type == seal.CallAudio {
			ch.uplinkAudio(cm.Audio)
			continue
		}
		var msg inMsg
		if err := json.Unmarshal(cm.Control, &msg); err != nil {
			ch.log.Info("calls: control message with unexpected field types ignored")
			continue
		}
		if msg.T == msgPing {
			ch.send(pongMsg{T: msgPong, N: msg.N})
			continue
		}
		if c != nil {
			c.post(func() { c.control(ch, msg) })
		}
	}
}

func (m *Manager) register(ch *channel) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return false
	}
	m.chans[ch] = struct{}{}
	return true
}

func (m *Manager) unregister(ch *channel) {
	m.mu.Lock()
	delete(m.chans, ch)
	m.mu.Unlock()
}

// recv waits for the next message, at most the liveness interval: the
// app pings every 5 s when no audio flows, so silence that long is a dead
// channel (transport.md 6.2).
func (ch *channel) recv(ctx context.Context) ([]byte, error) {
	rctx, cancel := context.WithTimeout(ctx, ch.m.cfg.Liveness)
	defer cancel()
	b, err := ch.conn.Recv(rctx)
	if err != nil && errors.Is(rctx.Err(), context.DeadlineExceeded) && ctx.Err() == nil {
		ch.log.Info("calls: channel silent for too long; considered dead")
	}
	return b, err
}

// parseFirst checks that the first message is attach or dial. A dial or
// attach with fields of the wrong type is a bad request (answered with
// "error"); anything else closes the channel.
func (ch *channel) parseFirst(raw []byte) (inMsg, bool) {
	cm, err := seal.DecodeCallMessage(raw)
	if err != nil || cm.Type != seal.CallControl {
		_ = ch.conn.Close(closeProtocolError, "first message must be attach or dial")
		return inMsg{}, false
	}
	var msg inMsg
	if err := json.Unmarshal(cm.Control, &msg); err != nil {
		var t struct {
			T string `json:"t"`
		}
		if json.Unmarshal(cm.Control, &t) == nil && (t.T == msgAttach || t.T == msgDial) {
			ch.fail(codeBadRequest)
			return inMsg{}, false
		}
		_ = ch.conn.Close(closeProtocolError, "first message must be attach or dial")
		return inMsg{}, false
	}
	if msg.T != msgAttach && msg.T != msgDial {
		_ = ch.conn.Close(closeProtocolError, "first message must be attach or dial")
		return inMsg{}, false
	}
	return msg, true
}

// bindAttach claims an existing call (transport.md 6.2, api.md 6.1).
func (m *Manager) bindAttach(ctx context.Context, ch *channel, msg inMsg) *call {
	id, ok := normalizeCallID(msg.CallID)
	if !ok || !codecsOK(msg.Codecs) {
		ch.fail(codeBadRequest)
		return nil
	}
	return m.attachChannel(ctx, ch, id)
}

// attachChannel attaches ch to the call id: the current call answers with
// its state; a finished one with "ended" and its result; an unknown one
// with not_found. It returns the call when ch may stay attached.
func (m *Manager) attachChannel(ctx context.Context, ch *channel, id string) *call {
	for range 2 {
		c, rec, err := m.lookup(ctx, id)
		switch {
		case errors.Is(err, core.ErrNotFound):
			ch.fail(codeNotFound)
			return nil
		case err != nil:
			ch.log.Error("calls: attach lookup failed", "err", err)
			ch.closeWith(closeInternal, "internal error")
			return nil
		case c == nil:
			ch.finish(newState(id, stateEnded, rec.Result, ""))
			return nil
		}
		var attached bool
		err = c.exec(ctx, func() { attached = c.attach(ch) })
		switch {
		case errors.Is(err, errGone):
			continue // released meanwhile: the record is final now
		case err != nil:
			// ctx ended; the attach may still run, so let the caller
			// detach the channel in any case.
			return c
		case attached:
			return c
		}
		return nil
	}
	ch.closeWith(closeInternal, "internal error")
	return nil
}

// bindDial places an outgoing call (docs/api.md 6.3).
func (m *Manager) bindDial(ctx context.Context, ch *channel, msg inMsg) *call {
	id, ok := normalizeCallID(msg.CallID)
	if !ok || msg.To == nil || strings.TrimSpace(*msg.To) == "" || !codecsOK(msg.Codecs) {
		ch.fail(codeBadRequest)
		return nil
	}
	return m.dial(ctx, ch, id, *msg.To)
}

// dial checks and records a new outgoing call and starts it. A repeated
// dial of a call that exists acts as attach (or reports its end). Refusals
// are an "error" message and leave no record.
func (m *Manager) dial(ctx context.Context, ch *channel, id, to string) *call {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		ch.fail(codeOffline)
		return nil
	}
	if c := m.cur; c != nil {
		same := c.id == id
		m.mu.Unlock()
		if same {
			return m.attachChannel(ctx, ch, id)
		}
		ch.fail(codeBusy)
		return nil
	}
	rec, err := m.svc.GetCall(ctx, id)
	switch {
	case err == nil:
		if rec.Live() {
			rec, err = m.endOrphanLocked(ctx, rec)
		}
		m.mu.Unlock()
		if err != nil {
			ch.log.Error("calls: dial lookup failed", "err", err)
			ch.closeWith(closeInternal, "internal error")
			return nil
		}
		ch.finish(newState(id, stateEnded, rec.Result, ""))
		return nil
	case !errors.Is(err, core.ErrNotFound):
		m.mu.Unlock()
		ch.log.Error("calls: dial lookup failed", "err", err)
		ch.closeWith(closeInternal, "internal error")
		return nil
	}
	peer, err := m.svc.PrepareDial(to)
	if err != nil {
		m.mu.Unlock()
		code := dialRefusal(err)
		ch.log.Info("calls: dial refused", "code", code)
		ch.fail(code)
		return nil
	}
	rec, err = m.svc.CreateCall(ctx, store.Call{ID: id, Peer: peer, Direction: store.DirOut, Owner: ch.dev})
	if err != nil {
		m.mu.Unlock()
		ch.log.Error("calls: cannot record outgoing call", "err", err)
		ch.closeWith(closeInternal, "internal error")
		return nil
	}
	c := newCall(m, rec.ID, false, peer)
	c.owner = ch.dev
	c.phase = stateDialing
	m.cur = c
	m.mu.Unlock()
	c.start()
	var attached bool
	err = c.exec(ctx, func() {
		attached = c.attach(ch) // sends "dialing" before the module is asked
		c.startDial()
	})
	if err != nil || attached {
		return c
	}
	return nil
}

// dialRefusal maps PrepareDial's error to the channel error code.
func dialRefusal(err error) string {
	e, _ := core.AsError(err)
	switch e.Code {
	case codeEmergency, codeOffline, codeBusy, codeBadRequest:
		return e.Code
	}
	return codeBadRequest
}

// --- sending ---

// send queues a control message.
func (ch *channel) send(v any) {
	if ch.finished.Load() {
		return
	}
	ch.enqueue(ch.encode(v), 0, "")
}

// finish queues a last control message, after which the channel closes
// normally (transport.md 6.2: after "ended" and after "error").
func (ch *channel) finish(v any) {
	if ch.finished.Swap(true) {
		return
	}
	ch.enqueue(ch.encode(v), closeNormal, "")
}

// fail refuses a dial or attach.
func (ch *channel) fail(code string) { ch.finish(errorMsg{T: msgError, Code: code}) }

// closeWith closes the channel once what is queued has gone out.
func (ch *channel) closeWith(code int, reason string) {
	if ch.finished.Swap(true) {
		return
	}
	ch.enqueue(nil, code, reason)
}

func (ch *channel) encode(v any) []byte {
	b, err := seal.MarshalControl(v)
	if err != nil {
		ch.log.Error("calls: cannot encode control message", "err", err)
		return nil
	}
	return b
}

func (ch *channel) enqueue(data []byte, code int, reason string) {
	select {
	case ch.ctrl <- outMsg{data: data, closeCode: code, reason: reason}:
	default:
		ch.log.Warn("calls: peer is not reading control messages; closing the channel")
		_ = ch.conn.Close(closeInternal, "send queue full")
	}
}

// offerAudio queues one downlink frame without ever blocking the module's
// reader. When the queue is full the oldest frame goes, which keeps the
// delay from growing; seq still advances, so the app can count the gap.
func (ch *channel) offerAudio(payload []byte) {
	if ch.finished.Load() {
		return
	}
	msg := seal.EncodeAudio(ch.seq.Add(1)-1, payload)
	select {
	case ch.audio <- msg:
		return
	default:
	}
	select {
	case <-ch.audio:
		ch.dropped.Add(1)
	default:
	}
	select {
	case ch.audio <- msg:
	default:
		ch.dropped.Add(1)
	}
}

// sender writes queued messages, control first.
func (ch *channel) sender(ctx context.Context) {
	defer close(ch.senderDone)
	for {
		select {
		case o := <-ch.ctrl:
			if !ch.write(ctx, o) {
				return
			}
			continue
		default:
		}
		select {
		case o := <-ch.ctrl:
			if !ch.write(ctx, o) {
				return
			}
		case a := <-ch.audio:
			if err := ch.conn.Send(ctx, a); err != nil {
				_ = ch.conn.Close(closeInternal, "send failed")
				return
			}
			ch.sent.Add(1)
		case <-ch.stop:
			return
		}
	}
}

func (ch *channel) write(ctx context.Context, o outMsg) bool {
	if o.data != nil {
		if err := ch.conn.Send(ctx, o.data); err != nil {
			_ = ch.conn.Close(closeInternal, "send failed")
			return false
		}
	}
	if o.closeCode != 0 {
		_ = ch.conn.Close(o.closeCode, o.reason)
		return false
	}
	return true
}

// teardown stops the sender and closes the Conn (a no-op if it is already
// closed with its proper code).
func (ch *channel) teardown() {
	ch.stopOnce.Do(func() { close(ch.stop) })
	_ = ch.conn.Close(closeGoingAway, "")
	<-ch.senderDone
	ch.log.Debug("calls: channel closed", "addr", ch.conn.RemoteAddr(),
		"down_sent", ch.sent.Load(), "down_dropped", ch.dropped.Load(),
		"up_frames", ch.upOK.Load(), "up_bad", ch.upBad.Load())
}

// --- receiving ---

// uplinkAudio passes a frame from the owning channel to the module. The
// driver paces the module side and keeps its own target-depth queue, so
// frames are handed over as they arrive.
func (ch *channel) uplinkAudio(payload []byte) {
	if !ch.uplink.Load() {
		return
	}
	f, err := audio.DecodeFrame(payload)
	if err != nil {
		ch.upBad.Add(1)
		return
	}
	ch.upOK.Add(1)
	ch.m.mdm.WriteAudio(f)
}
