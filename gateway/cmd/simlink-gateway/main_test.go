package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/phoneclient"
	"simlink/gateway/internal/push"
	"simlink/gateway/internal/seal"
	"simlink/gateway/internal/store"
)

// shortDir returns a temporary directory with a short path: unix socket
// paths are limited to about 100 bytes.
func shortDir(t *testing.T) string {
	t.Helper()
	d, err := os.MkdirTemp("", "sgt")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(d) })
	return d
}

type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

// cli runs a management subcommand in-process.
func cli(t *testing.T, args ...string) (string, error) {
	t.Helper()
	var out, errb bytes.Buffer
	err := run(context.Background(), args, environment{getenv: noEnv, stdout: &out, stderr: &errb})
	return out.String(), err
}

// daemon is the gateway running in-process.
type daemon struct {
	t      *testing.T
	cancel context.CancelFunc
	done   chan error
	info   readyInfo
	log    *lockedBuffer
}

func startDaemon(t *testing.T, config string, args ...string) *daemon {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	ready := make(chan readyInfo, 1)
	d := &daemon{t: t, cancel: cancel, done: make(chan error, 1), log: &lockedBuffer{}}
	env := environment{getenv: noEnv, stdout: io.Discard, stderr: d.log, ready: func(i readyInfo) { ready <- i }}
	go func() { d.done <- run(ctx, append([]string{"run", "-config", config}, args...), env) }()
	select {
	case d.info = <-ready:
	case err := <-d.done:
		cancel()
		t.Fatalf("daemon did not start: %v\n%s", err, d.log.String())
	case <-time.After(10 * time.Second):
		cancel()
		t.Fatal("daemon did not start in time")
	}
	t.Cleanup(func() {
		d.stop()
		if t.Failed() {
			t.Logf("daemon log:\n%s", d.log.String())
		}
	})
	return d
}

func (d *daemon) stop() {
	d.t.Helper()
	if d.cancel == nil {
		return
	}
	d.cancel()
	d.cancel = nil
	select {
	case err := <-d.done:
		if err != nil {
			d.t.Errorf("daemon exited with %v", err)
		}
	case <-time.After(30 * time.Second):
		d.t.Fatal("daemon did not stop")
	}
}

func adminGet(t *testing.T, sock, path string, out any) int {
	t.Helper()
	c := newAdminClient(sock)
	resp, err := c.http.Get("http://gateway" + path)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if out != nil {
		_ = json.NewDecoder(resp.Body).Decode(out)
	}
	return resp.StatusCode
}

func adminPost(t *testing.T, sock, path, body string, out any) int {
	t.Helper()
	c := newAdminClient(sock)
	resp, err := c.http.Post("http://gateway"+path, "application/json", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if out != nil {
		_ = json.NewDecoder(resp.Body).Decode(out)
	}
	return resp.StatusCode
}

func simConfigFile(t *testing.T, dir string) string {
	t.Helper()
	// A fixed port, so a restarted daemon is where paired phones expect it.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	ln.Close()
	return writeConfig(t, fmt.Sprintf(`{
		"data_dir": %q, "admin_socket": %q,
		"modem": {"kind": "sim", "sim": {"echo": true, "time_scale": 0.01}},
		"lan": {"enabled": true, "listen": %q},
		"apns": {"dry_run": true, "bundle_id": "com.example.simlink"},
		"log_level": "debug"}`, filepath.Join(dir, "data"), filepath.Join(dir, "admin.sock"), addr))
}

func eventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// TestDaemonLifecycle runs the daemon in-process with the simulated
// modem: pairing through the CLI, push wiring, the admin socket, and a
// shutdown in the middle of a call that must hang it up and close its
// record.
func TestDaemonLifecycle(t *testing.T) {
	dir := shortDir(t)
	cfgPath := simConfigFile(t, dir)
	d := startDaemon(t, cfgPath)
	sock := d.info.AdminSocket

	fi, err := os.Stat(sock)
	if err != nil || fi.Mode().Perm() != 0o600 {
		t.Fatalf("admin socket: %v %v", fi, err)
	}
	kfi, err := os.Stat(filepath.Join(dir, "data", homeKeyFile))
	if err != nil || kfi.Mode().Perm() != 0o600 {
		t.Fatalf("home key: %v %v", kfi, err)
	}

	// A second daemon on the same socket refuses to start.
	if err := run(context.Background(), []string{"run", "-config", cfgPath}, environment{getenv: noEnv, stdout: io.Discard, stderr: io.Discard}); err == nil || !strings.Contains(err.Error(), "in use") {
		t.Fatalf("second daemon: %v", err)
	}

	out, err := cli(t, "pair", "-config", cfgPath, "-no-qr")
	if err != nil {
		t.Fatal(err)
	}
	link, err := phoneclient.ParsePairingLink(strings.TrimSpace(out))
	if err != nil {
		t.Fatal(err)
	}
	if link.HomeKey != nil || link.Root != "http://"+d.info.LANAddr {
		t.Fatalf("plaintext link: %+v", link)
	}
	ph, err := phoneclient.Pair(context.Background(), link, "test phone", phoneclient.Options{})
	if err != nil {
		t.Fatal(err)
	}
	// The code was single use.
	if _, err := phoneclient.Pair(context.Background(), link, "again", phoneclient.Options{}); err == nil {
		t.Fatal("pairing code worked twice")
	}
	do := func(method, path, body string, want int) *phoneclient.Response {
		t.Helper()
		var b []byte
		if body != "" {
			b = []byte(body)
		}
		resp, err := ph.Do(context.Background(), method, path, b)
		if err != nil || resp.Status != want {
			t.Fatalf("%s %s: %v %v", method, path, resp, err)
		}
		return resp
	}
	do("PUT", "/v1/device", `{"apns_token": "`+strings.Repeat("ab", 32)+`", "voip_token": "`+strings.Repeat("cd", 32)+`", "push_env": "sandbox"}`, 204)

	out, err = cli(t, "devices", "-socket", sock)
	if err != nil || !strings.Contains(out, ph.Credentials().DeviceID) || !strings.Contains(out, "alert+voip (sandbox)") {
		t.Fatalf("devices: %v\n%s", err, out)
	}
	out, err = cli(t, "status", "-socket", sock)
	var st statusJSON
	if err != nil || json.Unmarshal([]byte(out), &st) != nil || st.Modem != "sim" || st.APNs != "dry-run" || st.Health.Devices != 1 {
		t.Fatalf("status: %v\n%s", err, out)
	}

	// Without -dev-admin the LAN listener has no /admin.
	resp, err := http.Post("http://"+d.info.LANAddr+"/admin/sms", "application/json", strings.NewReader(`{"from":"12345","body":"x"}`))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("LAN /admin/sms without -dev-admin: %d", resp.StatusCode)
	}

	// A received message reaches the push sender (dry run).
	if code := adminPost(t, sock, "/admin/sms", `{"from": "12345", "body": "hello"}`, nil); code != 200 {
		t.Fatalf("inject: %d", code)
	}
	eventually(t, "the sms push", func() bool {
		var res struct {
			Pushes []deliveryRecord `json:"pushes"`
		}
		adminGet(t, sock, "/admin/pushes", &res)
		for _, p := range res.Pushes {
			if p.Type == "sms" && p.Outcome == "dry-run" && p.Token == "abab…abab" {
				return true
			}
		}
		return false
	})

	// An outgoing call, then shutdown mid-call.
	cc, err := ph.Call(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	callID := "0f8f2c55-2b8e-4b7a-9d3c-1a2b3c4d5e6f"
	msg, _ := seal.MarshalControl(map[string]any{"t": "dial", "call_id": callID, "to": "+8613800138000", "codecs": []string{"pcmu"}})
	if err := cc.Send(context.Background(), msg); err != nil {
		t.Fatal(err)
	}
	waitState(t, cc, "active")
	// Keep reading, as the app does, so the gateway's close handshake
	// completes.
	go func() {
		for {
			if _, err := cc.Recv(context.Background()); err != nil {
				return
			}
		}
	}()
	start := time.Now()
	d.stop()
	if took := time.Since(start); took > 3*time.Second {
		t.Errorf("shutdown during a call took %v", took)
	}
	if n := strings.Count(d.log.String(), "call ended"); n == 0 {
		t.Fatalf("no call end logged:\n%s", d.log.String())
	}

	// After a restart the device, the message and the closed call record
	// are all still there.
	d2 := startDaemon(t, cfgPath)
	var call store.Call
	if err := do("GET", "/v1/calls/"+callID, "", 200).JSON(&call); err != nil {
		t.Fatal(err)
	}
	if call.Live() || call.Result != store.ResultAnswered {
		t.Fatalf("call after shutdown: %+v", call)
	}
	out, err = cli(t, "devices", "revoke", ph.Credentials().DeviceID, "-socket", d2.info.AdminSocket)
	if err != nil || !strings.Contains(out, "revoked") {
		t.Fatalf("revoke: %v %s", err, out)
	}
	do("GET", "/v1/status", "", 401)
	if _, err := cli(t, "devices", "revoke", "d_unknown", "-socket", d2.info.AdminSocket); err == nil {
		t.Fatal("revoking an unknown device succeeded")
	}
	for _, leak := range []string{"hello", "8613800138000", link.Code, ph.Credentials().Token, strings.Repeat("ab", 32)} {
		if strings.Contains(d.log.String()+d2.log.String(), leak) {
			t.Errorf("log contains %q", leak)
		}
	}
}

func waitState(t *testing.T, cc *phoneclient.CallConn, want string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for {
		b, err := cc.Recv(ctx)
		if err != nil {
			t.Fatalf("waiting for %s: %v", want, err)
		}
		m, err := seal.DecodeCallMessage(b)
		if err != nil || m.Type != seal.CallControl {
			continue
		}
		var v struct{ T, State string }
		if json.Unmarshal(m.Control, &v) == nil && v.T == "state" && v.State == want {
			return
		}
	}
}

func TestDevAdminSimControls(t *testing.T) {
	dir := shortDir(t)
	d := startDaemon(t, simConfigFile(t, dir), "-dev-admin")
	base := "http://" + d.info.LANAddr
	post := func(path, body string, out any) int {
		t.Helper()
		resp, err := http.Post(base+path, "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if out != nil {
			_ = json.NewDecoder(resp.Body).Decode(out)
		}
		return resp.StatusCode
	}
	var pair struct {
		Link string `json:"link"`
		Mode string `json:"mode"`
	}
	if code := post("/admin/pair", "", &pair); code != 201 || pair.Mode != "lan" || !strings.HasPrefix(pair.Link, "simlink://pair?u=") {
		t.Fatalf("pair: %d %+v", code, pair)
	}
	tests := []struct {
		path, body string
		want       int
	}{
		{"/admin/sms", `{"from": "12345"}`, 400},
		{"/admin/sms", `{"from": "12345", "body": "hi", "store": "XX"}`, 400},
		{"/admin/call", `{"ring_seconds": -1}`, 400},
		{"/admin/calls/nope/end", ``, 404},
		{"/admin/modem", `{"signal_bars": 9}`, 400},
		{"/admin/devices", ``, 404},
	}
	for _, tt := range tests {
		if code := post(tt.path, tt.body, nil); code != tt.want {
			t.Errorf("POST %s %s: %d, want %d", tt.path, tt.body, code, tt.want)
		}
	}
	var rec store.Call
	if code := post("/admin/call", `{"from": "+8613800138000", "ring_seconds": 30}`, &rec); code != 200 || !rec.Live() {
		t.Fatalf("call: %d %+v", code, rec)
	}
	if code := post("/admin/call", `{"from": "+8613800138000"}`, nil); code != 409 {
		t.Fatalf("second call: %d, want 409", code)
	}
	if code := post("/admin/calls/"+rec.ID+"/end", ``, &rec); code != 200 || rec.Result != store.ResultMissed {
		t.Fatalf("end: %d %+v", code, rec)
	}
	var m map[string]any
	if code := post("/admin/modem", `{"online": false}`, &m); code != 200 || m["online"] != false {
		t.Fatalf("modem: %d %v", code, m)
	}
	if code := post("/admin/call", `{"from": "+8613800138000"}`, nil); code != 503 {
		t.Fatalf("call while offline: %d, want 503", code)
	}
}

func TestRunRefusals(t *testing.T) {
	dir := shortDir(t)
	ec20 := writeConfig(t, fmt.Sprintf(`{"data_dir": %q, "modem": {"kind": "ec20"}, "lan": {"enabled": true}}`, dir))
	simNoLAN := writeConfig(t, fmt.Sprintf(`{"data_dir": %q, "modem": {"kind": "sim"}, "edge": {"phone_url": %q, "home_url": %q}}`,
		dir, testPhoneURL, testHomeURL))
	tests := []struct {
		name string
		args []string
		want string
	}{
		{"dev-admin with the real module", []string{"run", "-config", ec20, "-dev-admin"}, "-dev-admin"},
		{"dev-admin without lan", []string{"-config", simNoLAN, "-dev-admin"}, "-dev-admin"},
		{"unknown command", []string{"frobnicate"}, "unknown command"},
		{"extra argument", []string{"run", "-config", ec20, "extra"}, "unexpected argument"},
		{"missing config", []string{"run", "-config", filepath.Join(dir, "nope.json")}, "no such file"},
		{"devices subcommand", []string{"devices", "frob", "-socket", filepath.Join(dir, "x.sock")}, "unknown devices command"},
		{"no daemon", []string{"status", "-socket", filepath.Join(dir, "x.sock")}, "cannot reach the gateway"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := cli(t, tt.args...)
			if err == nil || !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("err = %v, want %q", err, tt.want)
			}
		})
	}
	// -check validates without touching the module.
	if out, err := cli(t, "run", "-config", ec20, "-check"); err != nil || !strings.Contains(out, "configuration ok") {
		t.Fatalf("check: %v %q", err, out)
	}
	if out, err := cli(t, "version"); err != nil || !strings.Contains(out, version) {
		t.Fatalf("version: %v %q", err, out)
	}
}

func TestHomeKey(t *testing.T) {
	dir := t.TempDir()
	log := slog.New(slog.DiscardHandler)
	k1, err := loadHomeKey(dir, log)
	if err != nil {
		t.Fatal(err)
	}
	k2, err := loadHomeKey(dir, log)
	if err != nil || k1 != k2 {
		t.Fatalf("second load: %v, same key %v", err, k1 == k2)
	}
	p := filepath.Join(dir, homeKeyFile)
	if fi, _ := os.Stat(p); fi.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v", fi.Mode())
	}
	if err := os.WriteFile(p, []byte("not a key\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := loadHomeKey(dir, log); err == nil {
		t.Fatal("corrupt key accepted")
	}
}

func TestPairingLink(t *testing.T) {
	kp, err := noise.GenerateKeyPair()
	if err != nil {
		t.Fatal(err)
	}
	root := "https://relay.example.com/a/phone-secret-0123456789abcdef"
	for _, sealed := range []bool{true, false} {
		var key *noise.PublicKey
		if sealed {
			key = &kp.Public
		}
		s := pairingLink(root, "Zm9vYmFyLWNvZGU_-x", key)
		u := "simlink://pair?u=" + base64.RawURLEncoding.EncodeToString([]byte(root)) + "&c=Zm9vYmFyLWNvZGU_-x"
		if sealed {
			u += "&k=" + base64.RawURLEncoding.EncodeToString(kp.Public[:])
		}
		if s != u {
			t.Fatalf("link\n%s\nwant\n%s", s, u)
		}
		l, err := phoneclient.ParsePairingLink(s)
		if err != nil {
			t.Fatal(err)
		}
		if l.Root != root || l.Code != "Zm9vYmFyLWNvZGU_-x" || (l.HomeKey != nil) != sealed || sealed && *l.HomeKey != kp.Public {
			t.Fatalf("parsed %+v", l)
		}
	}
}

func TestParseFlags(t *testing.T) {
	tests := []struct {
		args []string
		pos  []string
		sock string
	}{
		{[]string{"d_1", "-socket", "/s"}, []string{"d_1"}, "/s"},
		{[]string{"-socket", "/s", "d_1"}, []string{"d_1"}, "/s"},
		{[]string{"--socket=/s"}, nil, "/s"},
		{nil, nil, ""},
	}
	for _, tt := range tests {
		fs := newFlagSet()
		sock := fs.String("socket", "", "")
		pos, err := parseFlags(fs, tt.args)
		if err != nil || strings.Join(pos, ",") != strings.Join(tt.pos, ",") || *sock != tt.sock {
			t.Errorf("%v: %v %v %q", tt.args, pos, err, *sock)
		}
	}
}

// fakeSender records what the notifier queues.
type fakeSender struct {
	calls  []push.IncomingCall
	devs   [][]push.Device
	sms    []string
	missed []string
}

func (f *fakeSender) SendIncomingCall(_ context.Context, c push.IncomingCall, d []push.Device) error {
	f.calls, f.devs = append(f.calls, c), append(f.devs, d)
	return nil
}

func (f *fakeSender) SendSMS(_ context.Context, m push.SMS, d push.Device, badge int) error {
	f.sms = append(f.sms, fmt.Sprintf("%s|%s|%s|%d|%s|%d|%s", m.ID, m.Peer, m.Body, m.TS, d.ID, badge, d.BundleID))
	return nil
}

func (f *fakeSender) SendMissedCall(_ context.Context, c push.MissedCall, d push.Device, badge int) error {
	f.missed = append(f.missed, fmt.Sprintf("%s|%s|%d|%s|%d", c.CallID, c.Peer, c.StartTS, d.ID, badge))
	return nil
}

func TestNotifierMapping(t *testing.T) {
	f := &fakeSender{}
	n := &notifier{sender: f, log: slog.New(slog.DiscardHandler)}
	key := bytes.Repeat([]byte{7}, 32)
	targets := []core.PushTarget{
		{DeviceID: "d_a", APNsToken: "aa", VoIPToken: "vv", PushEnv: "sandbox", BundleID: "com.example.simlink", PushKey: key, Badge: 3},
		{DeviceID: "d_b", Badge: 3},
	}
	ctx := context.Background()
	n.NotifyIncomingCall(ctx, store.Call{ID: "c1", Peer: "+8613800138000", StartTS: 42}, targets)
	n.NotifySMS(ctx, store.Message{ID: "m1", Peer: "12345", Body: "hi", TS: 7}, targets)
	n.NotifyMissedCall(ctx, store.Call{ID: "c2", Peer: "", StartTS: 9}, targets)

	if len(f.calls) != 1 || f.calls[0] != (push.IncomingCall{CallID: "c1", From: "+8613800138000", TS: 42}) || len(f.devs[0]) != 2 {
		t.Fatalf("incoming: %+v %+v", f.calls, f.devs)
	}
	d := f.devs[0][0]
	if d.ID != "d_a" || d.APNsToken != "aa" || d.VoIPToken != "vv" || d.PushEnv != "sandbox" || !bytes.Equal(d.PushKey, key) {
		t.Fatalf("device: %+v", d)
	}
	if strings.Join(f.sms, ";") != "m1|12345|hi|7|d_a|3|com.example.simlink;m1|12345|hi|7|d_b|3|" {
		t.Fatalf("sms: %v", f.sms)
	}
	if strings.Join(f.missed, ";") != "c2||9|d_a|3;c2||9|d_b|3" {
		t.Fatalf("missed: %v", f.missed)
	}
}

func TestDeliveryLog(t *testing.T) {
	l := newDeliveryLog(3)
	for i := range 5 {
		l.add(push.Delivery{Kind: push.KindAlert, Type: "sms", Ref: fmt.Sprint(i), Result: push.Result{Outcome: push.OutcomeDryRun}})
	}
	l.add(push.Delivery{Kind: push.KindVoIP, Type: "call", Ref: "c", Skipped: "no voip_token"})
	got := l.snapshot()
	if len(got) != 3 || got[0].Ref != "3" || got[1].Outcome != "dry-run" || got[2].Skipped == "" || got[2].Outcome != "" {
		t.Fatalf("%+v", got)
	}
}

func newFlagSet() *flag.FlagSet {
	fs := flag.NewFlagSet("test", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	return fs
}

// Pairing attempts are limited per source (core: 5 a minute), except
// under -dev-admin, where anyone on the LAN listener can mint pairing
// codes anyway and simulator, UI and interop runs pair a fresh device per
// test (scripts/interop.sh), as they do against the Python mock.
func TestPairingLimitLiftedUnderDevAdmin(t *testing.T) {
	for _, devAdmin := range []bool{false, true} {
		t.Run(fmt.Sprintf("dev-admin=%v", devAdmin), func(t *testing.T) {
			var args []string
			if devAdmin {
				args = append(args, "-dev-admin")
			}
			d := startDaemon(t, simConfigFile(t, shortDir(t)), args...)
			paired, limited := 0, 0
			for i := range 8 {
				var pair struct {
					Code string `json:"code"`
				}
				if code := adminPost(t, d.info.AdminSocket, "/admin/pair?mode=lan", "", &pair); code != 201 || pair.Code == "" {
					t.Fatalf("pairing code: %d", code)
				}
				body := fmt.Sprintf(`{"code": %q, "device_name": "p%d"}`, pair.Code, i)
				resp, err := http.Post("http://"+d.info.LANAddr+"/v1/pair", "application/json", strings.NewReader(body))
				if err != nil {
					t.Fatal(err)
				}
				resp.Body.Close()
				switch resp.StatusCode {
				case http.StatusOK:
					paired++
				case http.StatusTooManyRequests:
					limited++
				default:
					t.Fatalf("pair %d: HTTP %d", i, resp.StatusCode)
				}
			}
			want := 5
			if devAdmin {
				want = 8
			}
			if paired != want || paired+limited != 8 {
				t.Fatalf("paired %d, rate limited %d; want %d paired", paired, limited, want)
			}
		})
	}
}

// notifySocket stands in for the socket systemd or podman passes in
// $NOTIFY_SOCKET.
func notifySocket(t *testing.T) *net.UnixConn {
	t.Helper()
	sock := filepath.Join(shortDir(t), "notify.sock")
	c, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: sock, Net: "unixgram"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	t.Setenv("NOTIFY_SOCKET", sock)
	return c
}

func readNotify(c *net.UnixConn, wait time.Duration) (string, error) {
	_ = c.SetReadDeadline(time.Now().Add(wait))
	b := make([]byte, 256)
	n, err := c.Read(b)
	return string(b[:n]), err
}

// TestDaemonNotifiesReady: the daemon reports READY=1 once it is serving,
// without waiting for a module that is not plugged in, and STOPPING=1 when
// it shuts down. A start that fails reports nothing, so systemd (and
// podman auto-update with Notify=true) sees the failure.
func TestDaemonNotifiesReady(t *testing.T) {
	ns := notifySocket(t)
	dir := shortDir(t)
	cfg := writeConfig(t, fmt.Sprintf(`{"data_dir": %q, "admin_socket": %q,
		"modem": {"kind": "ec20", "at_path": %q, "pcm_path": %q},
		"lan": {"enabled": true, "listen": "127.0.0.1:0"}}`,
		filepath.Join(dir, "data"), filepath.Join(dir, "admin.sock"), filepath.Join(dir, "no-at"), filepath.Join(dir, "no-pcm")))
	d := startDaemon(t, cfg)
	if got, err := readNotify(ns, 5*time.Second); err != nil || got != "READY=1" {
		t.Fatalf("ready: %q %v", got, err)
	}
	if code := adminGet(t, d.info.AdminSocket, "/admin/status", nil); code != http.StatusOK {
		t.Fatalf("status %d after READY", code)
	}
	d.stop()
	if got, err := readNotify(ns, 5*time.Second); err != nil || got != "STOPPING=1" {
		t.Fatalf("stopping: %q %v", got, err)
	}

	// The LAN port is taken: the start fails and READY never comes.
	busy, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()
	dir2 := shortDir(t)
	cfg2 := writeConfig(t, fmt.Sprintf(`{"data_dir": %q, "admin_socket": %q, "modem": {"kind": "sim"},
		"lan": {"enabled": true, "listen": %q}}`, filepath.Join(dir2, "data"), filepath.Join(dir2, "admin.sock"), busy.Addr().String()))
	if _, err := cli(t, "run", "-config", cfg2); err == nil || !strings.Contains(err.Error(), "lan listener") {
		t.Fatalf("start with a busy port: %v", err)
	}
	if got, err := readNotify(ns, 300*time.Millisecond); err == nil {
		t.Fatalf("failed start notified %q", got)
	}
}
