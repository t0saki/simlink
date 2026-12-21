package calls_test

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/modem/sim"
	"simlink/gateway/internal/store"
)

func TestOutgoingAnswered(t *testing.T) {
	h := newHarness(t, hopts{})
	a := h.pair("a")
	p := h.connect(a)
	id := newCallID()
	p.dial(strings.ToUpper(id), "138 0013 8000")
	if m := p.expectState("dialing", ""); m.CallID != id {
		t.Fatalf("state for %q, want the lowercase id %q", m.CallID, id)
	}
	rec := h.record(id)
	if rec.Direction != store.DirOut || rec.Peer != "+8613800138000" || rec.Owner != a || !rec.Live() || !rec.Seen {
		t.Fatalf("new record %+v", rec)
	}
	p.expectState("alerting", "")
	act := p.expectState("active", "")
	if act.audioBefore == 0 {
		t.Error("no downlink audio before active: early media must be forwarded from dialing on")
	}
	if rec = h.record(id); rec.AnswerTS == 0 || !rec.Live() {
		t.Fatalf("after answer: %+v", rec)
	}
	// Per-channel seq starts at 0 and has no gaps when nothing is dropped.
	for want := uint32(0); want < 20; want++ {
		if f := p.nextFrame(); f.seq != want || len(f.payload) != 160 {
			t.Fatalf("frame seq %d (%d bytes), want %d", f.seq, len(f.payload), want)
		}
	}
	if !h.svc.Status().Modem.InCall {
		t.Error("in_call must be true during the call")
	}

	p.send(map[string]any{"t": "dtmf", "digits": "12#"})
	p.send(map[string]any{"t": "dtmf", "digits": "9x"}) // invalid: ignored
	p.send(map[string]any{"t": "dtmf", "digits": "*0"})
	eventually(t, "DTMF to reach the module", func() bool { return h.sim.DTMF() == "12#*0" })

	p.hangup("normal")
	p.expectState("ended", "answered")
	p.expectClosed(1000)
	if rec = h.waitResult(id); rec.Result != store.ResultAnswered || rec.EndTS == 0 {
		t.Fatalf("final record %+v", rec)
	}
	h.waitIdle()
}

func TestOutgoingFarEndOutcomes(t *testing.T) {
	tests := []struct {
		name, to, result string
	}{
		{"busy", "13800000000", store.ResultBusy},
		{"no answer", "13800000001", store.ResultFailed},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			h := newHarness(t, hopts{sim: sim.Options{NoAnswerAfter: 6 * time.Second}}) // 300 ms
			a := h.pair("a")
			p := h.connect(a)
			id := newCallID()
			p.dial(id, tt.to)
			p.expectState("dialing", "")
			m := p.next()
			if m.State == "alerting" {
				m = p.next()
			}
			if m.State != "ended" || m.Result != tt.result {
				t.Fatalf("got %+v, want ended %s", m, tt.result)
			}
			p.expectClosed(1000)
			if rec := h.waitResult(id); rec.Result != tt.result || rec.AnswerTS != 0 {
				t.Fatalf("record %+v", rec)
			}
			h.waitIdle()
		})
	}
}

func TestOutgoingCancelledBeforeAnswer(t *testing.T) {
	h := newHarness(t, hopts{})
	a := h.pair("a")
	p := h.connect(a)
	id := newCallID()
	p.dial(id, "13800000001") // never answers
	p.expectState("dialing", "")
	p.expectState("alerting", "")
	p.hangup("normal")
	p.expectState("ended", "cancelled")
	p.expectClosed(1000)
	if rec := h.waitResult(id); rec.Result != store.ResultCancelled {
		t.Fatalf("record %+v", rec)
	}
	h.waitIdle()
	h.noNotif("missed", 50*time.Millisecond)
}

// Refused dials: an "error" message, the channel closes, and no call record
// is made (docs/api.md 6.3 point 3).
func TestDialRefused(t *testing.T) {
	tests := []struct {
		name string
		o    hopts
		msg  map[string]any
		code string
	}{
		{"emergency blocked", hopts{core: core.Config{BlockEmergency: true}},
			map[string]any{"t": "dial", "to": "+86 21 119"}, "emergency_blocked"},
		{"module offline", hopts{sim: sim.Options{Offline: true}},
			map[string]any{"t": "dial", "to": "13800138000"}, "modem_offline"},
		{"missing to", hopts{}, map[string]any{"t": "dial"}, "bad_request"},
		{"empty to", hopts{}, map[string]any{"t": "dial", "to": " "}, "bad_request"},
		{"to of wrong type", hopts{}, map[string]any{"t": "dial", "to": 13800138000}, "bad_request"},
		{"not a number", hopts{}, map[string]any{"t": "dial", "to": "Apple"}, "bad_request"},
		{"no common codec", hopts{}, map[string]any{"t": "dial", "to": "10086", "codecs": []string{"opus"}}, "bad_request"},
		{"bad call id", hopts{}, map[string]any{"t": "dial", "to": "10086", "call_id": "call-1"}, "bad_request"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			h := newHarness(t, tt.o)
			p := h.connect(h.pair("a"))
			id := newCallID()
			if _, ok := tt.msg["call_id"]; !ok {
				tt.msg["call_id"] = id
			}
			p.send(tt.msg)
			p.expectError(tt.code)
			if _, err := h.svc.GetCall(h.ctx, id); !errors.Is(err, core.ErrNotFound) {
				t.Errorf("a refused dial left a record: %v", err)
			}
			if live, _ := h.svc.LiveCalls(h.ctx); len(live) != 0 {
				t.Errorf("live calls after a refused dial: %+v", live)
			}
			if h.sim.Status().InCall {
				t.Error("module is in a call")
			}
		})
	}

	t.Run("emergency allowed by default", func(t *testing.T) {
		h := newHarness(t, hopts{})
		p := h.connect(h.pair("a"))
		p.dial(newCallID(), "110")
		p.expectState("dialing", "")
		p.hangup("normal")
		m := p.next()
		for m.State != "ended" {
			m = p.next()
		}
	})
}

// One call at a time: a dial during another call is refused with busy; a
// repeated dial of the same call id attaches to it.
func TestDialBusyAndRepeated(t *testing.T) {
	h := newHarness(t, hopts{})
	a, b := h.pair("a"), h.pair("b")

	id := h.ring(caller, time.Minute)
	pb := h.connect(b)
	pb.dial(newCallID(), "10086")
	pb.expectError("busy")
	if err := h.svc.CallHangup(h.ctx, a, id); err != nil {
		t.Fatal(err)
	}
	h.waitResult(id)
	h.waitIdle()

	p1 := h.connect(a)
	out := newCallID()
	p1.dial(out, "13800000001")
	p1.expectState("dialing", "")
	p1.expectState("alerting", "")

	other := h.connect(b)
	other.dial(newCallID(), "10086")
	other.expectError("busy")

	// The app timed out and dials the same call again on a new channel:
	// that is an attach; the stale channel is closed.
	p2 := h.connect(a)
	p2.dial(out, "13800000001")
	p2.expectState("alerting", "")
	p1.expectClosed(1000)

	// Another device dialling the same id does not get the call.
	pb2 := h.connect(b)
	pb2.dial(out, "13800000001")
	pb2.expectState("ended", "answered_elsewhere")

	p2.hangup("normal")
	p2.expectState("ended", "cancelled")
	p2.expectClosed(1000)
	h.waitIdle()

	// After the end, repeating the dial reports how it ended and dials
	// nothing.
	p3 := h.connect(a)
	p3.dial(out, "13800000001")
	p3.expectState("ended", "cancelled")
	p3.expectClosed(1000)
	if h.sim.Status().InCall {
		t.Error("a repeated dial of a finished call dialled again")
	}
}

// Echo mode: what the phone sends comes back on the downlink about
// EchoDelay later, through μ-law decode, the module, and μ-law encode.
func TestAudioRoundTripEcho(t *testing.T) {
	const echoDelay = 300 * time.Millisecond
	h := newHarness(t, hopts{sim: sim.Options{Echo: true, EchoDelay: echoDelay}})
	p := h.connect(h.pair("a"))
	p.dial(newCallID(), "10086")
	p.expectState("dialing", "")
	p.expectState("alerting", "")
	p.expectState("active", "")

	marker := make([]byte, 160)
	for i := range marker {
		marker[i] = 0x95
	}
	start := time.Now()
	stop := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		tick := time.NewTicker(20 * time.Millisecond)
		defer tick.Stop()
		for seq := uint32(0); ; seq++ {
			select {
			case <-stop:
				return
			case <-tick.C:
				p.sendAudio(seq, marker)
			}
		}
	}()
	defer func() { close(stop); wg.Wait() }()

	deadline := time.After(wait)
	for {
		select {
		case f := <-p.audio:
			if string(f.payload) == string(marker) {
				if d := time.Since(start); d < echoDelay-50*time.Millisecond {
					t.Fatalf("echo after %v, sooner than the module's delay", d)
				}
				t.Logf("uplink came back after %v", time.Since(start))
				return
			}
		case <-deadline:
			t.Fatal("uplink audio never came back on the downlink")
		}
	}
}

// slowModem holds Dial back like the real driver does right after a call
// (Config.CallGap in package ec20). stubborn ignores cancellation.
type slowModem struct {
	*sim.Sim
	delay    time.Duration
	stubborn bool

	mu        sync.Mutex
	started   int
	cancelled int
	placed    int
}

func (s *slowModem) Dial(ctx context.Context, number string) error {
	s.mu.Lock()
	s.started++
	s.mu.Unlock()
	t := time.NewTimer(s.delay)
	defer t.Stop()
	done := ctx.Done()
	if s.stubborn {
		done = nil
	}
	select {
	case <-t.C:
	case <-done:
		s.mu.Lock()
		s.cancelled++
		s.mu.Unlock()
		return ctx.Err()
	}
	err := s.Sim.Dial(ctx, number)
	if err == nil {
		s.mu.Lock()
		s.placed++
		s.mu.Unlock()
	}
	return err
}

func (s *slowModem) counts() (started, cancelled, placed int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.started, s.cancelled, s.placed
}

func TestSlowDialDoesNotBlock(t *testing.T) {
	const hold = 400 * time.Millisecond
	const quick = 150 * time.Millisecond
	for _, stubborn := range []bool{false, true} {
		name := "cancellable"
		if stubborn {
			name = "stubborn"
		}
		t.Run(name, func(t *testing.T) {
			var slow *slowModem
			h := newHarness(t, hopts{wrap: func(s *sim.Sim) modem.Modem {
				slow = &slowModem{Sim: s, delay: hold, stubborn: stubborn}
				return slow
			}})
			a := h.pair("a")
			p := h.connect(a)
			id := newCallID()
			sent := time.Now()
			p.dial(id, "10086")
			if m := p.expectState("dialing", ""); m.at.Sub(sent) > quick {
				t.Fatalf("dialing took %v: it must not wait for the module", m.at.Sub(sent))
			}
			// Everything else keeps working while the module holds the call.
			sent = time.Now()
			p.send(map[string]any{"t": "ping", "n": 17})
			if m := p.next(); m.T != "pong" || string(m.N) != "17" || m.at.Sub(sent) > quick {
				t.Fatalf("pong %+v after %v", m, m.at.Sub(sent))
			}
			readyStart := time.Now()
			r, err := h.svc.CallReady(h.ctx, a, id)
			if err != nil || r.State != "dialing" || time.Since(readyStart) > quick {
				t.Fatalf("ready during the hold: %+v %v after %v", r, err, time.Since(readyStart))
			}
			// Hang up during the hold, not before the dial reached the module.
			eventually(t, "the dial to reach the module", func() bool {
				started, _, _ := slow.counts()
				return started == 1
			})
			sent = time.Now()
			p.hangup("normal")
			if m := p.expectState("ended", "cancelled"); m.at.Sub(sent) > quick {
				t.Fatalf("hangup took %v during the hold", m.at.Sub(sent))
			}
			p.expectClosed(1000)
			if rec := h.record(id); rec.Result != store.ResultCancelled {
				t.Fatalf("record %+v", rec)
			}

			// The held dial never leaves a call behind on the module.
			time.Sleep(hold + 100*time.Millisecond)
			h.waitIdle()
			started, cancelled, placed := slow.counts()
			if started != 1 {
				t.Fatalf("Dial started %d times", started)
			}
			if !stubborn && (cancelled != 1 || placed != 0) {
				t.Fatalf("hangup must cancel the held dial: cancelled %d placed %d", cancelled, placed)
			}

			// The slot is free again: a new call goes through the hold.
			eventually(t, "the next dial to be accepted", func() bool {
				q := h.connect(a)
				q.dial(newCallID(), "10086")
				m := q.next()
				if m.T == "error" {
					q.expectClosed(1000)
					return false
				}
				if m.State != "dialing" {
					t.Fatalf("got %+v", m)
				}
				q.expectState("alerting", "")
				q.expectState("active", "")
				q.hangup("normal")
				q.expectState("ended", "answered")
				return true
			})
			h.waitIdle()
		})
	}
}

// The module accepted an incoming call just before our dial reached it:
// the dial fails, and the incoming call is taken up afterwards.
type ringOnDial struct {
	*sim.Sim
	once sync.Once
}

func (r *ringOnDial) Dial(ctx context.Context, number string) error {
	r.once.Do(func() { _ = r.Sim.IncomingCall("13912345678", time.Minute) })
	return r.Sim.Dial(ctx, number)
}

func TestIncomingDuringDialSetup(t *testing.T) {
	h := newHarness(t, hopts{wrap: func(s *sim.Sim) modem.Modem { return &ringOnDial{Sim: s} }})
	a := h.pair("a")
	p := h.connect(a)
	out := newCallID()
	p.dial(out, "10086")
	p.expectState("dialing", "")
	p.expectState("ended", "failed")
	if rec := h.waitResult(out); rec.Result != store.ResultFailed {
		t.Fatalf("outgoing record %+v", rec)
	}
	n := h.waitNotif("call")
	if n.Call.Peer != "+8613912345678" || n.Call.Direction != store.DirIn {
		t.Fatalf("incoming record %+v", n.Call)
	}
	q := h.connect(a)
	q.attach(n.Call.ID)
	q.expectState("ringing", "")
	q.send(map[string]any{"t": "answer"})
	q.expectState("active", "")
	q.hangup("normal")
	q.expectState("ended", "answered")
	h.waitIdle()
}

// Losing the module mid-call ends the call with a sensible result.
func TestModemLostMidCall(t *testing.T) {
	t.Run("active", func(t *testing.T) {
		h := newHarness(t, hopts{})
		p := h.connect(h.pair("a"))
		id := newCallID()
		p.dial(id, "10086")
		p.expectState("dialing", "")
		p.expectState("alerting", "")
		p.expectState("active", "")
		h.sim.SetOnline(false)
		p.expectState("ended", "answered")
		p.expectClosed(1000)
		if rec := h.waitResult(id); rec.Result != store.ResultAnswered {
			t.Fatalf("record %+v", rec)
		}
		eventually(t, "status offline", func() bool { return !h.svc.Status().Modem.Online && !h.svc.Status().Modem.InCall })
	})
	t.Run("dialing", func(t *testing.T) {
		h := newHarness(t, hopts{})
		p := h.connect(h.pair("a"))
		id := newCallID()
		p.dial(id, "13800000001")
		p.expectState("dialing", "")
		h.sim.SetOnline(false)
		m := p.next()
		if m.State == "alerting" {
			m = p.next()
		}
		if m.State != "ended" || m.Result != "failed" {
			t.Fatalf("got %+v", m)
		}
		if rec := h.waitResult(id); rec.Result != store.ResultFailed {
			t.Fatalf("record %+v", rec)
		}
	})
	t.Run("ringing", func(t *testing.T) {
		h := newHarness(t, hopts{})
		a := h.pair("a")
		id := h.ring(caller, time.Minute)
		p := h.connect(a)
		p.attach(id)
		p.expectState("ringing", "")
		h.sim.SetOnline(false)
		p.expectState("ended", "missed")
		h.waitNotif("missed")
	})
}
