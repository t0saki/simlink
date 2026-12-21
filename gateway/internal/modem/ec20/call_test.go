package ec20

import (
	"context"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"simlink/gateway/internal/modem"
)

// callEvents returns every call event seen so far.
func (w *eventWatcher) callEvents() []modem.Call {
	w.mu.Lock()
	defer w.mu.Unlock()
	var out []modem.Call
	for _, ev := range w.evs {
		if ce, ok := ev.(modem.CallEvent); ok {
			out = append(out, ce.Call)
		}
	}
	return out
}

func ringings(calls []modem.Call) []modem.Call {
	var out []modem.Call
	for _, c := range calls {
		if c.State == modem.CallRinging {
			out = append(out, c)
		}
	}
	return out
}

// RING and +CLIP in one burst, with an AT+CLCC that lists the call before
// it has a number: one ringing event, with the number, without waiting.
func TestIncomingRingAndClipSameBurst(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: ""})
	t0 := time.Now()
	fake.urc("RING", `+CLIP: "+8613800138000",145,,,,0`)
	ring, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)
	if took := time.Since(t0); took >= ringNumberWait {
		t.Errorf("a call with a known number was announced after %v", took)
	}
	if ring.Number != "+8613800138000" {
		t.Errorf("ringing = %+v", ring)
	}
	time.Sleep(ringNumberWait + 150*time.Millisecond)
	if got := ringings(w.callEvents()); len(got) != 1 {
		t.Errorf("ringing events = %+v, want one", got)
	}
}

// +CLIP 100 ms after RING, when the AT+CLCC that RING triggers already
// listed the call without a number: the announcement waits for the number,
// so the one ringing event (the VoIP push) carries it.
func TestIncomingClipLateAfterRing(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: ""})
	start := len(fake.commands())
	fake.urc("RING")
	fake.waitCmd(t, start, "AT+CLCC", time.Second)
	time.Sleep(100 * time.Millisecond)
	fake.urc(`+CLIP: "+8613800138000",145,,,,0`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)
	time.Sleep(ringNumberWait + 150*time.Millisecond)
	got := ringings(w.callEvents())
	if len(got) != 1 || got[0].Number != "+8613800138000" {
		t.Errorf("ringing events = %+v, want one with the number", got)
	}
}

// A call that really has no caller id is announced once the wait is over,
// not later and not never.
func TestIncomingNoNumberAnnouncedAfterWait(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: ""})
	t0 := time.Now()
	fake.urc("RING")
	ring, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, 2*time.Second)
	if took := time.Since(t0); took > ringNumberWait+300*time.Millisecond {
		t.Errorf("number-less call announced after %v, want about %v", took, ringNumberWait)
	}
	if ring.Number != "" || !ring.Incoming {
		t.Errorf("ringing = %+v", ring)
	}
	time.Sleep(150 * time.Millisecond)
	if got := ringings(w.callEvents()); len(got) != 1 {
		t.Errorf("ringing events = %+v, want one", got)
	}
}

// A +CLIP that says "withheld" after the number is known must not report
// the call again without its number.
func TestClipWithoutNumberKeepsKnownNumber(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: "+8613800138000"})
	fake.urc("RING", `+CLIP: "+8613800138000",145,,,,0`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)
	fake.urc(`+CLIP: "",128,,,,1`)
	time.Sleep(150 * time.Millisecond)
	for _, c := range ringings(w.callEvents()) {
		if c.Number != "+8613800138000" {
			t.Errorf("ringing events = %+v: number erased", ringings(w.callEvents()))
			break
		}
	}
}

// activeOutgoing dials and waits until the call is active.
func activeOutgoing(t *testing.T, fake *fakeModule, d *Driver, w *eventWatcher) {
	t.Helper()
	if err := d.Dial(context.Background(), "10086"); err != nil {
		t.Fatal(err)
	}
	fake.setCalls(fakeCall{id: 3, dir: 0, stat: 0, number: "10086"})
	fake.urc(`+QIND: "ccinfo",3,0,0,0,0,"10086",129`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallActive }, time.Second)
}

// AT+CHUP failing while the call stays up is tried again until the call
// is gone.
func TestHangupRetriedWhileCallListed(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	activeOutgoing(t, fake, d, w)
	var n atomic.Int32
	fake.mu.Lock()
	fake.override["AT+CHUP"] = func(string) []string {
		if n.Add(1) <= 2 {
			return []string{"ERROR"}
		}
		fake.setCalls()
		go func() {
			time.Sleep(20 * time.Millisecond)
			fake.urc(`+QIND: "ccinfo",3,0,-1,0,0,"10086",129`)
		}()
		return []string{"OK"}
	}
	fake.mu.Unlock()
	if err := d.Hangup(context.Background()); err != nil {
		t.Errorf("Hangup = %v", err)
	}
	ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	if ended.Reason != modem.EndLocal {
		t.Errorf("ended = %+v", ended)
	}
	if got := n.Load(); got != 3 {
		t.Errorf("AT+CHUP sent %d times, want 3", got)
	}
	waitStatus(t, d, func(s modem.Status) bool { return !s.InCall }, time.Second)
}

// A module that never takes the hangup gets a bounded number of tries.
func TestHangupGivesUpAfterBoundedTries(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	activeOutgoing(t, fake, d, w)
	fake.mu.Lock()
	fake.override["AT+CHUP"] = func(string) []string { return []string{"+CME ERROR: unknown"} }
	fake.mu.Unlock()
	if err := d.Hangup(context.Background()); err == nil {
		t.Error("Hangup succeeded although the module refused every AT+CHUP")
	}
	time.Sleep(200 * time.Millisecond)
	if got := fake.count("AT+CHUP"); got != hangupAttempts {
		t.Errorf("AT+CHUP sent %d times, want %d", got, hangupAttempts)
	}
	if !d.Status().InCall {
		t.Error("call dropped although the module still has it")
	}
}

// answeredIncoming rings in a call from 5550100 with id 1, answers it and
// waits until the driver knows the call's id.
func answeredIncoming(t *testing.T, fake *fakeModule, d *Driver, w *eventWatcher) {
	t.Helper()
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: "5550100"})
	fake.urc("RING", `+CLIP: "5550100",129,,,,0`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)
	if err := d.Answer(context.Background()); err != nil {
		t.Fatal(err)
	}
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallActive }, time.Second)
	deadline := time.Now().Add(time.Second)
	for {
		d.mu.Lock()
		id := 0
		if d.call != nil {
			id = d.call.id
		}
		d.mu.Unlock()
		if id == 1 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("call id %d, want 1", id)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// When the hangup fails and the module meanwhile lists a different call (a
// new incoming one, possibly with the old call's id), that call must not
// be hung up by a retry, the old call is reported as ended, and a new call
// that rings is announced. Each case but the first is told apart from ours
// by one rule of couldBe alone (TestCouldBe has the rules one by one).
func TestHangupRetryLeavesNewCallAlone(t *testing.T) {
	tests := []struct {
		name     string
		outgoing bool     // our call is an active outgoing one, else an answered incoming one (id 1, 5550100)
		next     fakeCall // what the module lists after the failed AT+CHUP
		rings    bool     // next is a ringing call, announced once ours has ended
		sameID   bool     // next reuses our id: the poll takes it for ours, so ours does not end here
	}{
		{"other direction", true, fakeCall{id: 1, dir: 1, stat: 4, number: "5550199"}, true, false},
		{"other id", false, fakeCall{id: 2, dir: 1, stat: 1, number: "5550100"}, false, false},
		{"same id, other caller", false, fakeCall{id: 1, dir: 1, stat: 0, number: "5550199"}, false, true},
		{"same id, same caller, ringing again", false, fakeCall{id: 1, dir: 1, stat: 4, number: "5550100"}, false, true},
		{"same id, other caller, ringing", false, fakeCall{id: 1, dir: 1, stat: 4, number: "5550199"}, false, true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			fake := newFakeModule(t)
			d := testDriver(t, fake)
			w := watch(d)
			if tc.outgoing {
				activeOutgoing(t, fake, d, w)
			} else {
				answeredIncoming(t, fake, d, w)
			}
			fake.mu.Lock()
			fake.override["AT+CHUP"] = func(string) []string {
				// The module drops our call anyway and lists the next one.
				fake.setCalls(tc.next)
				return []string{"ERROR"}
			}
			fake.mu.Unlock()
			if err := d.Hangup(context.Background()); err != nil {
				t.Errorf("Hangup = %v", err)
			}
			time.Sleep(400 * time.Millisecond) // several retry intervals
			if got := fake.count("AT+CHUP"); got != 1 {
				t.Errorf("AT+CHUP sent %d times; the new call was hit", got)
			}
			if tc.sameID {
				// The poll matches by direction and id only (the number and
				// state the module lists for an answered call are
				// unmeasured), so it keeps tracking the entry as ours. What
				// matters here is that the retry left the new call alone.
				return
			}
			ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
			if ended.Reason != modem.EndLocal || ended.Incoming == tc.outgoing {
				t.Errorf("ended = %+v", ended)
			}
			if !tc.rings {
				return
			}
			// The module repeats RING while the new call rings.
			before := len(ringings(w.callEvents()))
			fake.urc("RING")
			deadline := time.Now().Add(2 * time.Second)
			for {
				r := ringings(w.callEvents())
				if len(r) > before {
					if r[len(r)-1].Number != tc.next.number {
						t.Errorf("new call rang as %+v", r[len(r)-1])
					}
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("new call never announced; events %+v", w.callEvents())
				}
				time.Sleep(5 * time.Millisecond)
			}
		})
	}
}

// couldBe, rule by rule. In TestHangupRetryLeavesNewCallAlone the call
// loop can end our call (two polls without it) before the hangup's retry
// looks, which hides a missing id check there; here each rule decides alone.
func TestCouldBe(t *testing.T) {
	answered := &callState{id: 1, call: modem.Call{Incoming: true, Number: "5550100", State: modem.CallActive, WasActive: true}}
	ringing := &callState{id: 1, call: modem.Call{Incoming: true, Number: "5550100", State: modem.CallRinging}}
	unknown := &callState{call: modem.Call{Incoming: true, State: modem.CallRinging}}
	dialling := &callState{id: 3, call: modem.Call{Number: "10086", State: modem.CallAlerting}}
	for _, tc := range []struct {
		name string
		c    *callState
		e    callEntry
		want bool
	}{
		{"answered, itself", answered, callEntry{id: 1, dir: 1, stat: 0, number: "5550100"}, true},
		{"answered, held", answered, callEntry{id: 1, dir: 1, stat: 1, number: "5550100"}, true},
		{"answered, no number listed", answered, callEntry{id: 1, dir: 1, stat: 0}, true},
		{"answered, other direction", answered, callEntry{id: 1, dir: 0, stat: 0, number: "5550100"}, false},
		{"answered, other id", answered, callEntry{id: 2, dir: 1, stat: 0, number: "5550100"}, false},
		{"answered, other caller", answered, callEntry{id: 1, dir: 1, stat: 0, number: "5550199"}, false},
		{"answered, ringing again", answered, callEntry{id: 1, dir: 1, stat: 4, number: "5550100"}, false},
		{"answered, waiting", answered, callEntry{id: 1, dir: 1, stat: 5, number: "5550100"}, false},
		{"ringing, itself", ringing, callEntry{id: 1, dir: 1, stat: 4, number: "5550100"}, true},
		{"id not known yet", unknown, callEntry{id: 4, dir: 1, stat: 4, number: "5550199"}, true},
		{"outgoing, itself", dialling, callEntry{id: 3, dir: 0, stat: 3, number: "10086"}, true},
		{"outgoing, other number listed", dialling, callEntry{id: 3, dir: 0, stat: 3, number: "+8610086"}, true},
		{"outgoing, other id", dialling, callEntry{id: 1, dir: 0, stat: 3, number: "10086"}, false},
	} {
		if got := couldBe(tc.c, tc.e); got != tc.want {
			t.Errorf("%s: couldBe = %v", tc.name, got)
		}
	}
}

// The audio fails after it was opened but before ATD: the call is not
// placed at all, and the audio is switched off again.
func TestDialAudioFailsBeforeATD(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	s, err := d.current()
	if err != nil {
		t.Fatal(err)
	}
	s.beforeATD = func() {
		fake.mu.Lock()
		pcm := fake.pcm
		fake.mu.Unlock()
		pcm.fail(syscall.EIO)
		deadline := time.Now().Add(2 * time.Second)
		for {
			d.mu.Lock()
			failed := d.call != nil && d.call.audioFailed
			d.mu.Unlock()
			if failed {
				return
			}
			if time.Now().After(deadline) {
				t.Error("audio failure not noticed")
				return
			}
			time.Sleep(5 * time.Millisecond)
		}
	}
	start := len(fake.commands())
	if err := d.Dial(context.Background(), "10086"); err == nil {
		t.Error("Dial succeeded with failed audio")
	}
	fake.waitCmd(t, start, "AT+QPCMV=0", time.Second)
	if i := indexOf(fake.commands(), start, "ATD"); i >= 0 {
		t.Errorf("ATD sent with failed audio: %q", fake.commands()[start:])
	}
	waitStatus(t, d, func(s modem.Status) bool { return !s.InCall }, time.Second)
	if got := w.callEvents(); len(got) != 0 {
		t.Errorf("call events %+v for a call never placed", got)
	}
}

// The audio fails while ATD is in flight: watchAudio leaves the hangup to
// Dial, which hangs up as soon as the module has the call.
func TestDialAudioFailsDuringATD(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	fake.mu.Lock()
	fake.delays["ATD"] = 800 * time.Millisecond
	fake.mu.Unlock()
	start := len(fake.commands())
	done := make(chan error, 1)
	go func() { done <- d.Dial(context.Background(), "10086") }()
	atd := fake.waitCmd(t, start, "ATD", 2*time.Second)
	fake.mu.Lock()
	pcm := fake.pcm
	fake.mu.Unlock()
	pcm.fail(syscall.EIO)
	deadline := time.Now().Add(2 * time.Second)
	for {
		d.mu.Lock()
		failed := d.call != nil && d.call.audioFailed
		placed := d.call != nil && d.call.placed
		d.mu.Unlock()
		if failed && placed {
			t.Fatal("ATD returned before the audio failure was seen; the ATD delay is too short")
		}
		if failed {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("audio failure not noticed")
		}
		time.Sleep(5 * time.Millisecond)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Errorf("Dial = %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Dial did not return")
	}
	fake.waitCmd(t, atd, "AT+CHUP", 2*time.Second)
	ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	if ended.Reason != modem.EndFailed || ended.WasActive {
		t.Errorf("ended = %+v", ended)
	}
	waitStatus(t, d, func(s modem.Status) bool { return !s.InCall }, time.Second)
}

// The PCM port failing while the AT port is fine ends the call as failed
// instead of leaving it up and silent.
func TestPCMFailureEndsCall(t *testing.T) {
	tests := []struct {
		name     string
		active   bool
		breakPCM func(fake *fakeModule)
	}{
		{"port gone, active", true, func(fake *fakeModule) { fake.pcm.fail(syscall.EIO) }},
		{"writes fail, active", true, func(fake *fakeModule) {
			fake.mu.Lock()
			fake.pcmWrite = func([]byte) (int, error) { return 0, syscall.EIO }
			fake.mu.Unlock()
		}},
		{"port gone, dialling", false, func(fake *fakeModule) { fake.pcm.fail(syscall.EIO) }},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			fake := newFakeModule(t)
			d := testDriver(t, fake)
			w := watch(d)
			if tc.active {
				activeOutgoing(t, fake, d, w)
			} else {
				if err := d.Dial(context.Background(), "10086"); err != nil {
					t.Fatal(err)
				}
				fake.setCalls(fakeCall{id: 3, dir: 0, stat: 3, number: "10086"})
				w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallAlerting }, time.Second)
			}
			start := len(fake.commands())
			tc.breakPCM(fake)
			fake.waitCmd(t, start, "AT+CHUP", 2*time.Second)
			ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
			if ended.Reason != modem.EndFailed || ended.WasActive != tc.active {
				t.Errorf("ended = %+v", ended)
			}
			fake.waitCmd(t, start, "AT+QPCMV=0", time.Second)
			waitStatus(t, d, func(s modem.Status) bool { return !s.InCall }, time.Second)
		})
	}
}

// A call that ends normally stops its pump on purpose; that is no failure
// and sends no hangup.
func TestNormalEndIsNoAudioFailure(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	activeOutgoing(t, fake, d, w)
	fake.setCalls()
	fake.urc(`+QIND: "ccinfo",3,0,-1,0,0,"10086",129`)
	ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	if ended.Reason != modem.EndRemote {
		t.Errorf("ended = %+v", ended)
	}
	time.Sleep(400 * time.Millisecond) // past watchAudio's wait
	if n := fake.count("AT+CHUP"); n != 0 {
		t.Errorf("AT+CHUP sent %d times after a normal end", n)
	}
}
