package calls_test

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/modem/sim"
	"simlink/gateway/internal/store"
)

const caller = "13800138000" // normalised: +8613800138000

func TestIncomingAnsweredByOneOfTwoDevices(t *testing.T) {
	h := newHarness(t, hopts{})
	a, b := h.pair("a"), h.pair("b")

	id := h.ring(caller, time.Minute)
	rec := h.record(id)
	if rec.Direction != store.DirIn || rec.Peer != "+8613800138000" || !rec.Live() || rec.Seen {
		t.Fatalf("new record %+v", rec)
	}
	if !h.svc.Status().Modem.InCall {
		t.Error("in_call must be true while ringing")
	}

	pa, pb := h.connect(a), h.connect(b)
	pa.attach(id)
	pa.expectState("ringing", "")
	pb.attach(id)
	pb.expectState("ringing", "")

	pa.send(map[string]any{"t": "answer"})
	pb.expectState("ended", "answered_elsewhere")
	pb.expectClosed(1000)
	pa.expectState("active", "")
	rec = h.record(id)
	if rec.AnswerTS == 0 || rec.Owner != a || !rec.Live() {
		t.Fatalf("after answer: %+v", rec)
	}
	// Downlink flows from the answer on.
	for range 5 {
		pa.nextFrame()
	}
	// A second answer from the loser is not possible any more (closed);
	// another channel of b attaching now is told it went elsewhere.
	pb2 := h.connect(b)
	pb2.attach(id)
	pb2.expectState("ended", "answered_elsewhere")
	pb2.expectClosed(1000)

	if err := h.sim.RemoteHangup(); err != nil {
		t.Fatal(err)
	}
	pa.expectState("ended", "answered")
	pa.expectClosed(1000)
	rec = h.waitResult(id)
	if rec.Result != store.ResultAnswered || rec.EndTS == 0 || !rec.Seen {
		t.Fatalf("final record %+v", rec)
	}
	h.waitIdle()
	h.noNotif("missed", 100*time.Millisecond)
}

func TestIncomingDeclined(t *testing.T) {
	for _, reason := range []string{"decline", "busy"} {
		t.Run(reason, func(t *testing.T) {
			h := newHarness(t, hopts{})
			a, b := h.pair("a"), h.pair("b")
			id := h.ring(caller, time.Minute)
			pa, pb := h.connect(a), h.connect(b)
			pa.attach(id)
			pa.expectState("ringing", "")
			pb.attach(id)
			pb.expectState("ringing", "")

			pb.hangup(reason)
			for _, p := range []*phone{pa, pb} {
				p.expectState("ended", "rejected")
				p.expectClosed(1000)
			}
			if rec := h.waitResult(id); rec.Result != store.ResultRejected || rec.AnswerTS != 0 {
				t.Fatalf("record %+v", rec)
			}
			h.waitIdle() // the module hung up: the caller hears the call refused
			h.noNotif("missed", 100*time.Millisecond)

			// A device that attaches late learns the outcome.
			late := h.connect(a)
			late.attach(id)
			late.expectState("ended", "rejected")
			late.expectClosed(1000)
		})
	}
}

// The caller gives up while devices are attached: everyone hears missed,
// the record is missed and the missed-call push goes out through core.
func TestIncomingRemoteGivesUp(t *testing.T) {
	h := newHarness(t, hopts{})
	a := h.pair("a")
	id := h.ring(caller, 20*time.Second) // 1 s at timeScale
	pa := h.connect(a)
	pa.attach(id)
	pa.expectState("ringing", "")
	pa.expectState("ended", "missed")
	pa.expectClosed(1000)
	rec := h.waitResult(id)
	if rec.Result != store.ResultMissed || rec.Seen {
		t.Fatalf("record %+v", rec)
	}
	n := h.waitNotif("missed")
	if n.Call.ID != id || len(n.Targets) != 1 || n.Targets[0].DeviceID != a {
		t.Fatalf("missed notification %+v", n)
	}
	h.waitIdle()
}

// Nobody attaches: the gateway never answers on its own; the call rings
// out and is missed.
func TestIncomingNobodyAttaches(t *testing.T) {
	h := newHarness(t, hopts{})
	h.pair("a")
	id := h.ring("", 10*time.Second) // withheld number, 0.5 s
	if rec := h.record(id); rec.Peer != "" {
		t.Fatalf("withheld number recorded as %q", rec.Peer)
	}
	rec := h.waitResult(id)
	if rec.Result != store.ResultMissed || rec.AnswerTS != 0 {
		t.Fatalf("record %+v", rec)
	}
	if n := h.waitNotif("missed"); n.Call.ID != id {
		t.Fatalf("missed notification for %s", n.Call.ID)
	}
	h.waitIdle()
}

// answer and the caller hanging up race; whatever wins, the channel and
// the record agree, and the next call works.
func TestAnswerRacesRemoteHangup(t *testing.T) {
	h := newHarness(t, hopts{})
	a := h.pair("a")
	outcomes := map[string]int{}
	for i := range 12 {
		id := h.ring(caller, time.Minute)
		p := h.connect(a)
		p.attach(id)
		p.expectState("ringing", "")
		var wg sync.WaitGroup
		wg.Add(2)
		// Stagger the two sides differently each round so that both
		// orders (and near-ties) occur.
		go func() {
			defer wg.Done()
			p.send(map[string]any{"t": "answer"})
		}()
		go func() {
			defer wg.Done()
			time.Sleep(time.Duration(i%4) * time.Millisecond)
			_ = h.sim.RemoteHangup()
		}()
		wg.Wait()
		m := p.next()
		sawActive := m.State == "active"
		if sawActive {
			m = p.next()
		}
		if m.State != "ended" {
			t.Fatalf("round %d: got %+v", i, m)
		}
		p.expectClosed(1000)
		rec := h.waitResult(id)
		want := store.ResultMissed
		if sawActive {
			want = store.ResultAnswered
		}
		if rec.Result != want || m.Result != want {
			t.Fatalf("round %d: channel saw active=%v ended %q, record %+v", i, sawActive, m.Result, rec)
		}
		if want == store.ResultMissed {
			h.waitNotif("missed")
		}
		outcomes[want]++
		h.waitIdle()
	}
	t.Logf("outcomes: %v", outcomes)
}

// Ready / reject / hangup over the API (docs/api.md 3.8), with two devices.
func TestHTTPCallControlTwoDevices(t *testing.T) {
	h := newHarness(t, hopts{})
	a, b := h.pair("a"), h.pair("b")
	ctx := h.ctx

	ready := func(dev, id string) core.ReadyResponse {
		t.Helper()
		r, err := h.svc.CallReady(ctx, dev, id)
		if err != nil {
			t.Fatalf("ready: %v", err)
		}
		return r
	}

	id := h.ring(caller, time.Minute)
	for _, dev := range []string{a, b, a} { // repeated ready is only a query
		if r := ready(dev, id); r.State != "ringing" || r.Result != "" {
			t.Fatalf("ready while ringing: %+v", r)
		}
	}
	pa := h.connect(a)
	pa.attach(id)
	pa.expectState("ringing", "")
	pa.send(map[string]any{"t": "answer"})
	pa.expectState("active", "")

	if r := ready(b, id); r.State != "ended" || r.Result != "answered_elsewhere" {
		t.Errorf("ready from the other device: %+v", r)
	}
	if r := ready(a, id); r.State != "active" {
		t.Errorf("ready from the owner: %+v", r)
	}
	if err := h.svc.CallReject(ctx, b, id); !errors.Is(err, core.ErrConflict) {
		t.Errorf("reject of an answered call: %v", err)
	}
	if err := h.svc.CallHangup(ctx, b, id); !errors.Is(err, core.ErrNotOwner) {
		t.Errorf("hangup by another paired device: %v, want not_owner", err)
	}
	if h.record(id).Result != "" {
		t.Fatal("not_owner must leave the call alone")
	}
	if err := h.svc.CallHangup(ctx, a, id); err != nil {
		t.Fatal(err)
	}
	pa.expectState("ended", "answered")
	pa.expectClosed(1000)
	if rec := h.record(id); rec.Result != store.ResultAnswered {
		t.Fatalf("record %+v", rec)
	}
	// Idempotent once ended.
	if err := h.svc.CallHangup(ctx, b, id); err != nil {
		t.Errorf("hangup of a finished call: %v", err)
	}
	if err := h.svc.CallReject(ctx, b, id); err != nil {
		t.Errorf("reject of a finished call: %v", err)
	}
	if r := ready(b, id); r.State != "ended" || r.Result != "answered" {
		t.Errorf("ready after the end: %+v", r)
	}
	h.waitIdle()

	// Unknown calls.
	unknown := newCallID()
	if err := h.svc.CallHangup(ctx, a, unknown); err != nil {
		t.Errorf("hangup of an unknown call: %v", err)
	}
	if err := h.svc.CallReject(ctx, a, unknown); !errors.Is(err, core.ErrNotFound) {
		t.Errorf("reject of an unknown call: %v", err)
	}
	if _, err := h.svc.CallReady(ctx, a, unknown); !errors.Is(err, core.ErrNotFound) {
		t.Errorf("ready of an unknown call: %v", err)
	}

	// Reject before any channel: the module hangs up, the record is
	// rejected, a later attach hears ended.
	id2 := h.ring(caller, time.Minute)
	if err := h.svc.CallReject(ctx, b, id2); err != nil {
		t.Fatal(err)
	}
	if rec := h.record(id2); rec.Result != store.ResultRejected {
		t.Fatalf("record %+v", rec)
	}
	if r := ready(a, id2); r.State != "ended" || r.Result != "rejected" {
		t.Errorf("ready after reject: %+v", r)
	}
	pl := h.connect(a)
	pl.attach(id2)
	pl.expectState("ended", "rejected")
	pl.expectClosed(1000)
	h.waitIdle()

	// Hangup of a call nobody answered (a phone that filtered it out):
	// anyone may, and it is missed with the missed-call push.
	id3 := h.ring(caller, time.Minute)
	pa3 := h.connect(a)
	pa3.attach(id3)
	pa3.expectState("ringing", "")
	if err := h.svc.CallHangup(ctx, b, id3); err != nil {
		t.Fatal(err)
	}
	pa3.expectState("ended", "missed")
	pa3.expectClosed(1000)
	if n := h.waitNotif("missed"); n.Call.ID != id3 {
		t.Fatalf("missed notification for %s", n.Call.ID)
	}
	h.waitIdle()

	// Outgoing: only the dialler may hang up while the other is paired;
	// unpairing the dialler lifts that.
	po := h.connect(a)
	id4 := newCallID()
	po.dial(id4, "10086")
	po.expectState("dialing", "")
	if err := h.svc.CallHangup(ctx, b, id4); !errors.Is(err, core.ErrNotOwner) {
		t.Errorf("hangup of another device's outgoing call: %v", err)
	}
	if err := h.svc.CallReject(ctx, a, id4); !errors.Is(err, core.ErrConflict) {
		t.Errorf("reject of an outgoing call: %v", err)
	}
	if r := ready(b, id4); r.State == "ended" {
		t.Errorf("ready on a live outgoing call: %+v", r)
	}
	if err := h.svc.Unpair(ctx, a); err != nil {
		t.Fatal(err)
	}
	if err := h.svc.CallHangup(ctx, b, id4); err != nil {
		t.Fatalf("hangup after the owner was unpaired: %v", err)
	}
	m := po.next()
	for m.State == "alerting" || m.State == "active" {
		m = po.next()
	}
	if m.State != "ended" || (m.Result != "cancelled" && m.Result != "answered") {
		t.Fatalf("outgoing end: %+v", m)
	}
	h.waitIdle()
}

// slowAnswer holds Answer back regardless of cancellation, like the real
// driver waiting out its pause after the previous call. Like the real
// driver, an Answer belongs to the call that was ringing when it started:
// if that call is gone by the time the hold is over, it fails with
// ErrNoCall instead of picking up whatever rings next.
type slowAnswer struct {
	*sim.Sim
	delay time.Duration
	gen   atomic.Int64 // bumped whenever the module's call ends
}

func (s *slowAnswer) Answer(ctx context.Context) error {
	g := s.gen.Load()
	time.Sleep(s.delay)
	if s.gen.Load() != g {
		return modem.ErrNoCall
	}
	return s.Sim.Answer(ctx)
}

func (s *slowAnswer) RemoteHangup() error {
	s.gen.Add(1)
	return s.Sim.RemoteHangup()
}

// The caller hangs up while the module is still picking up, and rings
// again at once: the new call must not be lost while the old one waits
// for its Answer to return.
func TestRingWhileAnswerInFlight(t *testing.T) {
	const hold = 400 * time.Millisecond
	var slow *slowAnswer
	h := newHarness(t, hopts{wrap: func(s *sim.Sim) modem.Modem {
		slow = &slowAnswer{Sim: s, delay: hold}
		return slow
	}})
	a := h.pair("a")
	first := h.ring(caller, time.Minute)
	p := h.connect(a)
	p.attach(first)
	p.expectState("ringing", "")
	p.send(map[string]any{"t": "answer"})
	time.Sleep(50 * time.Millisecond)
	if err := slow.RemoteHangup(); err != nil {
		t.Fatal(err)
	}
	p.expectState("ended", "missed")
	if err := h.sim.IncomingCall("13912345678", time.Minute); err != nil {
		t.Fatal(err)
	}
	if cur := h.mgr.CurrentCall(); cur != first {
		t.Logf("the first call was released before the second rang (%q); window not exercised", cur)
	}
	h.waitNotif("missed")
	n := h.waitNotif("call")
	if n.Call.ID == first || n.Call.Peer != "+8613912345678" {
		t.Fatalf("second call %+v", n.Call)
	}
	q := h.connect(a)
	q.attach(n.Call.ID)
	q.expectState("ringing", "")
	q.hangup("decline")
	q.expectState("ended", "rejected")
	h.waitIdle()
}
