package calls_test

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"

	"simlink/gateway/internal/calls"
	"simlink/gateway/internal/httpapi"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/modem/sim"
	"simlink/gateway/internal/seal"
	"simlink/gateway/internal/store"
)

// startOutgoing dials a normal number and waits until it is active.
func startOutgoing(h *harness, dev string) (*phone, string) {
	h.t.Helper()
	p := h.connect(dev)
	id := newCallID()
	p.dial(id, "10086")
	p.expectState("dialing", "")
	p.expectState("alerting", "")
	p.expectState("active", "")
	return p, id
}

// The channel drops mid-call and the app re-attaches within the grace
// period: the call goes on, state and audio resume, seq restarts at 0.
func TestChannelDropAndResume(t *testing.T) {
	h := newHarness(t, hopts{calls: calls.Config{Grace: time.Second}})
	a := h.pair("a")
	p, id := startOutgoing(h, a)
	p.nextFrame()
	p.drop()
	time.Sleep(300 * time.Millisecond)
	if rec := h.record(id); !rec.Live() {
		t.Fatalf("call ended inside the grace period: %+v", rec)
	}
	if !h.sim.Status().InCall {
		t.Fatal("module hung up inside the grace period")
	}

	// Another device cannot take the call over.
	other := h.connect(h.pair("b"))
	other.attach(id)
	other.expectState("ended", "answered_elsewhere")

	q := h.connect(a)
	q.attach(id)
	q.expectState("active", "")
	if f := q.nextFrame(); f.seq != 0 {
		t.Fatalf("first frame on the new channel has seq %d, want 0", f.seq)
	}
	if f := q.nextFrame(); f.seq != 1 {
		t.Fatalf("second frame seq %d", f.seq)
	}
	// Well past the original grace period the call is still up.
	time.Sleep(time.Second)
	if rec := h.record(id); !rec.Live() {
		t.Fatalf("call ended although the app re-attached: %+v", rec)
	}
	q.hangup("normal")
	q.expectState("ended", "answered")
	h.waitIdle()
}

// Nobody re-attaches: after the grace period the module is hung up and the
// result follows docs/api.md 3.8.
func TestGraceExpiry(t *testing.T) {
	const grace = 400 * time.Millisecond
	tests := []struct {
		name   string
		start  func(h *harness, dev string) (*phone, string)
		result string
	}{
		{"answered outgoing", startOutgoing, store.ResultAnswered},
		{"unanswered outgoing", func(h *harness, dev string) (*phone, string) {
			p := h.connect(dev)
			id := newCallID()
			p.dial(id, "13800000001")
			p.expectState("dialing", "")
			p.expectState("alerting", "")
			return p, id
		}, store.ResultCancelled},
		{"answered incoming", func(h *harness, dev string) (*phone, string) {
			id := h.ring(caller, time.Minute)
			p := h.connect(dev)
			p.attach(id)
			p.expectState("ringing", "")
			p.send(map[string]any{"t": "answer"})
			p.expectState("active", "")
			return p, id
		}, store.ResultAnswered},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			h := newHarness(t, hopts{calls: calls.Config{Grace: grace}})
			p, id := tt.start(h, h.pair("a"))
			dropped := time.Now()
			p.drop()
			rec := h.waitResult(id)
			if rec.Result != tt.result {
				t.Fatalf("record %+v, want %s", rec, tt.result)
			}
			if d := time.Since(dropped); d < grace-50*time.Millisecond {
				t.Fatalf("ended %v after the drop, before the grace period", d)
			}
			h.waitIdle()
		})
	}
}

// Losing a channel while an incoming call still rings changes nothing:
// the call keeps ringing and can be attached again.
func TestRingingSurvivesChannelLoss(t *testing.T) {
	h := newHarness(t, hopts{calls: calls.Config{Grace: 200 * time.Millisecond}})
	a := h.pair("a")
	id := h.ring(caller, time.Minute)
	p := h.connect(a)
	p.attach(id)
	p.expectState("ringing", "")
	p.drop()
	time.Sleep(400 * time.Millisecond)
	if !h.record(id).Live() {
		t.Fatal("a ringing call ended because a channel dropped")
	}
	q := h.connect(a)
	q.attach(id)
	q.expectState("ringing", "")
	q.hangup("decline")
	q.expectState("ended", "rejected")
}

// A channel that says nothing for the liveness interval is dead; one that
// pings stays up.
func TestLiveness(t *testing.T) {
	const live = 300 * time.Millisecond
	h := newHarness(t, hopts{calls: calls.Config{Liveness: live, Grace: 200 * time.Millisecond}})
	a := h.pair("a")
	p := h.connect(a)
	id := newCallID()
	p.dial(id, "13800000001") // rings for a long time
	p.expectState("dialing", "")

	// Pings keep it alive well past the interval.
	stop := time.Now().Add(3 * live)
	for n := 0; time.Now().Before(stop); n++ {
		p.send(map[string]any{"t": "ping", "n": n})
		time.Sleep(live / 3)
	}
	if p.isClosed() {
		t.Fatal("a pinging channel was closed")
	}
	for len(p.ctl) > 0 {
		if m := <-p.ctl; m.T != "pong" && m.State != "alerting" {
			t.Fatalf("got %+v while pinging", m)
		}
	}

	// Then silence: the gateway gives up on the channel, and after the
	// grace period on the call.
	select {
	case <-p.closed:
	case <-time.After(wait):
		t.Fatal("silent channel never closed")
	}
	if rec := h.waitResult(id); rec.Result != store.ResultCancelled {
		t.Fatalf("record %+v", rec)
	}
	h.waitIdle()
}

func TestPingPong(t *testing.T) {
	h := newHarness(t, hopts{})
	a := h.pair("a")
	id := h.ring(caller, time.Minute)
	p := h.connect(a)
	p.attach(id)
	p.expectState("ringing", "")
	for _, n := range []string{`17`, `"x"`, `{"k":[1,2]}`} {
		p.sendRaw(mustControl(t, `{"t":"ping","n":`+n+`}`))
		if m := p.next(); m.T != "pong" || string(m.N) != n {
			t.Fatalf("pong %+v for n=%s", m, n)
		}
	}
	// Unknown messages are ignored; the channel stays usable.
	p.send(map[string]any{"t": "future-thing", "x": 1})
	p.send(map[string]any{"t": "ping", "n": 1})
	if m := p.next(); m.T != "pong" {
		t.Fatalf("got %+v", m)
	}
}

func mustControl(t *testing.T, js string) []byte {
	t.Helper()
	b, err := seal.EncodeControl([]byte(js))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// The first message must be attach or dial (transport.md 6.2).
func TestFirstMessage(t *testing.T) {
	h := newHarness(t, hopts{})
	a := h.pair("a")

	for name, raw := range map[string][]byte{
		"ping":    mustControl(t, `{"t":"ping","n":1}`),
		"answer":  mustControl(t, `{"t":"answer"}`),
		"audio":   seal.EncodeAudio(0, make([]byte, 160)),
		"garbage": {0x07, 0x01},
		"no type": mustControl(t, `{"call_id":"x"}`),
	} {
		p := h.connect(a)
		p.sendRaw(raw)
		p.expectClosed(1002)
		if len(p.ctl) != 0 {
			t.Errorf("%s: gateway replied before closing", name)
		}
	}

	p := h.connect(a)
	p.attach(newCallID())
	p.expectError("not_found")

	p = h.connect(a)
	p.send(map[string]any{"t": "attach", "call_id": "not-a-uuid"})
	p.expectError("bad_request")

	p = h.connect(a)
	p.sendRaw(mustControl(t, `{"t":"attach","call_id":42}`))
	p.expectError("bad_request")

	// A finished call: attach reports how it ended.
	id := h.ring(caller, 2*time.Second) // 100 ms
	h.waitResult(id)
	p = h.connect(a)
	p.attach(strings.ToUpper(id))
	if m := p.expectState("ended", "missed"); m.CallID != id {
		t.Errorf("call id %q", m.CallID)
	}
	p.expectClosed(1000)
}

// Records an earlier run left in progress are closed when the manager
// starts, before any call is handled.
func TestLeftoversClosedAtStart(t *testing.T) {
	var ringing, answered, outgoing string
	h := newHarness(t, hopts{beforeRun: func(h *harness) {
		mk := func(dir string) string {
			c, err := h.svc.CreateCall(h.ctx, store.Call{Peer: caller, Direction: dir})
			if err != nil {
				t.Fatal(err)
			}
			return c.ID
		}
		ringing, answered, outgoing = mk(store.DirIn), mk(store.DirIn), mk(store.DirOut)
		if _, err := h.svc.MarkCallAnswered(h.ctx, answered, ""); err != nil {
			t.Fatal(err)
		}
	}})
	a := h.pair("a")
	// Once the manager serves channels it has settled the leftovers.
	p := h.connect(a)
	p.attach(ringing)
	p.expectState("ended", "missed")
	for id, want := range map[string]string{ringing: "missed", answered: "answered", outgoing: "failed"} {
		if rec := h.record(id); rec.Result != want {
			t.Errorf("leftover %s: %+v, want %s", id, rec, want)
		}
	}
	if live, _ := h.svc.LiveCalls(h.ctx); len(live) != 0 {
		t.Errorf("still live: %+v", live)
	}
}

// Plaintext mode end to end: GET /v1/call over a real WebSocket with a
// bearer token, the HTTP call endpoints alongside.
func TestPlaintextWebSocket(t *testing.T) {
	h := newHarness(t, hopts{})
	res := h.pairFull("phone")
	srv := httptest.NewServer(httpapi.New(h.svc, httpapi.Options{Calls: h.mgr}))
	t.Cleanup(func() {
		srv.CloseClientConnections()
		srv.Close()
	})
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	url := "ws" + strings.TrimPrefix(srv.URL, "http") + "/v1/call"
	if _, resp, err := websocket.Dial(ctx, url, nil); err == nil || resp == nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("no token: %v %v", resp, err)
	}
	ws, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": {"Bearer " + res.Token}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer ws.CloseNow()

	send := func(v any) {
		t.Helper()
		b, err := seal.MarshalControl(v)
		if err != nil {
			t.Fatal(err)
		}
		if err := ws.Write(ctx, websocket.MessageBinary, b); err != nil {
			t.Fatal(err)
		}
	}
	frames := 0
	nextState := func() ctl {
		t.Helper()
		for {
			typ, b, err := ws.Read(ctx)
			if err != nil {
				t.Fatalf("read: %v", err)
			}
			if typ != websocket.MessageBinary {
				t.Fatalf("message type %v", typ)
			}
			cm, err := seal.DecodeCallMessage(b)
			if err != nil {
				t.Fatal(err)
			}
			if cm.Type == seal.CallAudio {
				if int(cm.Seq) != frames || len(cm.Audio) != 160 {
					t.Fatalf("audio seq %d (%d bytes), want %d", cm.Seq, len(cm.Audio), frames)
				}
				frames++
				continue
			}
			var m ctl
			if err := json.Unmarshal(cm.Control, &m); err != nil {
				t.Fatal(err)
			}
			return m
		}
	}

	id := newCallID()
	send(map[string]any{"t": "dial", "call_id": id, "to": "10086", "codecs": []string{"pcmu"}})
	for _, want := range []string{"dialing", "alerting", "active"} {
		if m := nextState(); m.T != "state" || m.State != want || m.CallID != id {
			t.Fatalf("got %+v, want %s", m, want)
		}
	}
	// Uplink over the socket reaches the module without upsetting it.
	for i := range 5 {
		if err := ws.Write(ctx, websocket.MessageBinary, seal.EncodeAudio(uint32(i), make([]byte, 160))); err != nil {
			t.Fatal(err)
		}
	}

	req, _ := http.NewRequestWithContext(ctx, "POST", srv.URL+"/v1/calls/"+id+"/ready", nil)
	req.Header.Set("Authorization", "Bearer "+res.Token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.Contains(string(body), `"state":"active"`) {
		t.Fatalf("ready: %d %s", resp.StatusCode, body)
	}

	send(map[string]any{"t": "hangup", "reason": "normal"})
	if m := nextState(); m.State != "ended" || m.Result != "answered" {
		t.Fatalf("got %+v", m)
	}
	for {
		_, _, err := ws.Read(ctx)
		if err != nil {
			if websocket.CloseStatus(err) != websocket.StatusNormalClosure {
				t.Fatalf("want close 1000, got %v", err)
			}
			break
		}
	}
	if frames == 0 {
		t.Error("no downlink audio over the WebSocket")
	}
	if rec := h.waitResult(id); rec.Result != store.ResultAnswered {
		t.Fatalf("record %+v", rec)
	}
	h.waitIdle()
}

// The app closes a call WebSocket with 1001 (going away) before it
// reconnects (network change, better path, liveness timeout). A close
// without a preceding "hangup" is channel loss whatever its code: the call
// is held for the grace period and a new channel re-attaches to it
// (docs/transport.md 6.4). Only "hangup" ends a call from the app side.
func TestAppCloseWithoutHangupIsChannelLoss(t *testing.T) {
	for _, code := range []websocket.StatusCode{websocket.StatusGoingAway, websocket.StatusNormalClosure} {
		t.Run(code.String(), func(t *testing.T) {
			h := newHarness(t, hopts{calls: calls.Config{Grace: 2 * time.Second}})
			res := h.pairFull("phone")
			srv := httptest.NewServer(httpapi.New(h.svc, httpapi.Options{Calls: h.mgr}))
			t.Cleanup(func() {
				srv.CloseClientConnections()
				srv.Close()
			})
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			url := "ws" + strings.TrimPrefix(srv.URL, "http") + "/v1/call"
			open := func() *websocket.Conn {
				t.Helper()
				ws, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{
					HTTPHeader: http.Header{"Authorization": {"Bearer " + res.Token}},
				})
				if err != nil {
					t.Fatal(err)
				}
				return ws
			}
			send := func(ws *websocket.Conn, v any) {
				t.Helper()
				b, err := seal.MarshalControl(v)
				if err != nil {
					t.Fatal(err)
				}
				if err := ws.Write(ctx, websocket.MessageBinary, b); err != nil {
					t.Fatal(err)
				}
			}
			waitState := func(ws *websocket.Conn, want string) ctl {
				t.Helper()
				for {
					_, b, err := ws.Read(ctx)
					if err != nil {
						t.Fatalf("read while waiting for %s: %v", want, err)
					}
					cm, err := seal.DecodeCallMessage(b)
					if err != nil {
						t.Fatal(err)
					}
					if cm.Type != seal.CallControl {
						continue
					}
					var m ctl
					if err := json.Unmarshal(cm.Control, &m); err != nil {
						t.Fatal(err)
					}
					if m.T == "state" && m.State == want {
						return m
					}
				}
			}

			ws := open()
			id := newCallID()
			send(ws, map[string]any{"t": "dial", "call_id": id, "to": "10086", "codecs": []string{"pcmu"}})
			waitState(ws, "active")
			if err := ws.Close(code, ""); err != nil {
				t.Fatalf("close %v: %v", code, err)
			}
			time.Sleep(500 * time.Millisecond)
			if rec := h.record(id); !rec.Live() {
				t.Fatalf("close %v without hangup ended the call: %+v", code, rec)
			}
			if !h.sim.Status().InCall {
				t.Fatalf("close %v without hangup hung up the module", code)
			}

			again := open()
			defer again.CloseNow()
			send(again, map[string]any{"t": "attach", "call_id": id, "codecs": []string{"pcmu"}})
			waitState(again, "active")
			send(again, map[string]any{"t": "hangup", "reason": "normal"})
			if m := waitState(again, "ended"); m.Result != "answered" {
				t.Fatalf("ended with %+v", m)
			}
			if rec := h.waitResult(id); rec.Result != store.ResultAnswered {
				t.Fatalf("record %+v", rec)
			}
			h.waitIdle()
		})
	}
}

// countingModem counts uplink frames handed to the module.
type countingModem struct {
	*sim.Sim
	up atomic.Int64
}

func (c *countingModem) WriteAudio(f modem.Frame) {
	c.up.Add(1)
	c.Sim.WriteAudio(f)
}

// Uplink audio reaches the module only from the channel that owns the
// call, and only once it does; malformed frames are dropped.
func TestUplinkOnlyFromOwner(t *testing.T) {
	var cm *countingModem
	h := newHarness(t, hopts{wrap: func(s *sim.Sim) modem.Modem {
		cm = &countingModem{Sim: s}
		return cm
	}})
	a, b := h.pair("a"), h.pair("b")
	id := h.ring(caller, time.Minute)
	pa, pb := h.connect(a), h.connect(b)
	pa.attach(id)
	pa.expectState("ringing", "")
	pb.attach(id)
	pb.expectState("ringing", "")
	silence := make([]byte, 160)
	for i := range 5 {
		pa.sendAudio(uint32(i), silence)
		pb.sendAudio(uint32(i), silence)
	}
	pa.send(map[string]any{"t": "ping", "n": 1}) // a round trip orders the checks
	pa.next()
	if n := cm.up.Load(); n != 0 {
		t.Fatalf("%d uplink frames written before anyone answered", n)
	}
	pa.send(map[string]any{"t": "answer"})
	pb.expectState("ended", "answered_elsewhere")
	pa.expectState("active", "")
	for i := range 5 {
		pa.sendAudio(uint32(i), silence)
	}
	pa.sendAudio(5, silence[:100]) // wrong size: dropped
	eventually(t, "uplink frames", func() bool { return cm.up.Load() == 5 })
	pa.send(map[string]any{"t": "ping", "n": 2})
	pa.next()
	if n := cm.up.Load(); n != 5 {
		t.Fatalf("%d uplink frames, want 5", n)
	}
}

// Unpairing the device that holds the call closes its channel; the call
// then ends after the grace period.
func TestDropDevice(t *testing.T) {
	h := newHarness(t, hopts{calls: calls.Config{Grace: 200 * time.Millisecond}})
	a := h.pair("a")
	p, id := startOutgoing(h, a)
	if err := h.svc.Unpair(h.ctx, a); err != nil {
		t.Fatal(err)
	}
	h.mgr.DropDevice(a)
	p.expectClosed(1008)
	if rec := h.waitResult(id); rec.Result != store.ResultAnswered {
		t.Fatalf("record %+v", rec)
	}
	h.waitIdle()
}
