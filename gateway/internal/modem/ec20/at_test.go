package ec20

import (
	"context"
	"errors"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"
)

// scriptPort answers each command line with a scripted function, so engine
// behaviour can be tested without the full module model.
type scriptPort struct {
	*fakePort
	mu      sync.Mutex
	written []string
}

func newScriptPort(answer func(cmd string, p *fakePort)) *scriptPort {
	sp := &scriptPort{}
	var line []byte
	sp.fakePort = newFakePort(func(b []byte) (int, error) {
		sp.mu.Lock()
		sp.written = append(sp.written, string(b))
		sp.mu.Unlock()
		for _, c := range b {
			if c == '\r' || c == 0x1A || c == 0x1B {
				cmd := string(line)
				line = line[:0]
				if c != '\r' {
					cmd += string(c)
				}
				go answer(cmd, sp.fakePort)
				continue
			}
			line = append(line, c)
		}
		return len(b), nil
	})
	return sp
}

func lines(p *fakePort, ls ...string) {
	var sb strings.Builder
	for _, l := range ls {
		sb.WriteString("\r\n" + l + "\r\n")
	}
	p.feed([]byte(sb.String()))
}

type urcSink struct {
	mu  sync.Mutex
	got []string
}

func (u *urcSink) add(l string) {
	u.mu.Lock()
	u.got = append(u.got, l)
	u.mu.Unlock()
}

func (u *urcSink) list() []string {
	u.mu.Lock()
	defer u.mu.Unlock()
	return append([]string(nil), u.got...)
}

func startEngine(t *testing.T, answer func(cmd string, p *fakePort)) (*engine, *scriptPort, *urcSink) {
	t.Helper()
	sp := newScriptPort(answer)
	sink := &urcSink{}
	e := newEngine(sp, slog.New(slog.DiscardHandler), sink.add)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		e.run(ctx)
		close(done)
	}()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	return e, sp, sink
}

func TestEngineURCVersusResponse(t *testing.T) {
	e, _, sink := startEngine(t, func(cmd string, p *fakePort) {
		switch cmd {
		case "AT+CLIP?":
			lines(p, "+CLIP: 1,1", "OK")
		case "AT+CLIP=1":
			// A call's +CLIP arrives while the set command is in flight.
			lines(p, `+CLIP: "+8613800138000",145,,,,0`, "OK")
		case "AT+CSQ":
			lines(p, "+CSQ: 20,99", `+CMTI: "ME",3`, "RING", "OK")
		case "AT+CPIN?":
			lines(p, "+CPIN: READY", "OK")
		case "AT+CEREG=0":
			lines(p, "+CEREG: 1", "OK") // a URC: set forms have no response line
		}
	})
	ctx := context.Background()
	got, err := e.Do(ctx, request{cmd: "AT+CLIP?"})
	if err != nil || len(got) != 1 || got[0] != "+CLIP: 1,1" {
		t.Errorf("AT+CLIP? = %q, %v", got, err)
	}
	got, err = e.Do(ctx, request{cmd: "AT+CLIP=1"})
	if err != nil || len(got) != 0 {
		t.Errorf("AT+CLIP=1 = %q, %v", got, err)
	}
	got, err = e.Do(ctx, request{cmd: "AT+CSQ"})
	if err != nil || len(got) != 1 || got[0] != "+CSQ: 20,99" {
		t.Errorf("AT+CSQ = %q, %v", got, err)
	}
	got, _ = e.Do(ctx, request{cmd: "AT+CPIN?"})
	if len(got) != 1 {
		t.Errorf("AT+CPIN? = %q", got)
	}
	e.Do(ctx, request{cmd: "AT+CEREG=0"})
	want := []string{`+CLIP: "+8613800138000",145,,,,0`, `+CMTI: "ME",3`, "RING", "+CEREG: 1"}
	if got := sink.list(); strings.Join(got, "|") != strings.Join(want, "|") {
		t.Errorf("URCs = %q, want %q", got, want)
	}
}

func TestEngineIdleURCsAndTwoLineCMT(t *testing.T) {
	e, sp, sink := startEngine(t, func(cmd string, p *fakePort) { lines(p, "OK") })
	lines(sp.fakePort, "+CMT: ,24", "0011000B916407281553F80000AA0AE8329BFD4697D9EC37", "NO CARRIER")
	deadline := time.Now().Add(time.Second)
	for len(sink.list()) < 3 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if got := sink.list(); len(got) != 3 || got[2] != "NO CARRIER" {
		t.Errorf("URCs = %q", got)
	}
	if _, err := e.Do(context.Background(), request{cmd: "AT"}); err != nil {
		t.Error(err)
	}
}

func TestEngineErrorsAndCallResults(t *testing.T) {
	e, _, sink := startEngine(t, func(cmd string, p *fakePort) {
		switch {
		case cmd == "AT+CMGD=9":
			lines(p, "+CMS ERROR: 321")
		case cmd == "AT+FOO":
			lines(p, "ERROR")
		case strings.HasPrefix(cmd, "ATD"):
			lines(p, "BUSY")
		case cmd == "ATE0":
			lines(p, "ATE0", "OK") // echo still on for this one
		}
	})
	ctx := context.Background()
	_, err := e.Do(ctx, request{cmd: "AT+CMGD=9"})
	var ce *CommandError
	if !errors.As(err, &ce) || ce.Result != "+CMS ERROR: 321" {
		t.Errorf("CMGD: %v", err)
	}
	if _, err := e.Do(ctx, request{cmd: "AT+FOO"}); !errors.As(err, &ce) || ce.Result != "ERROR" {
		t.Errorf("FOO: %v", err)
	}
	_, err = e.Do(ctx, request{cmd: "ATD+8613800138000;"})
	if !errors.As(err, &ce) || ce.Result != "BUSY" || strings.Contains(err.Error(), "13800138000") {
		t.Errorf("ATD: %v", err)
	}
	if got := sink.list(); len(got) != 1 || got[0] != "BUSY" {
		t.Errorf("BUSY not passed on as a call event: %q", got)
	}
	if got, err := e.Do(ctx, request{cmd: "ATE0"}); err != nil || len(got) != 0 {
		t.Errorf("echo not skipped: %q %v", got, err)
	}
}

func TestEnginePromptSubmit(t *testing.T) {
	var mu sync.Mutex
	var payload string
	e, _, _ := startEngine(t, func(cmd string, p *fakePort) {
		switch {
		case strings.HasPrefix(cmd, "AT+CMGS="):
			p.feed([]byte("\r\n> "))
		case strings.HasSuffix(cmd, "\x1a"):
			mu.Lock()
			payload = cmd
			mu.Unlock()
			lines(p, "+CMGS: 7", "OK")
		}
	})
	got, err := e.Do(context.Background(), request{cmd: "AT+CMGS=14", payload: []byte("0001000B91")})
	if err != nil || len(got) != 1 || got[0] != "+CMGS: 7" {
		t.Fatalf("CMGS = %q, %v", got, err)
	}
	mu.Lock()
	defer mu.Unlock()
	if payload != "0001000B91\x1a" {
		t.Errorf("payload = %q", payload)
	}
}

func TestEngineTimeoutAndResync(t *testing.T) {
	var mu sync.Mutex
	late := false
	e, _, _ := startEngine(t, func(cmd string, p *fakePort) {
		switch cmd {
		case "AT+SLOW":
			time.Sleep(150 * time.Millisecond)
			lines(p, "+SLOW: late", "OK") // arrives after the timeout
			mu.Lock()
			late = true
			mu.Unlock()
		case "AT+CMEE?":
			lines(p, "+CMEE: 2", "OK")
		case "AT+CSQ":
			lines(p, "+CSQ: 9,99", "OK")
		}
	})
	ctx := context.Background()
	if _, err := e.Do(ctx, request{cmd: "AT+SLOW", timeout: 50 * time.Millisecond}); !errors.Is(err, ErrTimeout) {
		t.Fatalf("expected timeout, got %v", err)
	}
	time.Sleep(200 * time.Millisecond)
	mu.Lock()
	if !late {
		t.Fatal("late reply not sent")
	}
	mu.Unlock()
	// The late "+SLOW: late / OK" must not be taken as AT+CSQ's answer.
	got, err := e.Do(ctx, request{cmd: "AT+CSQ"})
	if err != nil || len(got) != 1 || got[0] != "+CSQ: 9,99" {
		t.Errorf("after resync AT+CSQ = %q, %v", got, err)
	}
}

func TestEnginePortDeathAfterTimeouts(t *testing.T) {
	e, _, _ := startEngine(t, func(cmd string, p *fakePort) {}) // never answers
	ctx := context.Background()
	for i := 0; i < 5; i++ {
		_, err := e.Do(ctx, request{cmd: "AT", timeout: 20 * time.Millisecond})
		if errors.Is(err, errPortClosed) {
			return
		}
	}
	select {
	case <-e.dead:
	case <-time.After(5 * time.Second):
		t.Fatal("engine kept a dead port")
	}
}

func TestEnginePriority(t *testing.T) {
	release := make(chan struct{})
	var mu sync.Mutex
	var order []string
	e, _, _ := startEngine(t, func(cmd string, p *fakePort) {
		mu.Lock()
		order = append(order, cmd)
		mu.Unlock()
		if cmd == "AT+FIRST" {
			<-release
		}
		lines(p, "OK")
	})
	ctx := context.Background()
	var wg sync.WaitGroup
	run := func(cmd string, prio int) {
		wg.Add(1)
		go func() {
			defer wg.Done()
			e.Do(ctx, request{cmd: cmd, prio: prio})
		}()
	}
	run("AT+FIRST", prioScan)
	time.Sleep(30 * time.Millisecond)
	run("AT+SCAN", prioScan)
	run("AT+POLL", prioNormal)
	time.Sleep(10 * time.Millisecond)
	run("ATA", prioCall)
	time.Sleep(30 * time.Millisecond)
	close(release)
	wg.Wait()
	want := "AT+FIRST ATA AT+POLL AT+SCAN"
	if got := strings.Join(order, " "); got != want {
		t.Errorf("order = %s, want %s", got, want)
	}
}

func TestEngineCancelledWhileQueued(t *testing.T) {
	release := make(chan struct{})
	e, sp, _ := startEngine(t, func(cmd string, p *fakePort) {
		if cmd == "AT+BLOCK" {
			<-release
		}
		lines(p, "OK")
	})
	go e.Do(context.Background(), request{cmd: "AT+BLOCK"})
	time.Sleep(20 * time.Millisecond)
	ctx, cancel := context.WithCancel(context.Background())
	errc := make(chan error, 1)
	go func() {
		_, err := e.Do(ctx, request{cmd: "AT+NEVER"})
		errc <- err
	}()
	time.Sleep(20 * time.Millisecond)
	cancel()
	if err := <-errc; !errors.Is(err, context.Canceled) {
		t.Errorf("err = %v", err)
	}
	close(release)
	e.Do(context.Background(), request{cmd: "AT"})
	sp.mu.Lock()
	defer sp.mu.Unlock()
	for _, w := range sp.written {
		if strings.Contains(w, "NEVER") {
			t.Error("cancelled command was sent")
		}
	}
}

func TestEngineStorageSelection(t *testing.T) {
	e, sp, _ := startEngine(t, func(cmd string, p *fakePort) {
		if strings.HasPrefix(cmd, "AT+CPMS=") {
			lines(p, "+CPMS: 0,50,0,255,0,255", "OK")
			return
		}
		lines(p, "OK")
	})
	ctx := context.Background()
	e.Do(ctx, request{cmd: "AT+CMGL=4", store: "SM"})
	e.Do(ctx, request{cmd: "AT+CMGD=1", store: "SM"})
	e.Do(ctx, request{store: "ME"})
	e.Do(ctx, request{store: "ME"})
	sp.mu.Lock()
	got := strings.Join(sp.written, "")
	sp.mu.Unlock()
	want := "AT+CPMS=\"SM\"\rAT+CMGL=4\rAT+CMGD=1\rAT+CPMS=\"ME\"\r"
	if got != want {
		t.Errorf("written %q, want %q", got, want)
	}
}

func TestParsers(t *testing.T) {
	if e, ok := parseCCInfo(`+QIND: "ccinfo",3,0,-1,0,0,"10086",129`); !ok || e.id != 3 || e.stat != -1 || e.number != "10086" {
		t.Errorf("ccinfo = %+v %v", e, ok)
	}
	if _, ok := parseCCInfo(`+QIND: "csq",20,99`); ok {
		t.Error("non-ccinfo QIND parsed")
	}
	tests := []struct {
		line string
		num  string
	}{
		{`+CLIP: "+8613800138000",145,,,,0`, "+8613800138000"},
		{`+CLIP: "",128,,,,1`, ""},
		{`+CLIP: "13800138000",129`, "13800138000"},
	}
	for _, tc := range tests {
		if got, ok := parseCLIP(tc.line); !ok || got != tc.num {
			t.Errorf("parseCLIP(%s) = %q %v", tc.line, got, ok)
		}
	}
	if o, r := parseCOPS([]string{`+COPS: 0,0,"EXAMPLE MOBILE",7`}); o != "EXAMPLE MOBILE" || r != "LTE" {
		t.Errorf("cops = %q %q", o, r)
	}
	if o, _ := parseCOPS([]string{`+COPS: 0`}); o != "" {
		t.Errorf("unregistered cops = %q", o)
	}
	if u, tot, ok := parseCPMS([]string{`+CPMS: "ME",2,255,"ME",2,255,"ME",3,255`}); !ok || u != 3 || tot != 255 {
		t.Errorf("cpms = %d %d %v", u, tot, ok)
	}
	if v, ok := parseQCFGIMS([]string{`+QCFG: "ims",0,1`}); !ok || !v {
		t.Errorf("qcfg ims = %v %v", v, ok)
	}
	if st, ok := parseCEREG([]string{"+CEREG: 0,5"}); !ok || st != 5 {
		t.Errorf("cereg = %d", st)
	}
	if n := parseCNUM([]string{`+CNUM: "","+8613800138000",145`}); n != "+8613800138000" {
		t.Errorf("cnum = %q", n)
	}
	for rssi, bars := range map[int]int{99: -1, 0: 0, 5: 1, 12: 2, 17: 3, 23: 4, 31: 5} {
		if got := csqBars(rssi); got != bars {
			t.Errorf("csqBars(%d) = %d, want %d", rssi, got, bars)
		}
	}
	parts, bad := parseCMGL("ME", []string{"+CMGL: 1,0,,5", "0011", "+CMGL: 2,1,,5", "+CMGL: 3,1,,5", "zz", "+CMGL: x,1,,5", "00"})
	if len(parts) != 1 || parts[0].Index != 1 || bad != 3 {
		t.Errorf("cmgl = %+v bad %d", parts, bad)
	}
}

func TestRedaction(t *testing.T) {
	tests := []struct{ in, want string }{
		{"ATD+8613800138000;", "ATD+86*********00;"},
		{"ATD10086;", "ATD10086;"},
		{"AT+VTS=5", "AT+VTS=*"},
		{`AT+VTS="5"`, "AT+VTS=*"},
		{"AT+CPIN=1234", "AT+CPIN=***"},
		{"AT+CSQ", "AT+CSQ"},
	}
	for _, tc := range tests {
		if got := redactCommand(tc.in); got != tc.want {
			t.Errorf("redactCommand(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
	if got := redactLine(`+CLIP: "13800138000",129`); strings.Contains(got, "13800138000") {
		t.Errorf("number not masked: %s", got)
	}
	if got := redactLine("0891683108100005F0040D91683108108300F00000"); !strings.HasPrefix(got, "<pdu") {
		t.Errorf("PDU not hidden: %s", got)
	}
	if MaskNumber("123456") != "123456" || MaskNumber("+8613800138000") != "+86*********00" {
		t.Error("MaskNumber")
	}
}
