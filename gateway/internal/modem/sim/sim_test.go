package sim

import (
	"context"
	"errors"
	"slices"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/pdu"
)

type collector struct {
	mu  sync.Mutex
	evs []modem.Event
}

func collect(s *Sim) *collector {
	c := &collector{}
	go func() {
		for ev := range s.Events() {
			c.mu.Lock()
			c.evs = append(c.evs, ev)
			c.mu.Unlock()
		}
	}()
	return c
}

func (c *collector) calls() []modem.Call {
	c.mu.Lock()
	defer c.mu.Unlock()
	var out []modem.Call
	for _, ev := range c.evs {
		if ce, ok := ev.(modem.CallEvent); ok {
			out = append(out, ce.Call)
		}
	}
	return out
}

func (c *collector) waitEnded(t *testing.T) []modem.Call {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		calls := c.calls()
		if len(calls) > 0 && calls[len(calls)-1].State == modem.CallEnded {
			return calls
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("call did not end; events %+v", c.calls())
	return nil
}

func (c *collector) waitState(t *testing.T, st modem.CallState) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		for _, call := range c.calls() {
			if call.State == st {
				return
			}
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("state %v not reached; events %+v", st, c.calls())
}

func newSim(t *testing.T, o Options) (*Sim, *collector) {
	t.Helper()
	if o.TimeScale == 0 {
		o.TimeScale = 0.01
	}
	s := New(o)
	t.Cleanup(func() { s.Close() })
	return s, collect(s)
}

func callStates(calls []modem.Call) []modem.CallState {
	var out []modem.CallState
	for _, c := range calls {
		out = append(out, c.State)
	}
	return out
}

func TestOutgoingBySuffix(t *testing.T) {
	tests := []struct {
		number string
		states []modem.CallState
		reason modem.EndReason
		hangup bool
	}{
		{"+8613800130000", []modem.CallState{modem.CallDialing, modem.CallAlerting, modem.CallEnded}, modem.EndBusy, false},
		{"+8613800130001", []modem.CallState{modem.CallDialing, modem.CallAlerting, modem.CallEnded}, modem.EndNoAnswer, false},
		{"+8613800138000", []modem.CallState{modem.CallDialing, modem.CallAlerting, modem.CallActive, modem.CallEnded}, modem.EndLocal, true},
	}
	for _, tc := range tests {
		t.Run(tc.number, func(t *testing.T) {
			s, c := newSim(t, Options{})
			if err := s.Dial(context.Background(), tc.number); err != nil {
				t.Fatal(err)
			}
			if err := s.Dial(context.Background(), "10086"); !errors.Is(err, modem.ErrBusy) {
				t.Errorf("second Dial: %v", err)
			}
			if !s.Status().InCall {
				t.Error("status not in call")
			}
			if tc.hangup {
				c.waitState(t, modem.CallActive)
				if err := s.Hangup(context.Background()); err != nil {
					t.Fatal(err)
				}
			}
			calls := c.waitEnded(t)
			if got := callStates(calls); !slices.Equal(got, tc.states) {
				t.Errorf("states %v, want %v", got, tc.states)
			}
			end := calls[len(calls)-1]
			if end.Reason != tc.reason || end.Number != tc.number || end.Incoming {
				t.Errorf("end = %+v", end)
			}
			if _, err := s.ReadAudio(context.Background()); !errors.Is(err, modem.ErrNoCall) {
				t.Errorf("ReadAudio after end: %v", err)
			}
		})
	}
}

func TestDialErrors(t *testing.T) {
	s, _ := newSim(t, Options{Offline: true})
	if err := s.Dial(context.Background(), "10086"); !errors.Is(err, modem.ErrOffline) {
		t.Errorf("offline: %v", err)
	}
	s.SetOnline(true)
	s.SetIMS(false)
	if err := s.Dial(context.Background(), "10086"); !errors.Is(err, modem.ErrOffline) {
		t.Errorf("no IMS: %v", err)
	}
	s.SetIMS(true)
	if err := s.Dial(context.Background(), "10086;ATH"); err == nil {
		t.Error("bad number accepted")
	}
	if err := s.Answer(context.Background()); !errors.Is(err, modem.ErrNoCall) {
		t.Errorf("Answer: %v", err)
	}
	if err := s.SendDTMF(context.Background(), "1"); !errors.Is(err, modem.ErrNoCall) {
		t.Errorf("DTMF: %v", err)
	}
	if err := s.Hangup(context.Background()); err != nil {
		t.Errorf("Hangup without call: %v", err)
	}
}

func TestIncomingMissedAndAnswered(t *testing.T) {
	s, c := newSim(t, Options{})
	if err := s.IncomingCall("", 50*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	calls := c.waitEnded(t)
	end := calls[len(calls)-1]
	if end.Reason != modem.EndRemote || end.WasActive || !end.Incoming || end.Number != "" {
		t.Errorf("missed call = %+v", end)
	}

	if err := s.IncomingCall("+8613800138000", time.Hour); err != nil {
		t.Fatal(err)
	}
	if err := s.IncomingCall("+8613800138001", time.Hour); !errors.Is(err, modem.ErrBusy) {
		t.Errorf("second incoming: %v", err)
	}
	if err := s.Answer(context.Background()); err != nil {
		t.Fatal(err)
	}
	if err := s.SendDTMF(context.Background(), "12#"); err != nil || s.DTMF() != "12#" {
		t.Errorf("DTMF: %v %q", err, s.DTMF())
	}
	if err := s.RemoteHangup(); err != nil {
		t.Fatal(err)
	}
	if err := s.RemoteHangup(); !errors.Is(err, modem.ErrNoCall) {
		t.Errorf("RemoteHangup twice: %v", err)
	}
	deadline := time.Now().Add(time.Second)
	for {
		calls = c.calls()
		end = calls[len(calls)-1]
		if end.State == modem.CallEnded && end.WasActive {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("answered call did not end: %+v", calls)
		}
		time.Sleep(5 * time.Millisecond)
	}
	if end.Reason != modem.EndRemote || end.Number != "+8613800138000" {
		t.Errorf("answered call end = %+v", end)
	}
}

func TestToneAudioPaced(t *testing.T) {
	s, c := newSim(t, Options{})
	s.IncomingCall("+8613800138000", time.Hour)
	if _, err := s.ReadAudio(context.Background()); !errors.Is(err, modem.ErrNoCall) {
		t.Errorf("audio before answer: %v", err)
	}
	s.Answer(context.Background())
	c.waitState(t, modem.CallActive)
	start := time.Now()
	var frames []modem.Frame
	for len(frames) < 15 {
		f, err := s.ReadAudio(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		frames = append(frames, f)
	}
	// 15 frames take about 300 ms at 20 ms each.
	if took := time.Since(start); took < 200*time.Millisecond || took > 800*time.Millisecond {
		t.Errorf("15 frames in %v", took)
	}
	// 440 Hz: 8.8 cycles, so about 17.6 sign changes, per 20 ms frame.
	crossings := 0
	prev := frames[5][0]
	for _, f := range frames[5:] {
		for _, v := range f {
			if (v >= 0) != (prev >= 0) {
				crossings++
			}
			prev = v
		}
	}
	if perFrame := float64(crossings) / 10; perFrame < 16 || perFrame > 19 {
		t.Errorf("%.1f zero crossings per frame, want about 17.6", perFrame)
	}
}

func TestEchoMode(t *testing.T) {
	s, c := newSim(t, Options{Echo: true, EchoDelay: 100 * time.Millisecond})
	s.Dial(context.Background(), "+8613800138000")
	c.waitState(t, modem.CallActive)
	var marker modem.Frame
	for i := range marker {
		marker[i] = 1234
	}
	sentAt := time.Now()
	s.WriteAudio(marker)
	for {
		f, err := s.ReadAudio(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		if f[0] == 1234 {
			if d := time.Since(sentAt); d < 80*time.Millisecond || d > 600*time.Millisecond {
				t.Errorf("echo after %v, want about 100 ms", d)
			}
			return
		}
		if time.Since(sentAt) > 2*time.Second {
			t.Fatal("echo never came back")
		}
	}
}

func TestInjectSMSOutOfOrderAndDelete(t *testing.T) {
	s, c := newSim(t, Options{})
	text := strings.Repeat("长短信，", 40) // 160 characters: three UCS2 parts
	parts, err := s.InjectSMS("+8613800138000", text, SMSOptions{Reverse: true})
	if err != nil || len(parts) != 3 {
		t.Fatalf("inject: %v, %d parts", err, len(parts))
	}
	first, _ := pdu.Decode(parts[0].PDU)
	if first.Concat == nil || first.Concat.Seq != 3 {
		t.Errorf("first stored part is %+v, want the last one", first.Concat)
	}
	// One SMSEvent per stored part, each listing everything stored so far.
	deadline := time.Now().Add(time.Second)
	var events []modem.SMSEvent
	for time.Now().Before(deadline) {
		c.mu.Lock()
		events = events[:0]
		for _, ev := range c.evs {
			if se, ok := ev.(modem.SMSEvent); ok {
				events = append(events, se)
			}
		}
		c.mu.Unlock()
		if len(events) > 0 && len(events[len(events)-1].Parts) == 3 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	last := events[len(events)-1].Parts
	var msgs []*pdu.Message
	for _, p := range last {
		m, err := pdu.Decode(p.PDU)
		if err != nil {
			t.Fatal(err)
		}
		msgs = append(msgs, m)
	}
	sort.Slice(msgs, func(i, j int) bool { return msgs[i].Concat.Seq < msgs[j].Concat.Seq })
	if pdu.JoinText(msgs) != text {
		t.Error("parts do not reassemble")
	}
	if st := s.Status(); st.SMSUsed != 3 {
		t.Errorf("SMSUsed = %d", st.SMSUsed)
	}
	for _, p := range parts {
		if err := s.DeleteSMS(context.Background(), p); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.DeleteSMS(context.Background(), parts[0]); err != nil {
		t.Errorf("deleting an empty slot: %v", err)
	}
	if len(s.Stored()) != 0 || s.Status().SMSUsed != 0 {
		t.Error("storage not empty")
	}
	if _, err := s.InjectSMS("Example", "Your code is 123456", SMSOptions{Store: "SM"}); err != nil {
		t.Errorf("alphanumeric sender: %v", err)
	}
}

// A delete from a stale listing must not erase the message that has since
// taken the freed slot.
func TestDeleteSMSLeavesRefilledSlot(t *testing.T) {
	s, _ := newSim(t, Options{})
	old, err := s.InjectSMS("5550100", "first", SMSOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if err := s.DeleteSMS(context.Background(), old[0]); err != nil {
		t.Fatal(err)
	}
	fresh, err := s.InjectSMS("5550100", "second", SMSOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if fresh[0].Index != old[0].Index {
		t.Fatalf("new message in slot %d, want the freed slot %d", fresh[0].Index, old[0].Index)
	}
	if err := s.DeleteSMS(context.Background(), old[0]); err != nil {
		t.Errorf("stale delete: %v", err)
	}
	if got := s.Stored(); len(got) != 1 || !slices.Equal(got[0].PDU, fresh[0].PDU) {
		t.Errorf("stored after a stale delete = %+v, want the new message", got)
	}
	if err := s.DeleteSMS(context.Background(), modem.SMSPart{Store: "ME", Index: 0}); err == nil {
		t.Error("delete without a PDU accepted")
	}
}

func TestSendSMS(t *testing.T) {
	s, _ := newSim(t, Options{})
	text := strings.Repeat("a", 200)
	if err := s.SendSMS(context.Background(), "+8613800138000", text); err != nil {
		t.Fatal(err)
	}
	sent := s.Sent()
	if len(sent) != 1 || sent[0].Text != text || len(sent[0].Parts) != 2 {
		t.Fatalf("sent = %+v", sent)
	}
	s.FailSMS(errors.New("network said no"))
	err := s.SendSMS(context.Background(), "+8613800138000", text)
	if err == nil || !strings.Contains(err.Error(), "part 1 of 2") {
		t.Errorf("failure: %v", err)
	}
	s.FailSMS(nil)
	if err := s.SendSMS(context.Background(), "bad", "x"); err == nil {
		t.Error("bad number accepted")
	}
	s.SetOnline(false)
	if err := s.SendSMS(context.Background(), "10086", "x"); !errors.Is(err, modem.ErrOffline) {
		t.Errorf("offline send: %v", err)
	}
}

func TestStatusEventsAndOfflineEndsCall(t *testing.T) {
	s, c := newSim(t, Options{})
	s.SetSignal(2)
	s.SetSignal(2) // no change, no event
	s.Dial(context.Background(), "+8613800138000")
	s.SetOnline(false)
	calls := c.waitEnded(t)
	if calls[len(calls)-1].Reason != modem.EndModemLost {
		t.Errorf("end = %+v", calls[len(calls)-1])
	}
	time.Sleep(20 * time.Millisecond)
	c.mu.Lock()
	var bars []int
	for _, ev := range c.evs {
		if se, ok := ev.(modem.StatusEvent); ok {
			bars = append(bars, se.Status.SignalBars)
		}
	}
	c.mu.Unlock()
	if len(bars) == 0 || bars[0] != 2 {
		t.Errorf("status events %v", bars)
	}
	if st := s.Status(); st.Online || st.InCall {
		t.Errorf("status %+v", st)
	}
}

func TestPeriodicRescan(t *testing.T) {
	s, c := newSim(t, Options{ScanInterval: 20 * time.Millisecond})
	s.InjectSMS("10086", "hi", SMSOptions{})
	time.Sleep(120 * time.Millisecond)
	c.mu.Lock()
	n := 0
	for _, ev := range c.evs {
		if _, ok := ev.(modem.SMSEvent); ok {
			n++
		}
	}
	c.mu.Unlock()
	if n < 3 {
		t.Errorf("%d SMS events, want the stored part announced repeatedly", n)
	}
}
