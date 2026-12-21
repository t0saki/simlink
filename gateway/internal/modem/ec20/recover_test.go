package ec20

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"simlink/gateway/internal/modem"
)

// driverWith starts a driver on fake like testDriver, with cfg changed by
// adjust, and waits until it is online.
func driverWith(t *testing.T, fake *fakeModule, adjust func(*Config)) *Driver {
	t.Helper()
	cfg := Config{
		Ports:        fake,
		Logger:       slog.New(slog.NewTextHandler(testWriter{t}, &slog.HandlerOptions{Level: slog.LevelDebug})),
		PollInterval: time.Hour,
		CallPollFast: 20 * time.Millisecond,
		CallPollSlow: 50 * time.Millisecond,
		ReconnectMin: 20 * time.Millisecond,
		ReconnectMax: 100 * time.Millisecond,
		CallGap:      -1,
	}
	adjust(&cfg)
	d := New(cfg)
	t.Cleanup(func() { d.Close() })
	waitStatus(t, d, func(s modem.Status) bool { return s.Online && s.IMSRegistered }, 5*time.Second)
	return d
}

// quiet waits until the driver has sent nothing for a while.
func quiet(t *testing.T, fake *fakeModule) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	n := -1
	for time.Now().Before(deadline) {
		if m := len(fake.commands()); m != n {
			n = m
			time.Sleep(150 * time.Millisecond)
			continue
		}
		return
	}
	t.Fatal("driver never went quiet")
}

// After RDY the module's <mem1> is unknown: the next command on a storage
// selects it again instead of trusting the cached one.
func TestRDYForgetsSelectedStorage(t *testing.T) {
	e, sp, _ := startEngine(t, func(cmd string, p *fakePort) { lines(p, "OK") })
	ctx := context.Background()
	if _, err := e.Do(ctx, request{cmd: "AT+CMGL=4", store: "SM"}); err != nil {
		t.Fatal(err)
	}
	lines(sp.fakePort, "RDY")
	time.Sleep(50 * time.Millisecond)
	if _, err := e.Do(ctx, request{cmd: "AT+CMGL=4", store: "SM"}); err != nil {
		t.Fatal(err)
	}
	sp.mu.Lock()
	defer sp.mu.Unlock()
	n := 0
	for _, w := range sp.written {
		if strings.HasPrefix(w, `AT+CPMS="SM"`) {
			n++
		}
	}
	if n != 2 {
		t.Errorf("storage selected %d times; written %q", n, sp.written)
	}
}

// A previous process died while the module sat at the "> " prompt of an
// AT+CMGS: the module takes every command as message text. Opening the
// port must leave that mode with ESC, never with Ctrl-Z (which would send
// whatever it swallowed as an SMS), and come online.
func TestOpenLeavesStuckTextMode(t *testing.T) {
	fake := newFakeModule(t)
	fake.textMode = true
	testDriver(t, fake)
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if fake.ctrlZs != 0 || fake.cmgsN != 0 || len(fake.sent) != 0 {
		t.Errorf("text mode ended with Ctrl-Z: %d Ctrl-Z, %d submissions", fake.ctrlZs, fake.cmgsN)
	}
	if fake.escs != 1 || fake.textMode {
		t.Errorf("escs = %d, text mode %v", fake.escs, fake.textMode)
	}
	if fake.swallowed != "" {
		t.Errorf("commands swallowed as text before the ESC: %q", fake.swallowed)
	}
	if fake.atOpens != 1 {
		t.Errorf("port opened %d times", fake.atOpens)
	}
}

// Whatever the module makes of an ESC in command mode (ignored, or a line
// it answers with ERROR), the session comes up and replies stay aligned.
func TestOpenESCInCommandMode(t *testing.T) {
	for _, garbage := range []bool{false, true} {
		fake := newFakeModule(t)
		fake.escGarbage = garbage
		d := testDriver(t, fake)
		if st := d.Status(); st.Operator != "EXAMPLE MOBILE" || st.SignalBars != 4 {
			t.Errorf("garbage=%v: status %+v", garbage, st)
		}
		fake.mu.Lock()
		opens := fake.atOpens
		fake.mu.Unlock()
		if opens != 1 {
			t.Errorf("garbage=%v: port opened %d times", garbage, opens)
		}
	}
}

// The module enters text mode while the session runs (a prompt that came
// after its timeout). The resync after the next timeout sends ESC and the
// session carries on without reopening the port.
func TestResyncLeavesTextMode(t *testing.T) {
	fake := newFakeModule(t)
	d := driverWith(t, fake, func(c *Config) { c.CommandTimeout = 200 * time.Millisecond })
	s, err := d.current()
	if err != nil {
		t.Fatal(err)
	}
	quiet(t, fake) // the scan after the first poll is done
	fake.mu.Lock()
	fake.textMode = true
	fake.mu.Unlock()
	ctx := context.Background()
	if _, err := s.do(ctx, "AT+CSQ", prioNormal); !errors.Is(err, ErrTimeout) {
		t.Fatalf("swallowed command: %v", err)
	}
	lines, err := s.do(ctx, "AT+CSQ", prioNormal)
	if err != nil || len(lines) != 1 || lines[0] != "+CSQ: 23,99" {
		t.Fatalf("after resync: %q %v", lines, err)
	}
	fake.mu.Lock()
	defer fake.mu.Unlock()
	if fake.ctrlZs != 0 || fake.escs != 1 || fake.atOpens != 1 {
		t.Errorf("ctrlZ %d, escs %d, opens %d", fake.ctrlZs, fake.escs, fake.atOpens)
	}
}

// A two-line +CMT that arrives during a resync must not leave the engine
// expecting its PDU line afterwards, where it would eat the next reply.
func TestResyncPassesTwoLineCMT(t *testing.T) {
	e, _, sink := startEngine(t, func(cmd string, p *fakePort) {
		switch cmd {
		case "AT+CMEE?":
			lines(p, "+CMT: ,24", "0011000B916407281553F80000AA0AE8329BFD4697D9EC37", "+CMEE: 2", "OK")
		case "AT+CSQ":
			lines(p, "+CSQ: 9,99", "OK")
		}
	})
	ctx := context.Background()
	if _, err := e.Do(ctx, request{cmd: "AT+SLOW", timeout: 30 * time.Millisecond}); !errors.Is(err, ErrTimeout) {
		t.Fatalf("expected timeout, got %v", err)
	}
	got, err := e.Do(ctx, request{cmd: "AT+CSQ"})
	if err != nil || len(got) != 1 || got[0] != "+CSQ: 9,99" {
		t.Errorf("AT+CSQ = %q, %v", got, err)
	}
	if u := sink.list(); len(u) != 2 || !strings.HasPrefix(u[0], "+CMT:") {
		t.Errorf("URCs = %q", u)
	}
}

// URCs not confirmed on the AT port: the session still comes up, and an
// incoming call that produces no URC at all is found by polling AT+CLCC.
// Once a later status poll confirms the setting, the polling stops.
func TestURCPortUnconfirmedPollsForCalls(t *testing.T) {
	fake := newFakeModule(t)
	fake.urcSetFail = true
	d := driverWith(t, fake, func(c *Config) { c.CallPollIdle = 20 * time.Millisecond })
	w := watch(d)
	fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: "+8613800138000"})
	c, _ := w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging }, 2*time.Second)
	if !c.Incoming || c.Number != "+8613800138000" {
		t.Errorf("call %+v", c)
	}
	// The caller gives up: the call goes away and is reported as ended.
	fake.setCalls()
	w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded }, 2*time.Second)
	waitStatus(t, d, func(s modem.Status) bool { return !s.InCall }, time.Second)
	// The idle poll goes on after the call.
	before := fake.count("AT+CLCC")
	time.Sleep(200 * time.Millisecond)
	if fake.count("AT+CLCC") == before {
		t.Fatal("idle AT+CLCC poll stopped after the call")
	}

	// The setting takes on the next status poll.
	fake.mu.Lock()
	fake.urcSetFail = false
	fake.mu.Unlock()
	s, err := d.current()
	if err != nil {
		t.Fatal(err)
	}
	s.kickPoll()
	deadline := time.Now().Add(2 * time.Second)
	for s.urcBlind.Load() {
		if time.Now().After(deadline) {
			t.Fatal("URC port never confirmed")
		}
		time.Sleep(5 * time.Millisecond)
	}
	time.Sleep(100 * time.Millisecond) // a poll already queued may still run
	before = fake.count("AT+CLCC")
	time.Sleep(300 * time.Millisecond)
	if n := fake.count("AT+CLCC") - before; n != 0 {
		t.Errorf("%d AT+CLCC polls after the URC port was confirmed", n)
	}
}

// URCs not confirmed and none arriving: every incoming call is found by the
// idle AT+CLCC poll, not only the first one after start.
func TestURCPortUnconfirmedTwoCallsInARow(t *testing.T) {
	fake := newFakeModule(t)
	fake.urcSetFail = true
	d := driverWith(t, fake, func(c *Config) { c.CallPollIdle = 20 * time.Millisecond })
	w := watch(d)
	for _, number := range []string{"+8613800138000", "5550123"} {
		fake.setCalls(fakeCall{id: 1, dir: 1, stat: 4, number: number})
		w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallRinging && c.Number == number }, 2*time.Second)
		fake.setCalls()
		w.waitCall(t, func(c modem.Call) bool { return c.State == modem.CallEnded && c.Number == number }, 2*time.Second)
		waitStatus(t, d, func(s modem.Status) bool { return !s.InCall }, time.Second)
	}
}

// countExact counts the commands equal to cmd.
func countExact(fake *fakeModule, cmd string) int {
	n := 0
	for _, c := range fake.commands() {
		if c == cmd {
			n++
		}
	}
	return n
}

// statusPoll runs one status poll and waits until it has passed the URC
// port check (its AT+CPIN? comes after).
func statusPoll(t *testing.T, fake *fakeModule, s *session) {
	t.Helper()
	start := len(fake.commands())
	s.kickPoll()
	fake.waitCmd(t, start, "AT+CPIN?", 2*time.Second)
}

// blindSession starts a driver whose URC port stays unconfirmed, without
// the idle AT+CLCC poll in the way, and waits for the start-up to settle.
func blindSession(t *testing.T, fake *fakeModule) *session {
	t.Helper()
	d := driverWith(t, fake, func(c *Config) { c.CallPollIdle = time.Hour })
	s, err := d.current()
	if err != nil {
		t.Fatal(err)
	}
	quiet(t, fake)
	if !s.urcBlind.Load() {
		t.Fatal("URC port taken as confirmed")
	}
	return s
}

// An unconfirmed URC port is only read back by the status poll; an answer
// that does not clearly name another port never makes it set the port
// again (the setting may be written to non-volatile memory each time).
func TestURCPortUnreadableNoMoreSets(t *testing.T) {
	for _, tc := range []struct {
		name  string
		query []string
	}{
		{"query fails", []string{"ERROR"}},
		{"no answer line", []string{"OK"}},
		{"no value", []string{`+QURCCFG: "urcport"`, "OK"}},
		{"unquoted value", []string{`+QURCCFG: "urcport",1`, "OK"}},
		{"extra field", []string{`+QURCCFG: "urcport","uart1",0`, "OK"}},
		{"other prefix", []string{`+QURCCFG: "urcports","uart1"`, "OK"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fake := newFakeModule(t)
			fake.urcQuery = tc.query
			s := blindSession(t, fake)
			if n := countExact(fake, urcPortSet); n != urcPortAttempts {
				t.Errorf("%d sets at start, want %d", n, urcPortAttempts)
			}
			queries := countExact(fake, urcPortQuery)
			for range 5 {
				statusPoll(t, fake, s)
			}
			if n := countExact(fake, urcPortSet); n != urcPortAttempts {
				t.Errorf("%d sets after the status polls, want %d (start-up only)", n, urcPortAttempts)
			}
			if n := countExact(fake, urcPortQuery) - queries; n < 5 {
				t.Errorf("%d read-backs in 5 status polls", n)
			}
			if !s.urcBlind.Load() {
				t.Error("URC port taken as confirmed")
			}
		})
	}
}

// A read-back that names another port is set again, a bounded number of
// times per session; a later read-back of usbat still clears the blind
// state.
func TestURCPortOtherPortBoundedResets(t *testing.T) {
	fake := newFakeModule(t)
	fake.urcSetFail = true
	s := blindSession(t, fake)
	for range urcPortResets + 3 {
		statusPoll(t, fake, s)
	}
	if n := countExact(fake, urcPortSet); n != urcPortAttempts+urcPortResets {
		t.Errorf("%d sets, want %d", n, urcPortAttempts+urcPortResets)
	}
	if !s.urcBlind.Load() {
		t.Fatal("URC port taken as confirmed")
	}
	// The module has the setting after all (late, or set by hand).
	fake.mu.Lock()
	fake.urcPort = "usbat"
	fake.mu.Unlock()
	statusPoll(t, fake, s)
	if s.urcBlind.Load() {
		t.Error("usbat read back, still blind")
	}
	if n := countExact(fake, urcPortSet); n != urcPortAttempts+urcPortResets {
		t.Errorf("%d sets, want %d", n, urcPortAttempts+urcPortResets)
	}
}

func TestParseURCPort(t *testing.T) {
	for _, tc := range []struct {
		lines []string
		port  string
		ok    bool
	}{
		{[]string{`+QURCCFG: "urcport","uart1"`, "OK"}, "uart1", true},
		{[]string{`+QURCCFG: "urcport","USBAT"`}, "usbat", true},
		{[]string{`+QURCCFG: "urcport", "usbmodem" `}, "usbmodem", true},
		{[]string{`+QURCCFG: "urcport",uart1`}, "", false},
		{[]string{`+QURCCFG: "urcport",""`}, "", false},
		{[]string{`+QURCCFG: "urcport","uart 1"`}, "", false},
		{[]string{`+QURCCFG: "urcport","uart1","usbat"`}, "", false},
		{[]string{`+QURCCFG: "urcport","uart1"`, `+QURCCFG: "urcport","usbat"`}, "", false},
		{[]string{"OK"}, "", false},
		{nil, "", false},
	} {
		port, ok := parseURCPort(tc.lines)
		if port != tc.port || ok != tc.ok {
			t.Errorf("%q: %q %v", tc.lines, port, ok)
		}
	}
}

// With the URC port confirmed there is no AT+CLCC polling while idle.
func TestURCPortConfirmedNoIdlePoll(t *testing.T) {
	fake := newFakeModule(t)
	driverWith(t, fake, func(c *Config) { c.CallPollIdle = 20 * time.Millisecond })
	fake.mu.Lock()
	port := fake.urcPort
	fake.mu.Unlock()
	if port != "usbat" || fake.count(`AT+QURCCFG="urcport"`) != 2 {
		t.Fatalf("urcport %q; commands %q", port, fake.commands())
	}
	before := fake.count("AT+CLCC")
	time.Sleep(300 * time.Millisecond)
	if n := fake.count("AT+CLCC") - before; n != 0 {
		t.Errorf("%d idle AT+CLCC polls", n)
	}
}

func TestURCPortAnswer(t *testing.T) {
	for _, tc := range []struct {
		lines []string
		want  bool
	}{
		{[]string{`+QURCCFG: "urcport","usbat"`}, true},
		{[]string{`+QURCCFG: "urcport","USBAT"`}, true},
		{[]string{`+QURCCFG: "urcport","uart1"`}, false},
		{[]string{`+QURCCFG: "urcport","usbmodem"`}, false},
		{nil, false},
	} {
		if got := urcPortUSB(tc.lines); got != tc.want {
			t.Errorf("%q: %v", tc.lines, got)
		}
	}
}

// A part whose PDU and Ctrl-Z went out but whose result never came may
// have been sent. The timeout after Ctrl-Z is set short here; the driver
// uses timeoutSend.
func TestEngineTimeoutAfterSubmit(t *testing.T) {
	e, _, _ := startEngine(t, func(cmd string, p *fakePort) {
		switch {
		case strings.HasPrefix(cmd, "AT+CMGS="):
			p.feed([]byte("\r\n> "))
		case cmd == "AT+CMEE?":
			lines(p, "+CMEE: 2", "OK")
		}
		// The submitted PDU is never answered.
	})
	var submitted atomic.Bool
	_, err := e.Do(context.Background(), request{cmd: "AT+CMGS=14", payload: []byte("0001000B91"),
		timeout: 50 * time.Millisecond, submitted: &submitted})
	if !errors.Is(err, ErrTimeout) || !submitted.Load() {
		t.Fatalf("err %v, submitted %v", err, submitted.Load())
	}
	if err := sendError(0, 1, true, err); !errors.Is(err, modem.ErrSMSUnconfirmed) {
		t.Errorf("sendError = %v", err)
	}
}

func TestSendErrorOutcomes(t *testing.T) {
	rejected := &CommandError{Command: "AT+CMGS=20", Result: "+CMS ERROR: 500"}
	timeout := fmt.Errorf("%w: AT+CMGS=20", ErrTimeout)
	for _, tc := range []struct {
		name      string
		i         int
		submitted bool
		err       error
		want      error // nil: neither ErrSMSUnconfirmed nor ErrSMSPartlySent
	}{
		{"port lost before Ctrl-Z", 0, false, errPortClosed, modem.ErrOffline},
		{"port lost after Ctrl-Z", 0, true, errPortClosed, modem.ErrSMSUnconfirmed},
		{"timeout after Ctrl-Z", 0, true, timeout, modem.ErrSMSUnconfirmed},
		{"timeout before prompt", 0, false, timeout, nil},
		{"rejected", 0, true, rejected, nil},
		{"part 2 rejected", 1, true, rejected, modem.ErrSMSPartlySent},
		{"part 2 refused before prompt", 1, false, rejected, modem.ErrSMSPartlySent},
		{"part 2 port lost before Ctrl-Z", 1, false, errPortClosed, modem.ErrSMSPartlySent},
		{"part 2 port lost after Ctrl-Z", 1, true, errPortClosed, modem.ErrSMSUnconfirmed},
		{"part 2 caller gave up", 1, true, context.DeadlineExceeded, nil},
	} {
		got := sendError(tc.i, 3, tc.submitted, tc.err)
		unconfirmed, partly := errors.Is(got, modem.ErrSMSUnconfirmed), errors.Is(got, modem.ErrSMSPartlySent)
		switch {
		case tc.want == nil && (unconfirmed || partly):
			t.Errorf("%s: %v", tc.name, got)
		case tc.want != nil && !errors.Is(got, tc.want):
			t.Errorf("%s: %v, want %v", tc.name, got, tc.want)
		case (unconfirmed || partly) && errors.Is(got, modem.ErrOffline):
			t.Errorf("%s: also says offline: %v", tc.name, got)
		}
	}
}

// End to end through the fake module: where a send fails decides what the
// error says, and nothing is ever sent again by the driver.
func TestSendSMSFailureOutcomes(t *testing.T) {
	long := strings.Repeat("这是一条很长的中文短信。", 12) // three parts
	for _, tc := range []struct {
		name  string
		text  string
		cmgs  int    // which AT+CMGS (1-based) misbehaves
		act   string // what it does
		want  error  // nil: neither unconfirmed nor partly sent
		subms int    // PDUs the module received with Ctrl-Z
	}{
		{"port lost before Ctrl-Z", "hi", 1, "unplug-prompt", modem.ErrOffline, 0},
		{"port lost after Ctrl-Z", "hi", 1, "unplug-submit", modem.ErrSMSUnconfirmed, 1},
		{"part 2 rejected", long, 2, "reject", modem.ErrSMSPartlySent, 2},
		{"part 2 port lost before Ctrl-Z", long, 2, "unplug-prompt", modem.ErrSMSPartlySent, 1},
		{"part 2 port lost after Ctrl-Z", long, 2, "unplug-submit", modem.ErrSMSUnconfirmed, 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fake := newFakeModule(t)
			d := testDriver(t, fake)
			fake.mu.Lock()
			fake.cmgsAct = map[int]string{tc.cmgs: tc.act}
			fake.mu.Unlock()
			err := d.SendSMS(context.Background(), "+8613800138000", tc.text)
			if err == nil {
				t.Fatal("send succeeded")
			}
			unconfirmed, partly := errors.Is(err, modem.ErrSMSUnconfirmed), errors.Is(err, modem.ErrSMSPartlySent)
			if !errors.Is(err, tc.want) || (unconfirmed || partly) && errors.Is(err, modem.ErrOffline) {
				t.Errorf("err = %v, want %v", err, tc.want)
			}
			if strings.Contains(err.Error(), "13800138000") || strings.Contains(err.Error(), "中文") {
				t.Errorf("error leaks number or text: %v", err)
			}
			time.Sleep(100 * time.Millisecond)
			fake.mu.Lock()
			defer fake.mu.Unlock()
			if fake.cmgsN != tc.subms || fake.cmgsCmds != tc.cmgs {
				t.Errorf("%d AT+CMGS, %d submissions; want %d, %d (no further part, no resend)",
					fake.cmgsCmds, fake.cmgsN, tc.cmgs, tc.subms)
			}
		})
	}
}
