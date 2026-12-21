package calls_test

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"simlink/gateway/internal/calls"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/core/coretest"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/modem/sim"
	"simlink/gateway/internal/seal"
	"simlink/gateway/internal/store"
)

// wait is the default patience for anything the tests expect to happen.
const wait = 5 * time.Second

// timeScale speeds up the sim's scripted calls: alerting after 75 ms,
// answered after 200 ms, busy after 100 ms.
const timeScale = 0.05

type hopts struct {
	core  core.Config
	sim   sim.Options
	calls calls.Config
	// wrap replaces the modem the gateway sees (e.g. a slow Dial).
	wrap func(*sim.Sim) modem.Modem
	// beforeRun runs after the service and manager exist, before either
	// runs (to plant leftover records).
	beforeRun func(h *harness)
}

type harness struct {
	t     *testing.T
	ctx   context.Context
	st    *store.Store
	svc   *core.Service
	sim   *sim.Sim
	mdm   modem.Modem
	mgr   *calls.Manager
	notif *coretest.Notifier
}

func testLogger() *slog.Logger {
	if os.Getenv("CALLS_TEST_LOG") != "" {
		return slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelDebug}))
	}
	return slog.New(slog.DiscardHandler)
}

func newHarness(t *testing.T, o hopts) *harness {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	st, err := store.Open(ctx, ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	if o.sim.TimeScale == 0 {
		o.sim.TimeScale = timeScale
	}
	o.sim.ScanInterval = -1
	o.sim.Logger = testLogger()
	sm := sim.New(o.sim)
	var mdm modem.Modem = sm
	if o.wrap != nil {
		mdm = o.wrap(sm)
	}
	n := coretest.NewNotifier(256)
	svc, err := core.New(ctx, core.Deps{Store: st, Modem: mdm, Notifier: n, Logger: testLogger()}, o.core)
	if err != nil {
		t.Fatal(err)
	}
	cfg := o.calls
	if cfg.Grace == 0 {
		cfg.Grace = 500 * time.Millisecond
	}
	if cfg.Liveness == 0 {
		cfg.Liveness = 10 * time.Second
	}
	if cfg.ReleaseTimeout == 0 {
		cfg.ReleaseTimeout = time.Second
	}
	cfg.Logger = testLogger()
	mgr := calls.New(svc, mdm, cfg)
	h := &harness{t: t, ctx: ctx, st: st, svc: svc, sim: sm, mdm: mdm, mgr: mgr, notif: n}
	if o.beforeRun != nil {
		o.beforeRun(h)
	}
	svcDone, mgrDone := make(chan struct{}), make(chan struct{})
	go func() { _ = svc.Run(ctx); close(svcDone) }()
	go func() { _ = mgr.Run(ctx); close(mgrDone) }()
	t.Cleanup(func() {
		cancel()
		for _, d := range []chan struct{}{mgrDone, svcDone} {
			select {
			case <-d:
			case <-time.After(15 * time.Second):
				t.Error("Run did not return")
			}
		}
		sm.Close()
		st.Close()
	})
	return h
}

// pair registers a device directly with core.
func (h *harness) pair(name string) string {
	h.t.Helper()
	res := h.pairFull(name)
	return res.DeviceID
}

func (h *harness) pairFull(name string) core.PairResult {
	h.t.Helper()
	code, _, err := h.svc.CreatePairingCode(h.ctx)
	if err != nil {
		h.t.Fatal(err)
	}
	res, err := h.svc.Pair(h.ctx, core.PairRequest{Code: code, DeviceName: name, Source: name})
	if err != nil {
		h.t.Fatal(err)
	}
	return res
}

// ring makes the sim ring with number for ring (scaled) and returns the
// id of the call record, learnt from the VoIP push core sends for it.
func (h *harness) ring(number string, ring time.Duration) string {
	h.t.Helper()
	if err := h.sim.IncomingCall(number, ring); err != nil {
		h.t.Fatal(err)
	}
	return h.waitNotif("call").Call.ID
}

// waitNotif waits for a notification of kind, skipping others.
func (h *harness) waitNotif(kind string) coretest.Notification {
	h.t.Helper()
	deadline := time.Now().Add(wait)
	for {
		n, ok := h.notif.Next(time.Until(deadline))
		if !ok {
			h.t.Fatalf("no %q notification", kind)
		}
		if n.Kind == kind {
			return n
		}
	}
}

// noNotif checks that no notification of kind arrives within d.
func (h *harness) noNotif(kind string, d time.Duration) {
	h.t.Helper()
	deadline := time.Now().Add(d)
	for {
		n, ok := h.notif.Next(time.Until(deadline))
		if !ok {
			return
		}
		if n.Kind == kind {
			h.t.Fatalf("unexpected %q notification for %s", kind, n.Call.ID)
		}
	}
}

func (h *harness) record(id string) store.Call {
	h.t.Helper()
	c, err := h.svc.GetCall(h.ctx, id)
	if err != nil {
		h.t.Fatalf("call %s: %v", id, err)
	}
	return c
}

// waitResult waits until the record of id has a result and returns it.
func (h *harness) waitResult(id string) store.Call {
	h.t.Helper()
	var c store.Call
	eventually(h.t, "call "+id+" to end", func() bool {
		c = h.record(id)
		return !c.Live()
	})
	return c
}

// waitIdle waits until the module and core both say there is no call and
// the manager has released the module for the next one.
func (h *harness) waitIdle() {
	h.t.Helper()
	eventually(h.t, "module idle", func() bool {
		return !h.sim.Status().InCall && !h.svc.Status().Modem.InCall && h.mgr.CurrentCall() == ""
	})
}

func eventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(wait)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// --- the phone side of a call channel ---

var errClosed = errors.New("fake conn closed")

// ctl is a decoded home → app control message, with how many audio
// frames had arrived before it.
type ctl struct {
	T           string          `json:"t"`
	CallID      string          `json:"call_id"`
	State       string          `json:"state"`
	Codec       string          `json:"codec"`
	PTime       int             `json:"ptime"`
	Result      string          `json:"result"`
	Cause       string          `json:"cause"`
	Code        string          `json:"code"`
	N           json.RawMessage `json:"n"`
	audioBefore int64
	at          time.Time
}

type frame struct {
	seq     uint32
	payload []byte
}

// phone is a fake app on one call channel. Its conn is the gateway's
// callconn.Conn; everything the gateway sends is decoded and checked.
type phone struct {
	t   *testing.T
	dev string

	in    chan []byte
	ctl   chan ctl
	audio chan frame

	closed    chan struct{}
	closeOnce sync.Once
	closeCode atomic.Int64
	audioN    atomic.Int64
	served    chan struct{}
}

type fakeConn struct{ p *phone }

func (c fakeConn) DeviceID() string   { return c.p.dev }
func (c fakeConn) RemoteAddr() string { return "192.0.2.10" }

func (c fakeConn) Recv(ctx context.Context) ([]byte, error) {
	select {
	case b := <-c.p.in:
		return b, nil
	case <-c.p.closed:
		return nil, errClosed
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (c fakeConn) Send(ctx context.Context, msg []byte) error {
	p := c.p
	select {
	case <-p.closed:
		return errClosed
	default:
	}
	cm, err := seal.DecodeCallMessage(msg)
	if err != nil {
		p.t.Errorf("gateway sent an undecodable message: %v", err)
		return nil
	}
	if cm.Type == seal.CallAudio {
		p.audioN.Add(1)
		select {
		case p.audio <- frame{seq: cm.Seq, payload: append([]byte(nil), cm.Audio...)}:
		default: // the test is not reading audio
		}
		return nil
	}
	if want := 1 + 256; len(msg) != want && len(cm.Control) < 250 {
		p.t.Errorf("short control message is %d bytes, want %d (padded)", len(msg), want)
	}
	var m ctl
	if err := json.Unmarshal(cm.Control, &m); err != nil {
		p.t.Errorf("gateway sent bad control JSON %q: %v", cm.Control, err)
		return nil
	}
	m.audioBefore = p.audioN.Load()
	m.at = time.Now()
	select {
	case p.ctl <- m:
	default:
		p.t.Error("control backlog on the fake phone")
	}
	return nil
}

func (c fakeConn) Close(code int, reason string) error {
	c.p.closeOnce.Do(func() {
		c.p.closeCode.Store(int64(code))
		close(c.p.closed)
	})
	return nil
}

// connect opens a channel from device dev and serves it.
func (h *harness) connect(dev string) *phone {
	p := &phone{
		t: h.t, dev: dev,
		in:     make(chan []byte, 256),
		ctl:    make(chan ctl, 64),
		audio:  make(chan frame, 4096),
		closed: make(chan struct{}),
		served: make(chan struct{}),
	}
	go func() {
		defer close(p.served)
		h.mgr.ServeCall(h.ctx, fakeConn{p})
	}()
	h.t.Cleanup(func() {
		p.drop()
		select {
		case <-p.served:
		case <-time.After(wait):
			h.t.Error("ServeCall did not return after the channel closed")
		}
	})
	return p
}

func (p *phone) sendRaw(b []byte) {
	p.t.Helper()
	select {
	case p.in <- b:
	case <-p.closed:
	case <-time.After(wait):
		p.t.Fatal("gateway is not reading")
	}
}

func (p *phone) send(v any) {
	p.t.Helper()
	b, err := seal.MarshalControl(v)
	if err != nil {
		p.t.Fatal(err)
	}
	p.sendRaw(b)
}

func (p *phone) attach(id string) {
	p.send(map[string]any{"t": "attach", "call_id": id, "codecs": []string{"pcmu"}})
}

func (p *phone) dial(id, to string) {
	p.send(map[string]any{"t": "dial", "call_id": id, "to": to, "codecs": []string{"pcmu"}})
}

func (p *phone) hangup(reason string) { p.send(map[string]any{"t": "hangup", "reason": reason}) }

func (p *phone) sendAudio(seq uint32, payload []byte) { p.sendRaw(seal.EncodeAudio(seq, payload)) }

// drop simulates losing the channel (network change, edge restart).
func (p *phone) drop() {
	p.closeOnce.Do(func() {
		p.closeCode.Store(-1)
		close(p.closed)
	})
}

func (p *phone) next() ctl {
	p.t.Helper()
	select {
	case m := <-p.ctl:
		return m
	case <-time.After(wait):
		p.t.Fatal("no control message from the gateway")
	}
	return ctl{}
}

// expectState waits for the next control message and checks it is a
// state message with state (and result, when given).
func (p *phone) expectState(state, result string) ctl {
	p.t.Helper()
	m := p.next()
	if m.T != "state" || m.State != state || (result != "" && m.Result != result) {
		p.t.Fatalf("got %+v, want state %s %s", m, state, result)
	}
	if m.Codec != "pcmu" || m.PTime != 20 {
		p.t.Errorf("state without codec/ptime: %+v", m)
	}
	if state != "ended" && m.Result != "" {
		p.t.Errorf("result on a non-ended state: %+v", m)
	}
	return m
}

func (p *phone) expectError(code string) {
	p.t.Helper()
	m := p.next()
	if m.T != "error" || m.Code != code {
		p.t.Fatalf("got %+v, want error %s", m, code)
	}
	p.expectClosed(1000)
}

func (p *phone) expectClosed(code int) {
	p.t.Helper()
	select {
	case <-p.closed:
	case <-time.After(wait):
		p.t.Fatalf("channel not closed (want %d)", code)
	}
	if got := p.closeCode.Load(); got != int64(code) {
		p.t.Fatalf("closed with %d, want %d", got, code)
	}
}

func (p *phone) isClosed() bool {
	select {
	case <-p.closed:
		return true
	default:
		return false
	}
}

// nextFrame waits for a downlink frame.
func (p *phone) nextFrame() frame {
	p.t.Helper()
	select {
	case f := <-p.audio:
		return f
	case <-time.After(wait):
		p.t.Fatal("no downlink audio")
	}
	return frame{}
}

// drainAudio discards buffered downlink frames.
func (p *phone) drainAudio() {
	for {
		select {
		case <-p.audio:
		default:
			return
		}
	}
}

// newCallID is an app-generated call id.
func newCallID() string { return core.NewCallID() }
