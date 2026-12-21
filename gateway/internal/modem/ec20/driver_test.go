package ec20

import (
	"context"
	"encoding/hex"
	"errors"
	"slices"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/pdu"
)

func TestInitSequence(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	cmds := fake.commands()
	// AT+CMEE? first: a new port is resynced (after an ESC) before use.
	want := []string{"AT+CMEE?", "ATE0", "AT+CMEE=2", `AT+QURCCFG="urcport","usbat"`, `AT+QURCCFG="urcport"`,
		"AT+CLIP=1", `AT+QINDCFG="ccinfo",1`, "AT+CMGF=0", "AT+CNMI=2,1,0,0,0", "AT+QPCMV=0"}
	if len(cmds) < len(want) || !slices.Equal(cmds[:len(want)], want) {
		t.Fatalf("init sequence = %q, want prefix %q", cmds, want)
	}
	st := d.Status()
	wantSt := modem.Status{Online: true, Operator: "EXAMPLE MOBILE", RAT: "LTE", SignalBars: 4,
		IMSRegistered: true, SMSUsed: 0, SMSTotal: 255}
	if st != wantSt {
		t.Errorf("status = %+v, want %+v", st, wantSt)
	}
	// Nothing persistent or SIM-altering may ever be sent.
	for _, c := range cmds {
		u := strings.ToUpper(c)
		for _, bad := range []string{"AT+CPIN=", `AT+QCFG="USBCFG"`, "AT+QMBNCFG", `AT+QCFG="IMS",`, "AT&F", "AT+CFUN"} {
			if strings.HasPrefix(u, bad) {
				t.Errorf("forbidden command sent: %q", c)
			}
		}
	}
}

func TestStatusSIMNotReady(t *testing.T) {
	fake := newFakeModule(t)
	fake.pin = "SIM PIN"
	d := New(Config{Ports: fake, PollInterval: time.Hour})
	defer d.Close()
	fake.waitCmd(t, 0, "AT+CPIN?", 2*time.Second)
	time.Sleep(50 * time.Millisecond)
	if st := d.Status(); st.Online {
		t.Errorf("online without a ready SIM: %+v", st)
	}
	if fake.count("AT+COPS?") != 0 || fake.count("AT+CMGL") != 0 {
		t.Errorf("polled the network or scanned SMS with the SIM locked: %q", fake.commands())
	}
	if err := d.Dial(context.Background(), "10086"); !errors.Is(err, modem.ErrOffline) {
		t.Errorf("Dial offline: %v", err)
	}
	if err := d.SendSMS(context.Background(), "10086", "x"); !errors.Is(err, modem.ErrOffline) {
		t.Errorf("SendSMS offline: %v", err)
	}
}

func TestStatusEventsOnlyOnChange(t *testing.T) {
	fake := newFakeModule(t)
	d := New(Config{Ports: fake, PollInterval: 30 * time.Millisecond})
	defer d.Close()
	w := watch(d)
	waitStatus(t, d, func(s modem.Status) bool { return s.Online }, 2*time.Second)
	n := fake.count("AT+CSQ")
	for fake.count("AT+CSQ") < n+5 {
		time.Sleep(10 * time.Millisecond)
	}
	w.mu.Lock()
	statusEvents := 0
	for _, ev := range w.evs {
		if _, ok := ev.(modem.StatusEvent); ok {
			statusEvents++
		}
	}
	w.mu.Unlock()
	if statusEvents != 1 {
		t.Errorf("%d status events for an unchanging module, want 1", statusEvents)
	}
	fake.mu.Lock()
	fake.ims = false
	fake.mu.Unlock()
	waitStatus(t, d, func(s modem.Status) bool { return s.Online && !s.IMSRegistered }, 2*time.Second)
	if err := d.Dial(context.Background(), "10086"); !errors.Is(err, modem.ErrOffline) {
		t.Errorf("Dial without IMS: %v", err)
	}
}

func TestCLCCIgnoresIMSBearers(t *testing.T) {
	lines := []string{
		`+CLCC: 1,0,0,1,0,"",128`,
		`+CLCC: 2,0,0,1,0,"",128`,
		`+CLCC: 3,0,2,0,0,"10086",129`,
	}
	got := parseCLCC(lines)
	if len(got) != 1 || got[0].id != 3 || got[0].stat != 2 || got[0].number != "10086" {
		t.Errorf("parseCLCC = %+v", got)
	}
	if got := parseCLCC(lines[:2]); len(got) != 0 {
		t.Errorf("bearers taken for calls: %+v", got)
	}
}

// The measured outgoing call: dialing and alerting only via AT+CLCC, active
// via ccinfo, local hangup, then AT+CEER and AT+QPCMV=0.
func TestOutgoingCallTimeline(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	start := len(fake.commands())

	if err := d.Dial(context.Background(), "10086"); err != nil {
		t.Fatal(err)
	}
	if err := d.Dial(context.Background(), "10010"); !errors.Is(err, modem.ErrBusy) {
		t.Errorf("second Dial: %v", err)
	}
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallDialing }, time.Second)
	fake.waitCmd(t, start, "AT+CLCC", time.Second)

	fake.setCalls(fakeCall{id: 3, dir: 0, stat: 3, number: "10086"})
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallAlerting }, time.Second)

	fake.setCalls(fakeCall{id: 3, dir: 0, stat: 0, number: "10086"})
	fake.urc(`+QIND: "ccinfo",3,0,0,0,0,"10086",129`)
	active, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallActive }, time.Second)
	if !active.WasActive || active.Incoming || active.Number != "10086" {
		t.Errorf("active call = %+v", active)
	}
	if !d.Status().InCall {
		t.Error("status does not show the call")
	}
	if err := d.SendDTMF(context.Background(), "1#"); err != nil {
		t.Errorf("DTMF: %v", err)
	}
	if _, ok := d.AudioStats(); !ok {
		t.Error("no audio during the call")
	}

	if err := d.Hangup(context.Background()); err != nil {
		t.Fatal(err)
	}
	ended, calls := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	if ended.Reason != modem.EndLocal || !ended.WasActive || !strings.Contains(ended.Detail, "6,256") {
		t.Errorf("ended = %+v", ended)
	}
	wantStates := []modem.CallState{modem.CallDialing, modem.CallAlerting, modem.CallActive, modem.CallEnded}
	if got := states(calls); !slices.Equal(got, wantStates) {
		t.Errorf("states = %v, want %v", got, wantStates)
	}

	cmds := fake.commands()
	order := []string{"AT+QPCMV=1,0", "ATD10086;", "AT+VTS=1", "AT+VTS=#", "AT+CHUP", "AT+CEER", "AT+QPCMV=0"}
	pos := start
	for _, c := range order {
		i := indexOf(cmds, pos, c)
		if i < 0 {
			t.Fatalf("%q missing or out of order in %q", c, cmds[start:])
		}
		pos = i + 1
	}
	if fake.pcm == nil || !fake.pcm.isClosed() {
		t.Error("PCM port not closed after the call")
	}
	if d.Status().InCall {
		t.Error("status still in call")
	}
	if _, err := d.ReadAudio(context.Background()); !errors.Is(err, modem.ErrNoCall) {
		t.Errorf("ReadAudio after call: %v", err)
	}
	// Uplink silence was paced out while the call was up.
	fake.mu.Lock()
	writes := len(fake.pcmWrites)
	fake.mu.Unlock()
	if writes == 0 {
		t.Error("no uplink frames written")
	}
}

func TestIncomingAnswerRemoteHangup(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	start := len(fake.commands())

	if err := d.Answer(context.Background()); !errors.Is(err, modem.ErrNoCall) {
		t.Errorf("Answer with no call: %v", err)
	}
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: "+8613800138000"})
	fake.urc("RING", `+CLIP: "+8613800138000",145,,,,0`)
	ring, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)
	if !ring.Incoming || ring.Number != "+8613800138000" {
		t.Errorf("ringing = %+v", ring)
	}
	if err := d.Dial(context.Background(), "10086"); !errors.Is(err, modem.ErrBusy) {
		t.Errorf("Dial while ringing: %v", err)
	}
	if err := d.Answer(context.Background()); err != nil {
		t.Fatal(err)
	}
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallActive }, time.Second)
	cmds := fake.commands()
	if i, j := indexOf(cmds, start, "AT+QPCMV=1,0"), indexOf(cmds, start, "ATA"); i < 0 || j < 0 || i > j {
		t.Errorf("QPCMV must precede ATA: %q", cmds[start:])
	}

	// Remote hangs up.
	fake.setCalls()
	fake.urc("NO CARRIER", `+QIND: "ccinfo",1,1,-1,0,0,"+8613800138000",145`)
	ended, calls := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	if ended.Reason != modem.EndRemote || !ended.WasActive || !ended.Incoming {
		t.Errorf("ended = %+v", ended)
	}
	if got := states(calls); !slices.Equal(got, []modem.CallState{modem.CallRinging, modem.CallActive, modem.CallEnded}) {
		t.Errorf("states = %v", got)
	}
}

func TestIncomingWithheldViaRingOnly(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	// RING without +CLIP: the number comes from AT+CLCC, here withheld.
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: ""})
	fake.urc("RING")
	ring, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)
	if ring.Number != "" || !ring.Incoming {
		t.Errorf("ringing = %+v", ring)
	}
	// The caller gives up: the call disappears from AT+CLCC.
	fake.setCalls()
	ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	if ended.Reason != modem.EndRemote || ended.WasActive {
		t.Errorf("missed call ended = %+v", ended)
	}
}

func TestRejectIncoming(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: "+8613800138000"})
	fake.urc(`+QIND: "ccinfo",1,1,4,0,0,"+8613800138000",145`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)
	if err := d.Hangup(context.Background()); err != nil {
		t.Fatal(err)
	}
	ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	if ended.Reason != modem.EndLocal {
		t.Errorf("rejected call ended = %+v", ended)
	}
}

func TestOutgoingFailures(t *testing.T) {
	tests := []struct {
		name   string
		urcs   []string
		reason modem.EndReason
	}{
		{"busy", []string{"BUSY"}, modem.EndBusy},
		{"no answer", []string{"NO ANSWER"}, modem.EndNoAnswer},
		{"released before answer", []string{`+QIND: "ccinfo",3,0,-1,0,0,"+8613800138000",145`}, modem.EndFailed},
		{"vanished from CLCC", nil, modem.EndFailed},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			fake := newFakeModule(t)
			d := testDriver(t, fake)
			w := watch(d)
			if err := d.Dial(context.Background(), "+8613800138000"); err != nil {
				t.Fatal(err)
			}
			fake.setCalls(fakeCall{id: 3, dir: 0, stat: 3, number: "+8613800138000"})
			w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallAlerting }, time.Second)
			fake.setCalls()
			if tc.urcs != nil {
				fake.urc(tc.urcs...)
			}
			ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
			if ended.Reason != tc.reason || ended.WasActive {
				t.Errorf("ended = %+v, want reason %v", ended, tc.reason)
			}
			if fake.count("AT+QPCMV=0") < 2 { // init + after the call
				t.Errorf("PCM not switched off: %q", fake.commands())
			}
			// The slot is free again.
			waitStatus(t, d, func(s modem.Status) bool { return !s.InCall }, time.Second)
		})
	}
}

// The release (ccinfo -1) can come before the BUSY or NO ANSWER that says
// why; the result line still decides the reason.
func TestOutgoingResultAfterRelease(t *testing.T) {
	tests := []struct {
		result string
		reason modem.EndReason
	}{
		{"BUSY", modem.EndBusy},
		{"NO ANSWER", modem.EndNoAnswer},
		{"NO CARRIER", modem.EndFailed},
	}
	for _, tc := range tests {
		t.Run(tc.result, func(t *testing.T) {
			fake := newFakeModule(t)
			d := testDriver(t, fake)
			w := watch(d)
			if err := d.Dial(context.Background(), "5550100"); err != nil {
				t.Fatal(err)
			}
			fake.setCalls(fakeCall{id: 3, dir: 0, stat: 3, number: "5550100"})
			w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallAlerting }, time.Second)
			fake.mu.Lock()
			fake.delays["AT+CEER"] = 100 * time.Millisecond // the end is reported after AT+CEER
			fake.mu.Unlock()
			fake.setCalls()
			fake.urc(`+QIND: "ccinfo",3,0,-1,0,0,"5550100",129`, tc.result)
			ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
			if ended.Reason != tc.reason {
				t.Errorf("ended = %+v, want reason %v", ended, tc.reason)
			}
		})
	}
}

// The caller gives up while AT+QPCMV=1,0 for Answer is in flight, and the
// driver sees the end before that command returns. PCM mode must still be
// switched off and the call gap armed.
func TestAnswerRaceWithHangupSwitchesPCMOff(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: "5550100"})
	fake.urc(`+CLIP: "5550100",129,,,,0`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)

	fake.mu.Lock()
	fake.override["AT+QPCMV=1,0"] = func(string) []string {
		fake.mu.Lock()
		fake.pcmv = "1,0"
		fake.calls = nil
		fake.mu.Unlock()
		fake.urc("NO CARRIER", `+QIND: "ccinfo",1,1,-1,0,0,"5550100",129`)
		// Answer only once the driver has taken in the end.
		for deadline := time.Now().Add(time.Second); time.Now().Before(deadline); time.Sleep(time.Millisecond) {
			d.mu.Lock()
			ending := d.call == nil || d.call.ending
			d.mu.Unlock()
			if ending {
				break
			}
		}
		return []string{"OK"}
	}
	fake.mu.Unlock()
	start := len(fake.commands())

	if err := d.Answer(context.Background()); !errors.Is(err, modem.ErrNoCall) {
		t.Errorf("Answer = %v, want ErrNoCall", err)
	}
	ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	if ended.WasActive || ended.Reason != modem.EndRemote {
		t.Errorf("ended = %+v", ended)
	}
	deadline := time.Now().Add(2 * time.Second)
	for {
		fake.mu.Lock()
		pcmv := fake.pcmv
		fake.mu.Unlock()
		d.mu.Lock()
		audioEnd := d.audioEnd
		d.mu.Unlock()
		if pcmv == "0" && !audioEnd.IsZero() {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("after the call: module PCM %q, audioEnd set %v; commands %q", pcmv, !audioEnd.IsZero(), fake.commands()[start:])
		}
		time.Sleep(5 * time.Millisecond)
	}
	if fake.pcm == nil || !fake.pcm.isClosed() {
		t.Error("PCM port left open")
	}
	if fake.count("ATA") != 0 {
		t.Error("ATA sent for a call that had ended")
	}
}

func TestDialRejected(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	fake.mu.Lock()
	fake.dialErr = "+CME ERROR: operation not allowed"
	fake.mu.Unlock()
	err := d.Dial(context.Background(), "+8613800138000")
	var ce *CommandError
	if !errors.As(err, &ce) {
		t.Fatalf("Dial error = %v", err)
	}
	if strings.Contains(err.Error(), "13800138000") {
		t.Errorf("error leaks the number: %v", err)
	}
	if d.Status().InCall {
		t.Error("call slot still taken")
	}
	if fake.pcm == nil || !fake.pcm.isClosed() {
		t.Error("PCM port left open")
	}
	for _, bad := range []string{"", "10086;ATH", "+86 138", "1\r2"} {
		if err := d.Dial(context.Background(), bad); err == nil || errors.Is(err, modem.ErrBusy) {
			t.Errorf("Dial(%q) = %v", bad, err)
		}
	}
}

func TestDTMFQuotedFallback(t *testing.T) {
	fake := newFakeModule(t)
	fake.vtsQuote = true
	d := testDriver(t, fake)
	w := watch(d)
	if err := d.SendDTMF(context.Background(), "1"); !errors.Is(err, modem.ErrNoCall) {
		t.Errorf("DTMF with no call: %v", err)
	}
	if err := d.Dial(context.Background(), "10086"); err != nil {
		t.Fatal(err)
	}
	fake.setCalls(fakeCall{id: 3, dir: 0, stat: 0, number: "10086"})
	fake.urc(`+QIND: "ccinfo",3,0,0,0,0,"10086",129`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallActive }, time.Second)
	if err := d.SendDTMF(context.Background(), "12*"); err != nil {
		t.Fatal(err)
	}
	if err := d.SendDTMF(context.Background(), "x"); err == nil {
		t.Error("invalid digit accepted")
	}
	fake.mu.Lock()
	vts := append([]string(nil), fake.vts...)
	fake.mu.Unlock()
	if !slices.Equal(vts, []string{"1", "2", "*"}) {
		t.Errorf("digits sent = %q", vts)
	}
	// The unquoted form is tried once, then the quoted one is remembered.
	if n := fake.count("AT+VTS=1"); n != 1 {
		t.Errorf("unquoted attempts = %d", n)
	}
	if fake.count("AT+VTS=2") != 0 {
		t.Error("unquoted form retried after learning")
	}
}

func storePDU(t *testing.T, fake *fakeModule, store string, idx int, b []byte) {
	t.Helper()
	fake.mu.Lock()
	fake.stores[store][idx] = b
	fake.mu.Unlock()
}

func TestSMSScanOutOfOrderAndDelete(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	text := strings.Repeat("长短信测试，", 15) // 90 characters: two UCS2 parts
	pdus, err := pdu.EncodeDeliver(pdu.DeliverParams{SMSC: "+8613800100500", From: "+8613800138000", Text: text,
		Time: time.Date(2026, 12, 21, 10, 0, 0, 0, time.FixedZone("", 8*3600)), Ref: 9})
	if err != nil || len(pdus) != 2 {
		t.Fatalf("encode: %v, %d parts", err, len(pdus))
	}
	// Part 2 arrives first and lands in the lower slot (measured behaviour).
	storePDU(t, fake, "ME", 0, pdus[1])
	fake.urc(`+CMTI: "ME",0`)
	w.waitSMS(t, func(p []modem.SMSPart) bool { return len(p) == 1 }, time.Second)
	storePDU(t, fake, "ME", 1, pdus[0])
	short, _ := pdu.EncodeDeliver(pdu.DeliverParams{From: "10086", Text: "hi", Time: time.Now()})
	storePDU(t, fake, "SM", 4, short[0])
	fake.urc(`+CMTI: "ME",1`)
	parts := w.waitSMS(t, func(p []modem.SMSPart) bool { return len(p) == 3 }, time.Second)

	var msgs []*pdu.Message
	var sm *modem.SMSPart
	for i, p := range parts {
		m, err := pdu.Decode(p.PDU)
		if err != nil {
			t.Fatal(err)
		}
		if p.Store == "SM" {
			sm = &parts[i]
			continue
		}
		msgs = append(msgs, m)
	}
	if sm == nil || sm.Index != 4 {
		t.Errorf("SIM storage part missing: %+v", parts)
	}
	sort.Slice(msgs, func(i, j int) bool { return msgs[i].Concat.Seq < msgs[j].Concat.Seq })
	if got := pdu.JoinText(msgs); got != text {
		t.Errorf("reassembled %q", got)
	}
	// Another scan (kicked by the second +CMTI) may still be on the SIM
	// storage when the third part is reported: what must hold is that
	// <mem1> comes back to ME once scanning settles.
	deadline := time.Now().Add(time.Second)
	for {
		fake.mu.Lock()
		mem1 := fake.mem1
		fake.mu.Unlock()
		if mem1 == "ME" {
			break
		}
		if time.Now().After(deadline) {
			t.Errorf("<mem1> left on %s after the scan", mem1)
			break
		}
		time.Sleep(2 * time.Millisecond)
	}

	for _, p := range parts {
		if err := d.DeleteSMS(context.Background(), p); err != nil {
			t.Fatal(err)
		}
	}
	if err := d.DeleteSMS(context.Background(), parts[0]); err != nil {
		t.Errorf("deleting an empty slot: %v", err)
	}
	if err := d.DeleteSMS(context.Background(), modem.SMSPart{Store: `ME";AT`, Index: 0, PDU: parts[0].PDU}); err == nil {
		t.Error("bad store accepted")
	}
	fake.mu.Lock()
	left := len(fake.stores["ME"]) + len(fake.stores["SM"])
	mem1 := fake.mem1
	fake.mu.Unlock()
	if left != 0 || mem1 != "ME" {
		t.Errorf("%d parts left, mem1 %s", left, mem1)
	}
	got, err := d.ListSMS(context.Background())
	if err != nil || len(got) != 0 {
		t.Errorf("ListSMS after delete = %v, %v", got, err)
	}
}

// A stale listing names a slot that has been emptied and refilled with the
// next message since: deleting the listed part must not erase the new one.
func TestDeleteSMSLeavesRefilledSlot(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	ctx := context.Background()
	at := time.Date(2026, 12, 21, 10, 0, 0, 0, time.UTC)
	first, err := pdu.EncodeDeliver(pdu.DeliverParams{From: "5550100", Text: "first", Time: at})
	if err != nil {
		t.Fatal(err)
	}
	second, err := pdu.EncodeDeliver(pdu.DeliverParams{From: "5550100", Text: "second", Time: at})
	if err != nil {
		t.Fatal(err)
	}
	listed := modem.SMSPart{Store: "SM", Index: 0, PDU: first[0]}
	storePDU(t, fake, "SM", 0, first[0])
	if err := d.DeleteSMS(ctx, listed); err != nil {
		t.Fatal(err)
	}
	// The module fills the freed slot with the next message; then the same
	// part comes round again from a listing made before the delete.
	storePDU(t, fake, "SM", 0, second[0])
	start := len(fake.commands())
	if err := d.DeleteSMS(ctx, listed); err != nil {
		t.Fatalf("stale delete: %v", err)
	}
	fake.mu.Lock()
	held, ok := fake.stores["SM"][0]
	mem1 := fake.mem1
	fake.mu.Unlock()
	if !ok || !slices.Equal(held, second[0]) {
		t.Errorf("the new message was deleted by a stale listing; commands %q", fake.commands()[start:])
	}
	if indexOf(fake.commands(), start, "AT+CMGD=") >= 0 {
		t.Errorf("AT+CMGD sent for a slot holding another message: %q", fake.commands()[start:])
	}
	if mem1 != "ME" {
		t.Errorf("<mem1> left on %s", mem1)
	}
	// The new part itself is deleted normally.
	if err := d.DeleteSMS(ctx, modem.SMSPart{Store: "SM", Index: 0, PDU: second[0]}); err != nil {
		t.Fatal(err)
	}
	fake.mu.Lock()
	left := len(fake.stores["SM"])
	fake.mu.Unlock()
	if left != 0 {
		t.Errorf("%d parts left in SM", left)
	}
	// DeleteSlot (manual maintenance) empties a slot whatever it holds.
	storePDU(t, fake, "ME", 3, first[0])
	if err := d.DeleteSlot(ctx, "ME", 3); err != nil {
		t.Fatal(err)
	}
	if err := d.DeleteSlot(ctx, "ME", 3); err != nil {
		t.Errorf("DeleteSlot on an empty slot: %v", err)
	}
}

func TestSendSMSMultiPart(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	text := strings.Repeat("这是一条很长的中文短信。", 12) // 144 characters: three parts
	if err := d.SendSMS(context.Background(), "+8613800138000", text); err != nil {
		t.Fatal(err)
	}
	fake.mu.Lock()
	sent := append([][]byte(nil), fake.sent...)
	fake.mu.Unlock()
	if len(sent) != 3 {
		t.Fatalf("%d parts sent", len(sent))
	}
	var msgs []*pdu.Message
	cmgs := []string{}
	for _, c := range fake.commands() {
		if strings.HasPrefix(c, "AT+CMGS=") {
			cmgs = append(cmgs, c)
		}
	}
	for i, b := range sent {
		m, err := pdu.Decode(b)
		if err != nil {
			t.Fatal(err)
		}
		if m.Address != "+8613800138000" || m.Concat == nil || m.Concat.Seq != i+1 || m.Concat.Total != 3 {
			t.Errorf("part %d: %+v", i, m)
		}
		if want := "AT+CMGS=" + strconv.Itoa(len(b)-1); cmgs[i] != want {
			t.Errorf("part %d: %s, want %s", i, cmgs[i], want)
		}
		msgs = append(msgs, m)
	}
	if pdu.JoinText(msgs) != text {
		t.Error("sent text does not reassemble")
	}

	// Part 2 of the next message fails: part 3 must not be sent.
	fake.mu.Lock()
	fake.cmgsFail[5] = "+CMS ERROR: 500"
	fake.mu.Unlock()
	err := d.SendSMS(context.Background(), "+8613800138000", text)
	if err == nil || !strings.Contains(err.Error(), "part 2 of 3") {
		t.Fatalf("error = %v", err)
	}
	if strings.Contains(err.Error(), "13800138000") || strings.Contains(err.Error(), "中文") {
		t.Errorf("error leaks number or text: %v", err)
	}
	fake.mu.Lock()
	n := fake.cmgsN
	fake.mu.Unlock()
	if n != 5 {
		t.Errorf("%d CMGS submissions, want 5 (part 3 skipped)", n)
	}
	if err := d.SendSMS(context.Background(), "not a number", "x"); err == nil {
		t.Error("bad recipient accepted")
	}
}

// A URC in the middle of an AT+CMGL response must reach the URC handler
// and leave the listing intact.
func TestURCInsideResponse(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	msg, _ := pdu.EncodeDeliver(pdu.DeliverParams{From: "10086", Text: "hello", Time: time.Now()})
	hexPDU := hexString(msg[0])
	fake.mu.Lock()
	fake.override["AT+CMGL=4"] = func(string) []string {
		fake.mu.Lock()
		store := fake.mem1
		fake.mu.Unlock()
		if store != "ME" {
			return []string{"OK"}
		}
		return []string{
			"+CMGL: 2,0,,20",
			`+QIND: "ccinfo",1,1,4,0,0,"+8613800138000",145`,
			hexPDU,
			"RING",
			"OK",
		}
	}
	fake.mu.Unlock()
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: "+8613800138000"})
	parts, err := d.ListSMS(context.Background())
	if err != nil || len(parts) != 1 || parts[0].Index != 2 || hexString(parts[0].PDU) != hexString(msg[0]) {
		t.Fatalf("ListSMS = %+v, %v", parts, err)
	}
	ring, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)
	if ring.Number != "+8613800138000" {
		t.Errorf("ringing = %+v", ring)
	}
}

func hexString(b []byte) string { return strings.ToUpper(hex.EncodeToString(b)) }

func TestPortLossDuringCallAndReconnect(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	if err := d.Dial(context.Background(), "10086"); err != nil {
		t.Fatal(err)
	}
	fake.setCalls(fakeCall{id: 3, dir: 0, stat: 0, number: "10086"})
	fake.urc(`+QIND: "ccinfo",3,0,0,0,0,"10086",129`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallActive }, time.Second)

	fake.unplug()
	ended, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	if ended.Reason != modem.EndModemLost {
		t.Errorf("ended = %+v", ended)
	}
	waitStatus(t, d, func(s modem.Status) bool { return !s.Online && !s.InCall }, time.Second)
	if _, err := d.ReadAudio(context.Background()); !errors.Is(err, modem.ErrNoCall) {
		t.Errorf("ReadAudio after loss: %v", err)
	}
	if err := d.Dial(context.Background(), "10086"); !errors.Is(err, modem.ErrOffline) {
		t.Errorf("Dial while unplugged: %v", err)
	}
	time.Sleep(150 * time.Millisecond) // a few failed reopen attempts
	fake.replug()
	waitStatus(t, d, func(s modem.Status) bool { return s.Online }, 3*time.Second)
	if n := fake.count("ATE0"); n < 2 {
		t.Errorf("not re-initialised after reconnect: %d ATE0", n)
	}
	fake.mu.Lock()
	opens := fake.atOpens
	fake.mu.Unlock()
	if opens != 2 {
		t.Errorf("AT port opened %d times", opens)
	}
	if err := d.Dial(context.Background(), "10086"); err != nil {
		t.Errorf("Dial after reconnect: %v", err)
	}
}

// A call cut off by losing the port still counts for the gap before the
// next call's audio: the module may have survived and only the port gone.
func TestPortLossArmsCallGap(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	if err := d.Dial(context.Background(), "5550100"); err != nil {
		t.Fatal(err)
	}
	fake.setCalls(fakeCall{id: 3, dir: 0, stat: 0, number: "5550100"})
	fake.urc(`+QIND: "ccinfo",3,0,0,0,0,"5550100",129`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallActive }, time.Second)
	before := time.Now()
	fake.unplug()
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	waitStatus(t, d, func(s modem.Status) bool { return !s.InCall }, time.Second)
	d.mu.Lock()
	audioEnd := d.audioEnd
	d.mu.Unlock()
	if audioEnd.Before(before) {
		t.Errorf("call gap not armed by the lost call: audioEnd %v", audioEnd)
	}
}

// Answer must not wait behind a whole SMS scan: the scan yields between
// commands and the rest of it waits until the call settles.
func TestAnswerPreemptsScan(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	fake.mu.Lock()
	fake.delays["AT+CMGL=4"] = 300 * time.Millisecond
	fake.mu.Unlock()
	start := len(fake.commands())
	fake.urc(`+CMTI: "ME",0`)
	scanAt := fake.waitCmd(t, start, "AT+CMGL=4", time.Second) // listing SM, slowly

	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: "+8613800138000"})
	fake.urc(`+CLIP: "+8613800138000",145,,,,0`)
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, time.Second)
	t0 := time.Now()
	if err := d.Answer(context.Background()); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(t0); took > 600*time.Millisecond {
		t.Errorf("Answer took %v behind the scan", took)
	}
	cmds := fake.commands()
	ata := indexOf(cmds, scanAt, "ATA")
	if next := indexOf(cmds, scanAt+1, "AT+CMGL=4"); next >= 0 && next < ata {
		t.Errorf("scan continued before ATA: %q", cmds[scanAt:])
	}
	// The owed scan runs once the call is active.
	fake.waitCmd(t, ata, "AT+CMGL=4", 2*time.Second)
}

func TestHangupNoCall(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	if err := d.Hangup(context.Background()); err != nil {
		t.Errorf("Hangup with no call: %v", err)
	}
	if fake.count("AT+CHUP") != 0 {
		t.Error("AT+CHUP sent with no call")
	}
	d.WriteAudio(modem.Frame{}) // dropped, must not panic
}

func TestOrphanCallHungUpOnConnect(t *testing.T) {
	fake := newFakeModule(t)
	fake.calls = []fakeCall{{id: 2, dir: 0, stat: 0, number: "10086"}}
	d := testDriver(t, fake)
	fake.waitCmd(t, 0, "AT+CHUP", time.Second)
	if d.Status().InCall {
		t.Error("orphan call adopted")
	}
	// The hung-up call counts for the gap before the next call's audio.
	for deadline := time.Now().Add(time.Second); ; time.Sleep(5 * time.Millisecond) {
		d.mu.Lock()
		armed := !d.audioEnd.IsZero()
		d.mu.Unlock()
		if armed {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("call gap not armed after hanging up the orphan call")
		}
	}
}

func TestCloseEndsCall(t *testing.T) {
	fake := newFakeModule(t)
	d := testDriver(t, fake)
	w := watch(d)
	if err := d.Dial(context.Background(), "10086"); err != nil {
		t.Fatal(err)
	}
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallDialing }, time.Second)
	d.Close()
	if fake.pcm == nil || !fake.pcm.isClosed() || !fake.at.isClosed() {
		t.Error("ports left open after Close")
	}
	closed := make(chan struct{})
	go func() {
		for range d.Events() {
		}
		close(closed)
	}()
	select {
	case <-closed:
	case <-time.After(time.Second):
		t.Error("Events not closed after Close")
	}
	_ = w
}

// A call that follows another too closely is held back until the gap has
// passed, and a hang-up during the wait cancels it without touching audio.
func TestCallGapHoldsNextCall(t *testing.T) {
	fake := newFakeModule(t)
	const gap = 400 * time.Millisecond
	d := New(Config{
		Ports: fake, PollInterval: time.Hour, CallPollFast: 20 * time.Millisecond, CallPollSlow: 50 * time.Millisecond,
		ReconnectMin: 20 * time.Millisecond, ReconnectMax: 100 * time.Millisecond, CallGap: gap,
	})
	t.Cleanup(func() { d.Close() })
	waitStatus(t, d, func(s modem.Status) bool { return s.Online && s.IMSRegistered }, 3*time.Second)
	w := watch(d)

	// First call: no previous call, so no wait.
	t0 := time.Now()
	if err := d.Dial(context.Background(), "10086"); err != nil {
		t.Fatal(err)
	}
	if took := time.Since(t0); took > gap/2 {
		t.Errorf("first Dial took %v, want no gap", took)
	}
	if err := d.Hangup(context.Background()); err != nil {
		t.Fatal(err)
	}
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	ended := time.Now()

	// Second call straight away: Dial returns only after the gap.
	start := len(fake.commands())
	if err := d.Dial(context.Background(), "10086"); err != nil {
		t.Fatal(err)
	}
	if since := time.Since(ended); since < gap-50*time.Millisecond {
		t.Errorf("second call's audio started %v after the first ended, want at least %v", since, gap)
	}
	if indexOf(fake.commands(), start, "AT+QPCMV=1,0") < 0 {
		t.Error("second call never opened audio")
	}
	if err := d.Hangup(context.Background()); err != nil {
		t.Fatal(err)
	}
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)

	// Third call, hung up while it is being held: nothing is dialled.
	start = len(fake.commands())
	errc := make(chan error, 1)
	go func() { errc <- d.Dial(context.Background(), "10086") }()
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallDialing }, time.Second)
	if err := d.Hangup(context.Background()); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-errc:
		if err == nil {
			t.Error("Dial succeeded although the call was hung up during the gap")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Dial did not return after hang-up")
	}
	if i := indexOf(fake.commands(), start, "ATD"); i >= 0 {
		t.Errorf("held call was dialled anyway: %q", fake.commands()[start:])
	}
}
