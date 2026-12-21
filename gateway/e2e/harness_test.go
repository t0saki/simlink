// Package e2e runs the two real binaries, simlink-edge and simlink-gateway
// (with the simulated modem and a temporary data directory), as
// subprocesses and drives them the way the app does, through
// internal/phoneclient. The binaries are built once per run, with the race
// detector when the tests run with -race, so a data race in either one
// fails the test that stops it.
package e2e

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"simlink/gateway/internal/edge"
	"simlink/gateway/internal/phoneclient"
)

var bins struct {
	gateway, edge string
}

func TestMain(m *testing.M) {
	os.Exit(buildAndRun(m))
}

func buildAndRun(m *testing.M) int {
	dir, err := os.MkdirTemp("", "simlink-e2e-bin")
	if err != nil {
		fmt.Fprintln(os.Stderr, "e2e:", err)
		return 1
	}
	defer os.RemoveAll(dir)
	goBin, err := exec.LookPath("go")
	if err != nil {
		goBin = filepath.Join(runtime.GOROOT(), "bin", "go")
	}
	bins.gateway = filepath.Join(dir, "simlink-gateway")
	bins.edge = filepath.Join(dir, "simlink-edge")
	for out, pkg := range map[string]string{bins.gateway: "./cmd/simlink-gateway", bins.edge: "./cmd/simlink-edge"} {
		args := []string{"build", "-o", out}
		if raceEnabled {
			args = append(args, "-race")
		}
		cmd := exec.Command(goBin, append(args, pkg)...)
		cmd.Dir = ".." // the module root
		if b, err := cmd.CombinedOutput(); err != nil {
			fmt.Fprintf(os.Stderr, "e2e: building %s: %v\n%s", pkg, err, b)
			return 1
		}
	}
	return m.Run()
}

// syncBuffer collects a process's log output.
type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// proc is a running binary.
type proc struct {
	name string
	cmd  *exec.Cmd
	log  *syncBuffer
	done chan struct{}
	err  error
}

func startProc(t *testing.T, name string, log *syncBuffer, extraEnv []string, bin string, args ...string) *proc {
	t.Helper()
	cmd := exec.Command(bin, args...)
	cmd.Env = append(os.Environ(), extraEnv...)
	cmd.Stdout, cmd.Stderr = log, log
	if err := cmd.Start(); err != nil {
		t.Fatalf("start %s: %v", name, err)
	}
	p := &proc{name: name, cmd: cmd, log: log, done: make(chan struct{})}
	go func() {
		p.err = cmd.Wait()
		close(p.done)
	}()
	t.Cleanup(func() {
		select {
		case <-p.done:
		default:
			_ = cmd.Process.Kill()
			<-p.done
		}
	})
	return p
}

// stop sends SIGTERM and requires a clean exit (status 0, which also
// means the race detector found nothing) within the timeout.
func (p *proc) stop(t *testing.T) {
	t.Helper()
	_ = p.cmd.Process.Signal(syscall.SIGTERM)
	select {
	case <-p.done:
	case <-time.After(30 * time.Second):
		_ = p.cmd.Process.Kill()
		<-p.done
		t.Fatalf("%s did not stop within 30 s of SIGTERM", p.name)
	}
	if p.err != nil {
		t.Fatalf("%s exited with %v", p.name, p.err)
	}
}

func (p *proc) exited() bool {
	select {
	case <-p.done:
		return true
	default:
		return false
	}
}

func randomSecret(t *testing.T) string {
	t.Helper()
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return base64.RawURLEncoding.EncodeToString(b)
}

func freePort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	return ln.Addr().(*net.TCPAddr).Port
}

func writeJSONFile(t *testing.T, path string, v any) {
	t.Helper()
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, b, 0o600); err != nil {
		t.Fatal(err)
	}
}

// env is one deployment: a gateway with the simulated modem and, in sealed
// mode, an edge in front of it.
type env struct {
	t      *testing.T
	ctx    context.Context
	dir    string
	sealed bool

	sock     string
	gwConfig string
	gwEnv    []string
	gwArgs   []string
	gwLog    *syncBuffer
	gw       *proc

	edgeConfig string
	edgeLog    *syncBuffer
	edge       *proc
	edgeAddr   string

	lanURL      string
	phoneSecret string
	homeSecret  string

	admin *http.Client
	opts  phoneclient.Options

	mu        sync.Mutex
	forbidden []string // must never appear in any log
}

type envOptions struct {
	sealed   bool // edge in front; otherwise the LAN listener with -dev-admin
	timeouts time.Duration
}

func newEnv(t *testing.T, o envOptions) *env {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	// A short directory: unix socket paths are limited to about 100 bytes.
	dir, err := os.MkdirTemp("", "sg")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	e := &env{t: t, ctx: ctx, dir: dir, sealed: o.sealed, sock: filepath.Join(dir, "admin.sock"),
		gwLog: &syncBuffer{}, edgeLog: &syncBuffer{}}
	e.admin = &http.Client{Timeout: 15 * time.Second, Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", e.sock)
		}}}
	e.opts = phoneclient.Options{HTTPClient: &http.Client{}, RequestTimeout: 10 * time.Second}
	// The test number, in full and without its country code.
	e.forbid("+8613800138000", "13800138000")

	gw := map[string]any{
		"data_dir":     filepath.Join(dir, "data"),
		"admin_socket": e.sock,
		"modem":        map[string]any{"kind": "sim", "sim": map[string]any{"echo": true, "time_scale": 0.1}},
		"apns":         map[string]any{"dry_run": true, "bundle_id": "com.example.simlink"},
		"log_level":    "debug",
	}
	if o.sealed {
		e.phoneSecret, e.homeSecret = randomSecret(t), randomSecret(t)
		e.forbid(e.phoneSecret, e.homeSecret)
		e.edgeAddr = fmt.Sprintf("127.0.0.1:%d", freePort(t))
		e.edgeConfig = filepath.Join(dir, "edge.json")
		writeJSONFile(t, e.edgeConfig, map[string]any{
			"listen": "tcp:" + e.edgeAddr, "tls": "off",
			"phone_secret_sha256": edge.HashSecret(e.phoneSecret).String(),
			"home_secret_sha256":  edge.HashSecret(e.homeSecret).String(),
			"rate_per_minute":     100000, "max_streams_per_source": 64, "log_level": "debug",
		})
		e.startEdge()
		// The secrets come from the environment, as a deployment keeps
		// them out of the configuration file.
		e.gwEnv = []string{
			"SIMLINK_EDGE_PHONE_URL=http://" + e.edgeAddr + "/a/" + e.phoneSecret,
			"SIMLINK_EDGE_HOME_URL=ws://" + e.edgeAddr + "/a/" + e.homeSecret + "/h",
		}
		gw["edge"] = map[string]any{"conns": 2}
	} else {
		addr := fmt.Sprintf("127.0.0.1:%d", freePort(t))
		e.lanURL = "http://" + addr
		gw["lan"] = map[string]any{"enabled": true, "listen": addr}
		e.gwArgs = []string{"-dev-admin"}
	}
	e.gwConfig = filepath.Join(dir, "gateway.json")
	writeJSONFile(t, e.gwConfig, gw)
	e.startGateway()

	t.Cleanup(func() {
		if t.Failed() {
			t.Logf("gateway log:\n%s", tail(e.gwLog.String(), 120))
			if e.sealed {
				t.Logf("edge log:\n%s", tail(e.edgeLog.String(), 60))
			}
		}
	})
	return e
}

func tail(s string, n int) string {
	lines := strings.Split(s, "\n")
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	return strings.Join(lines, "\n")
}

func (e *env) forbid(s ...string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	for _, v := range s {
		if v != "" {
			e.forbidden = append(e.forbidden, v)
		}
	}
}

// checkLogs verifies that no secret, number, message body, pairing code
// or push token reached a log, and that the race detector stayed quiet.
func (e *env) checkLogs() {
	e.t.Helper()
	e.mu.Lock()
	defer e.mu.Unlock()
	for name, log := range map[string]string{"gateway": e.gwLog.String(), "edge": e.edgeLog.String()} {
		if strings.Contains(log, "DATA RACE") {
			e.t.Errorf("%s: the race detector reported a data race", name)
		}
		for _, f := range e.forbidden {
			if strings.Contains(log, f) {
				e.t.Errorf("%s log contains %q", name, f)
			}
		}
		if strings.Contains(log, "simlink://") {
			e.t.Errorf("%s log contains a pairing link", name)
		}
	}
}

func (e *env) startEdge() {
	e.t.Helper()
	e.edge = startProc(e.t, "simlink-edge", e.edgeLog, nil, bins.edge, "-config", e.edgeConfig)
	deadline := time.Now().Add(15 * time.Second)
	for {
		c, err := net.DialTimeout("tcp", e.edgeAddr, time.Second)
		if err == nil {
			c.Close()
			return
		}
		if e.edge.exited() || time.Now().After(deadline) {
			e.t.Fatalf("edge did not start: %v\n%s", err, e.edgeLog.String())
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func (e *env) startGateway() {
	e.t.Helper()
	args := append([]string{"run", "-config", e.gwConfig}, e.gwArgs...)
	e.gw = startProc(e.t, "simlink-gateway", e.gwLog, e.gwEnv, bins.gateway, args...)
	e.waitGateway()
}

// waitGateway waits until the admin socket answers and, in sealed mode,
// both edge connections are up.
func (e *env) waitGateway() {
	e.t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for {
		var st statusJSON
		code, err := e.adminDo("GET", "/admin/status", nil, &st)
		if err == nil && code == 200 && (!e.sealed || (st.Edge != nil && st.Edge.Connected >= 2)) {
			return
		}
		if e.gw.exited() || time.Now().After(deadline) {
			e.t.Fatalf("gateway not ready (status %d, err %v)\n%s", code, err, tail(e.gwLog.String(), 60))
		}
		time.Sleep(50 * time.Millisecond)
	}
}

type statusJSON struct {
	Modem       string `json:"modem"`
	HomeKey     string `json:"home_key"`
	APNs        string `json:"apns"`
	CurrentCall string `json:"current_call"`
	Edge        *struct {
		Host      string `json:"host"`
		Connected int    `json:"connected"`
	} `json:"edge"`
	Health struct {
		Devices  int `json:"devices"`
		Messages int `json:"messages"`
	} `json:"health"`
}

// adminDo calls the admin socket.
func (e *env) adminDo(method, path string, body, out any) (int, error) {
	return doJSON(e.ctx, e.admin, method, "http://gateway"+path, body, out)
}

// devAdmin calls the -dev-admin controls on the LAN listener.
func (e *env) devAdmin(method, path string, body, out any) (int, error) {
	return doJSON(e.ctx, http.DefaultClient, method, e.lanURL+path, body, out)
}

// control picks the admin route a test uses to drive the simulated
// module: the socket in sealed mode, the LAN listener otherwise (which
// also exercises -dev-admin).
func (e *env) control(method, path string, body, out any) int {
	e.t.Helper()
	var code int
	var err error
	if e.sealed {
		code, err = e.adminDo(method, path, body, out)
	} else {
		code, err = e.devAdmin(method, path, body, out)
	}
	if err != nil {
		e.t.Fatalf("%s %s: %v", method, path, err)
	}
	return code
}

func doJSON(ctx context.Context, c *http.Client, method, url string, body, out any) (int, error) {
	var r io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return 0, err
		}
		r = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, url, r)
	if err != nil {
		return 0, err
	}
	resp, err := c.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		return resp.StatusCode, err
	}
	if out != nil && len(b) > 0 && resp.StatusCode < 300 {
		if err := json.Unmarshal(b, out); err != nil {
			return resp.StatusCode, fmt.Errorf("%w: %s", err, b)
		}
	}
	return resp.StatusCode, nil
}

// cli runs a management subcommand against the running gateway.
func (e *env) cli(args ...string) (stdout, stderr string) {
	e.t.Helper()
	cmd := exec.CommandContext(e.ctx, bins.gateway, append(args, "-config", e.gwConfig)...)
	var o, eb bytes.Buffer
	cmd.Stdout, cmd.Stderr = &o, &eb
	// No qrencode for the test: the link alone is easier to parse.
	cmd.Env = append(os.Environ(), "PATH=/nonexistent")
	if err := cmd.Run(); err != nil {
		e.t.Fatalf("simlink-gateway %s: %v\n%s%s", strings.Join(args, " "), err, o.String(), eb.String())
	}
	return o.String(), eb.String()
}

// pairingLink runs "simlink-gateway pair" and parses its link.
func (e *env) pairingLink(extra ...string) (string, phoneclient.PairingLink) {
	e.t.Helper()
	out, _ := e.cli(append([]string{"pair"}, extra...)...)
	line := strings.TrimSpace(strings.SplitN(out, "\n", 2)[0])
	if !strings.HasPrefix(line, "simlink://pair?") {
		e.t.Fatalf("pair printed %q", out)
	}
	l, err := phoneclient.ParsePairingLink(line)
	if err != nil {
		e.t.Fatalf("parse %q: %v", line, err)
	}
	e.forbid(l.Code)
	return line, l
}

// restartGateway stops the gateway (requiring a clean exit) and starts it
// again on the same data directory.
func (e *env) restartGateway() {
	e.t.Helper()
	e.gw.stop(e.t)
	e.startGateway()
}

func (e *env) restartEdge() {
	e.t.Helper()
	e.edge.stop(e.t)
	e.startEdge()
}

// stopAll stops both processes cleanly and checks the logs.
func (e *env) stopAll() {
	e.t.Helper()
	e.gw.stop(e.t)
	if e.sealed {
		e.edge.stop(e.t)
	}
	e.checkLogs()
}
