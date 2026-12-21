package ec20

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"sort"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"simlink/gateway/internal/modem"
)

// fakePort is an in-memory Port. Reads take what the module side feeds;
// writes go to onWrite.
type fakePort struct {
	mu       sync.Mutex
	buf      []byte
	closed   bool
	closeErr error
	deadline time.Time
	notify   chan struct{}
	onWrite  func([]byte) (int, error)
}

func newFakePort(onWrite func([]byte) (int, error)) *fakePort {
	return &fakePort{notify: make(chan struct{}, 1), onWrite: onWrite}
}

func (p *fakePort) wake() {
	select {
	case p.notify <- struct{}{}:
	default:
	}
}

func (p *fakePort) feed(b []byte) {
	p.mu.Lock()
	p.buf = append(p.buf, b...)
	p.mu.Unlock()
	p.wake()
}

func (p *fakePort) Read(b []byte) (int, error) {
	for {
		p.mu.Lock()
		if len(p.buf) > 0 {
			n := copy(b, p.buf)
			p.buf = p.buf[n:]
			p.mu.Unlock()
			return n, nil
		}
		if p.closed {
			err := p.closeErr
			p.mu.Unlock()
			return 0, err
		}
		dl := p.deadline
		p.mu.Unlock()
		var timeout <-chan time.Time
		if !dl.IsZero() {
			d := time.Until(dl)
			if d <= 0 {
				return 0, os.ErrDeadlineExceeded
			}
			t := time.NewTimer(d)
			timeout = t.C
			select {
			case <-p.notify:
			case <-timeout:
			}
			t.Stop()
			continue
		}
		<-p.notify
	}
}

func (p *fakePort) Write(b []byte) (int, error) {
	p.mu.Lock()
	closed := p.closed
	p.mu.Unlock()
	if closed {
		return 0, syscall.EIO
	}
	return p.onWrite(append([]byte(nil), b...))
}

func (p *fakePort) TryWrite(b []byte) (int, error) { return p.Write(b) }
func (p *fakePort) Flush() error {
	p.mu.Lock()
	p.buf = nil
	p.mu.Unlock()
	return nil
}

func (p *fakePort) SetReadDeadline(t time.Time) error {
	p.mu.Lock()
	p.deadline = t
	p.mu.Unlock()
	p.wake()
	return nil
}

func (p *fakePort) Close() error { return p.fail(io.ErrClosedPipe) }

// fail closes the port as an unplugged device would.
func (p *fakePort) fail(err error) error {
	p.mu.Lock()
	if !p.closed {
		p.closed, p.closeErr = true, err
	}
	p.mu.Unlock()
	p.wake()
	return nil
}

func (p *fakePort) isClosed() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.closed
}

type fakeCall struct {
	id, dir, stat int
	number        string
}

type cmdRecord struct {
	cmd string
	at  time.Time
}

// fakeModule scripts an EC20 from the transcripts in docs/modem-notes.md:
// it answers the commands the driver sends, keeps calls and SMS storage,
// and lets tests inject URCs, delays and failures.
type fakeModule struct {
	t testing.TB

	mu       sync.Mutex
	present  bool
	at       *fakePort
	pcm      *fakePort
	atOpens  int
	pcmOpens int
	cmds     []cmdRecord
	changed  chan struct{} // closed and replaced on every command

	// module state
	pin      string
	ims      bool
	calls    []fakeCall
	stores   map[string]map[int][]byte
	mem1     string
	pcmv     string
	sent     [][]byte // AT+CMGS payloads (hex decoded)
	cmgsN    int
	cmgsFail map[int]string // AT+CMGS call number (1-based) -> final result
	ceer     string
	vtsQuote bool // firmware wants AT+VTS="d"
	vts      []string
	dialErr  string // final result for ATD instead of OK
	delays   map[string]time.Duration
	override map[string]func(cmd string) []string

	pcmWrites []pcmWrite
	pcmWrite  func(b []byte) (int, error)

	// textMode: the module is at an AT+CMGS "> " prompt and takes every
	// byte as message text until ESC (cancel) or Ctrl-Z (send). It
	// survives a reopen of the port, like the real module's state.
	textMode  bool
	escs      int    // ESCs that left text mode
	ctrlZs    int    // Ctrl-Zs that submitted text
	swallowed string // what text mode took as message text
	// escGarbage: an ESC in command mode stays in the line, which is then
	// answered ERROR; by default it is ignored. Neither is measured.
	escGarbage bool
	urcPort    string   // AT+QURCCFG "urcport": "uart1" from the factory
	urcSetFail bool     // setting urcport fails with ERROR
	urcQuery   []string // answer to the urcport query instead of the real one
	// cmgsAct, by AT+CMGS number (1-based, cmgsCmds): "unplug-prompt"
	// unplugs instead of giving the prompt, "unplug-submit" takes the PDU
	// and Ctrl-Z and unplugs without a result, "reject" answers the PDU
	// with +CMS ERROR.
	cmgsAct  map[int]string
	cmgsCmds int
}

type pcmWrite struct {
	at time.Time
	b  []byte
}

func newFakeModule(t testing.TB) *fakeModule {
	return &fakeModule{
		t:        t,
		present:  true,
		changed:  make(chan struct{}),
		pin:      "READY",
		ims:      true,
		stores:   map[string]map[int][]byte{"ME": {}, "SM": {}},
		mem1:     "ME",
		ceer:     "6,256",
		cmgsFail: map[int]string{},
		delays:   map[string]time.Duration{},
		override: map[string]func(string) []string{},
		urcPort:  "uart1",
	}
}

var errUnplugged = errors.New("fake: no such device")

func (m *fakeModule) OpenAT(ctx context.Context) (Port, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.present {
		return nil, errUnplugged
	}
	m.atOpens++
	in := make(chan []byte, 64)
	var p *fakePort
	p = newFakePort(func(b []byte) (int, error) {
		select {
		case in <- b:
		default:
			return 0, errors.New("fake: input overflow")
		}
		return len(b), nil
	})
	m.at = p
	go m.serve(p, in)
	return p, nil
}

func (m *fakeModule) OpenPCM(ctx context.Context) (Port, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.present {
		return nil, errUnplugged
	}
	m.pcmOpens++
	p := newFakePort(func(b []byte) (int, error) {
		m.mu.Lock()
		w := m.pcmWrite
		m.mu.Unlock()
		if w != nil {
			return w(b)
		}
		m.mu.Lock()
		m.pcmWrites = append(m.pcmWrites, pcmWrite{time.Now(), b})
		m.mu.Unlock()
		return len(b), nil
	})
	m.pcm = p
	return p, nil
}

// unplug makes both ports fail and further opens fail, like a module that
// re-enumerates or is pulled out.
func (m *fakeModule) unplug() {
	m.mu.Lock()
	m.present = false
	at, pcm := m.at, m.pcm
	m.calls = nil
	m.mu.Unlock()
	if at != nil {
		at.fail(syscall.EIO)
	}
	if pcm != nil {
		pcm.fail(syscall.EIO)
	}
}

func (m *fakeModule) replug() {
	m.mu.Lock()
	m.present = true
	m.mu.Unlock()
}

// urc sends unsolicited lines on the current AT port.
func (m *fakeModule) urc(lines ...string) {
	m.mu.Lock()
	p := m.at
	m.mu.Unlock()
	var sb strings.Builder
	for _, l := range lines {
		sb.WriteString("\r\n" + l + "\r\n")
	}
	p.feed([]byte(sb.String()))
}

// serve is the module's command processor for one AT port.
func (m *fakeModule) serve(p *fakePort, in <-chan []byte) {
	var line []byte
	for {
		var b []byte
		select {
		case b = <-in:
		case <-time.After(50 * time.Millisecond):
			if p.isClosed() {
				return
			}
			continue
		}
		for _, c := range b {
			m.mu.Lock()
			prompt, escGarbage := m.textMode, m.escGarbage
			m.mu.Unlock()
			if prompt {
				switch c {
				case 0x1A:
					m.mu.Lock()
					m.textMode = false
					m.ctrlZs++
					act := m.cmgsAct[m.cmgsCmds]
					if act != "" {
						m.cmgsN++
					}
					m.mu.Unlock()
					switch act {
					case "unplug-submit":
						m.unplug()
					case "reject":
						m.reply(p, []string{"+CMS ERROR: 500"})
					default:
						m.reply(p, m.submit(string(line)))
					}
					line = line[:0]
				case 0x1B:
					m.mu.Lock()
					m.textMode = false
					m.escs++
					m.swallowed += string(line)
					m.mu.Unlock()
					line = line[:0]
					m.reply(p, []string{"OK"})
				default:
					line = append(line, c)
				}
				continue
			}
			if c == 0x1B && !escGarbage {
				continue
			}
			if c == '\r' {
				cmd := string(line)
				line = line[:0]
				if cmd == "" {
					continue
				}
				if !strings.HasPrefix(cmd, "AT") {
					m.reply(p, []string{"ERROR"}) // not a command line
					continue
				}
				m.record(cmd)
				if d := m.delayFor(cmd); d > 0 {
					time.Sleep(d)
				}
				if strings.HasPrefix(cmd, "AT+CMGS=") {
					m.mu.Lock()
					m.cmgsCmds++
					unplug := m.cmgsAct[m.cmgsCmds] == "unplug-prompt"
					m.textMode = !unplug
					m.mu.Unlock()
					if unplug {
						m.unplug()
						continue
					}
					p.feed([]byte("\r\n> "))
					continue
				}
				m.reply(p, m.handle(cmd))
				continue
			}
			if c != '\n' {
				line = append(line, c)
			}
		}
	}
}

func (m *fakeModule) reply(p *fakePort, lines []string) {
	var sb strings.Builder
	for _, l := range lines {
		sb.WriteString("\r\n" + l + "\r\n")
	}
	p.feed([]byte(sb.String()))
}

func (m *fakeModule) record(cmd string) {
	m.mu.Lock()
	m.cmds = append(m.cmds, cmdRecord{cmd, time.Now()})
	close(m.changed)
	m.changed = make(chan struct{})
	m.mu.Unlock()
}

func (m *fakeModule) delayFor(cmd string) time.Duration {
	m.mu.Lock()
	defer m.mu.Unlock()
	for prefix, d := range m.delays {
		if strings.HasPrefix(cmd, prefix) {
			return d
		}
	}
	return 0
}

// submit handles the PDU written after the AT+CMGS prompt.
func (m *fakeModule) submit(hexPDU string) []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.cmgsN++
	if res, ok := m.cmgsFail[m.cmgsN]; ok {
		return []string{res}
	}
	b, err := decodeHex(hexPDU)
	if err != nil {
		return []string{"+CMS ERROR: 304"}
	}
	m.sent = append(m.sent, b)
	return []string{fmt.Sprintf("+CMGS: %d", 100+m.cmgsN), "OK"}
}

func decodeHex(s string) ([]byte, error) { return hex.DecodeString(s) }

// handle answers one command like the real module.
func (m *fakeModule) handle(cmd string) []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	for prefix, fn := range m.override {
		if strings.HasPrefix(cmd, prefix) {
			m.mu.Unlock()
			out := fn(cmd)
			m.mu.Lock()
			return out
		}
	}
	switch {
	case cmd == "ATE0", cmd == "AT+CMEE=2", cmd == "AT+CLIP=1",
		cmd == `AT+QINDCFG="ccinfo",1`, cmd == "AT+CMGF=0", cmd == "AT+CNMI=2,1,0,0,0":
		return []string{"OK"}
	case cmd == `AT+QURCCFG="urcport","usbat"`:
		if m.urcSetFail {
			return []string{"ERROR"}
		}
		m.urcPort = "usbat"
		return []string{"OK"}
	case cmd == `AT+QURCCFG="urcport"`:
		if m.urcQuery != nil {
			return m.urcQuery
		}
		return []string{`+QURCCFG: "urcport","` + m.urcPort + `"`, "OK"}
	case cmd == "AT+CMEE?":
		return []string{"+CMEE: 2", "OK"}
	case strings.HasPrefix(cmd, "AT+QPCMV="):
		m.pcmv = strings.TrimPrefix(cmd, "AT+QPCMV=")
		return []string{"OK"}
	case cmd == "AT+CPIN?":
		if m.pin == "" {
			return []string{"+CME ERROR: SIM not inserted"}
		}
		return []string{"+CPIN: " + m.pin, "OK"}
	case cmd == "AT+COPS?":
		return []string{`+COPS: 0,0,"EXAMPLE MOBILE",7`, "OK"}
	case cmd == "AT+CSQ":
		return []string{"+CSQ: 23,99", "OK"}
	case cmd == "AT+CEREG?":
		return []string{"+CEREG: 0,1", "OK"}
	case cmd == "AT+CAVIMS?":
		if m.ims {
			return []string{"+CAVIMS: 1", "OK"}
		}
		return []string{"+CAVIMS: 0", "OK"}
	case cmd == "AT+CPMS?":
		n := len(m.stores["ME"])
		return []string{fmt.Sprintf(`+CPMS: "%s",%d,255,"ME",%d,255,"ME",%d,255`, m.mem1, len(m.stores[m.mem1]), n, n), "OK"}
	case cmd == "AT+CNUM":
		return []string{"OK"}
	case strings.HasPrefix(cmd, `AT+CPMS="`):
		store := strings.Trim(strings.TrimPrefix(cmd, "AT+CPMS="), `"`)
		if _, ok := m.stores[store]; !ok {
			return []string{"+CMS ERROR: 302"}
		}
		m.mem1 = store
		n := len(m.stores[store])
		return []string{fmt.Sprintf("+CPMS: %d,%d,%d,255,%d,255", n, capacity(store), len(m.stores["ME"]), len(m.stores["ME"])), "OK"}
	case cmd == "AT+CMGL=4":
		var out []string
		st := m.stores[m.mem1]
		idx := make([]int, 0, len(st))
		for i := range st {
			idx = append(idx, i)
		}
		sort.Ints(idx)
		for _, i := range idx {
			p := st[i]
			out = append(out, fmt.Sprintf("+CMGL: %d,0,,%d", i, len(p)-1-int(p[0])), fmt.Sprintf("%X", p))
		}
		return append(out, "OK")
	case strings.HasPrefix(cmd, "AT+CMGR="):
		var i int
		fmt.Sscanf(cmd, "AT+CMGR=%d", &i)
		p, ok := m.stores[m.mem1][i]
		if !ok {
			return []string{"OK"} // empty slot
		}
		return []string{fmt.Sprintf("+CMGR: 1,,%d", len(p)-1-int(p[0])), fmt.Sprintf("%X", p), "OK"}
	case strings.HasPrefix(cmd, "AT+CMGD="):
		var i int
		fmt.Sscanf(cmd, "AT+CMGD=%d", &i)
		if _, ok := m.stores[m.mem1][i]; !ok {
			return []string{"+CMS ERROR: 321"}
		}
		delete(m.stores[m.mem1], i)
		return []string{"OK"}
	case cmd == "AT+CLCC":
		// The IMS bearers are always listed, as mode 1 (docs/modem-notes.md).
		out := []string{`+CLCC: 1,0,0,1,0,"",128`, `+CLCC: 2,0,0,1,0,"",128`}
		for _, c := range m.calls {
			out = append(out, fmt.Sprintf(`+CLCC: %d,%d,%d,0,0,"%s",%d`, c.id, c.dir, c.stat, c.number, toa(c.number)))
		}
		return append(out, "OK")
	case strings.HasPrefix(cmd, "ATD"):
		if m.dialErr != "" {
			return []string{m.dialErr}
		}
		num := strings.TrimSuffix(strings.TrimPrefix(cmd, "ATD"), ";")
		m.calls = append(m.calls, fakeCall{id: 3, dir: 0, stat: 2, number: num})
		return []string{"OK"}
	case cmd == "ATA":
		for i := range m.calls {
			if m.calls[i].dir == 1 && m.calls[i].stat == 4 {
				m.calls[i].stat = 0
				return []string{"OK"}
			}
		}
		return []string{"NO CARRIER"}
	case cmd == "AT+CHUP":
		released := m.calls
		m.calls = nil
		at := m.at
		go func() {
			time.Sleep(60 * time.Millisecond)
			for _, c := range released {
				at.feed([]byte(fmt.Sprintf("\r\n+QIND: \"ccinfo\",%d,%d,-1,0,0,\"%s\",%d\r\n", c.id, c.dir, c.number, toa(c.number))))
			}
		}()
		return []string{"OK"}
	case cmd == "AT+CEER":
		return []string{"+CEER: " + m.ceer, "OK"}
	case strings.HasPrefix(cmd, "AT+VTS="):
		arg := strings.TrimPrefix(cmd, "AT+VTS=")
		quoted := strings.HasPrefix(arg, `"`)
		if m.vtsQuote != quoted {
			return []string{"ERROR"}
		}
		m.vts = append(m.vts, strings.Trim(arg, `"`))
		return []string{"OK"}
	}
	return []string{"ERROR"}
}

func capacity(store string) int {
	if store == "SM" {
		return 50
	}
	return 255
}

func toa(n string) int {
	if strings.HasPrefix(n, "+") {
		return 145
	}
	return 129
}

func (m *fakeModule) setCalls(calls ...fakeCall) {
	m.mu.Lock()
	m.calls = calls
	m.mu.Unlock()
}

func (m *fakeModule) commands() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]string, len(m.cmds))
	for i, c := range m.cmds {
		out[i] = c.cmd
	}
	return out
}

// waitCmd waits until a command starting with prefix has been received at
// or after position from in the command log, and returns its position.
func (m *fakeModule) waitCmd(t testing.TB, from int, prefix string, timeout time.Duration) int {
	t.Helper()
	deadline := time.After(timeout)
	for {
		m.mu.Lock()
		for i := from; i < len(m.cmds); i++ {
			if strings.HasPrefix(m.cmds[i].cmd, prefix) {
				m.mu.Unlock()
				return i
			}
		}
		ch := m.changed
		m.mu.Unlock()
		select {
		case <-ch:
		case <-deadline:
			t.Fatalf("command %q not sent within %v; got %q", prefix, timeout, m.commands()[from:])
		}
	}
}

func (m *fakeModule) count(prefix string) int {
	n := 0
	for _, c := range m.commands() {
		if strings.HasPrefix(c, prefix) {
			n++
		}
	}
	return n
}

// indexOf returns the position of the first command equal to cmd at or
// after from, or -1.
func indexOf(cmds []string, from int, prefix string) int {
	for i := from; i < len(cmds); i++ {
		if strings.HasPrefix(cmds[i], prefix) {
			return i
		}
	}
	return -1
}

// testDriver starts a driver on fake with fast timings and waits until it
// is online.
func testDriver(t *testing.T, fake *fakeModule) *Driver {
	t.Helper()
	d := New(Config{
		Ports:        fake,
		Logger:       slog.New(slog.NewTextHandler(testWriter{t}, &slog.HandlerOptions{Level: slog.LevelDebug})),
		PollInterval: time.Hour,
		CallPollFast: 20 * time.Millisecond,
		CallPollSlow: 50 * time.Millisecond,
		ReconnectMin: 20 * time.Millisecond,
		ReconnectMax: 100 * time.Millisecond,
		CallGap:      -1,
	})
	t.Cleanup(func() { d.Close() })
	waitStatus(t, d, func(s modem.Status) bool { return s.Online && s.IMSRegistered }, 3*time.Second)
	return d
}

// testWriter sends log lines to the test log, so they show on failure only.
type testWriter struct{ t *testing.T }

func (w testWriter) Write(p []byte) (int, error) {
	w.t.Helper()
	w.t.Log(strings.TrimRight(string(p), "\n"))
	return len(p), nil
}

func waitStatus(t *testing.T, d *Driver, ok func(modem.Status) bool, timeout time.Duration) modem.Status {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if s := d.Status(); ok(s) {
			return s
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("status condition not met; status %+v", d.Status())
	return modem.Status{}
}

// eventWatcher collects events in the background.
type eventWatcher struct {
	mu   sync.Mutex
	evs  []modem.Event
	more chan struct{}
}

func watch(d *Driver) *eventWatcher {
	w := &eventWatcher{more: make(chan struct{}, 1)}
	go func() {
		for ev := range d.Events() {
			w.mu.Lock()
			w.evs = append(w.evs, ev)
			w.mu.Unlock()
			select {
			case w.more <- struct{}{}:
			default:
			}
		}
	}()
	return w
}

// waitCall waits for a call event matching ok, returning it and all call
// events seen so far.
func (w *eventWatcher) waitCall(t *testing.T, ok func(modem.Call) bool, timeout time.Duration) (modem.Call, []modem.Call) {
	t.Helper()
	deadline := time.After(timeout)
	for {
		w.mu.Lock()
		var calls []modem.Call
		for _, ev := range w.evs {
			if ce, isCall := ev.(modem.CallEvent); isCall {
				calls = append(calls, ce.Call)
			}
		}
		w.mu.Unlock()
		for _, c := range calls {
			if ok(c) {
				return c, calls
			}
		}
		select {
		case <-w.more:
		case <-deadline:
			t.Fatalf("call event not seen within %v; got %+v", timeout, calls)
		}
	}
}

func (w *eventWatcher) waitSMS(t *testing.T, ok func([]modem.SMSPart) bool, timeout time.Duration) []modem.SMSPart {
	t.Helper()
	deadline := time.After(timeout)
	for {
		w.mu.Lock()
		evs := append([]modem.Event(nil), w.evs...)
		w.mu.Unlock()
		for _, ev := range evs {
			if se, isSMS := ev.(modem.SMSEvent); isSMS && ok(se.Parts) {
				return se.Parts
			}
		}
		select {
		case <-w.more:
		case <-deadline:
			t.Fatalf("SMS event not seen within %v", timeout)
		}
	}
}

func states(calls []modem.Call) []modem.CallState {
	out := make([]modem.CallState, len(calls))
	for i, c := range calls {
		out[i] = c.State
	}
	return out
}
