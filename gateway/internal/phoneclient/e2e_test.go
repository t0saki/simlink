package phoneclient_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/edge"
	"simlink/gateway/internal/httpapi"
	"simlink/gateway/internal/link"
	"simlink/gateway/internal/modem/sim"
	"simlink/gateway/internal/mux"
	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/phoneclient"
	"simlink/gateway/internal/seal"
	"simlink/gateway/internal/sealed"
	"simlink/gateway/internal/store"
)

// The whole chain in one process: phoneclient -> edge (plain HTTP, tls
// off) -> link -> sealed -> httpapi -> core on a temporary SQLite store
// with the simulated modem.

const (
	phoneSecret = "phone-secret-0123456789abcdef0123456789"
	homeSecret  = "home-secret-0123456789abcdef0123456789abcdef0123456789abcdef"
)

// swap lets a test restart the sealed layer under a running link.
type swap struct{ p atomic.Pointer[sealed.Server] }

func (s *swap) ServeUnary(ctx context.Context, ip string, req []byte) ([]byte, bool) {
	return s.p.Load().ServeUnary(ctx, ip, req)
}
func (s *swap) ServeEvents(ctx context.Context, st mux.StreamConn) { s.p.Load().ServeEvents(ctx, st) }
func (s *swap) ServeCallStream(ctx context.Context, st mux.StreamConn) {
	s.p.Load().ServeCallStream(ctx, st)
}

// counter counts the requests the API handler actually runs, by path.
type counter struct {
	mu sync.Mutex
	n  map[string]int
}

func (c *counter) wrap(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c.mu.Lock()
		c.n[r.Method+" "+r.URL.Path]++
		c.mu.Unlock()
		h.ServeHTTP(w, r)
	})
}

func (c *counter) get(k string) int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.n[k]
}

// conns records the link's TCP connections so a test can cut them.
type conns struct {
	mu   sync.Mutex
	list []net.Conn
}

func (c *conns) dial(ctx context.Context, network, addr string) (net.Conn, error) {
	var d net.Dialer
	conn, err := d.DialContext(ctx, network, addr)
	if err == nil {
		c.mu.Lock()
		c.list = append(c.list, conn)
		c.mu.Unlock()
	}
	return conn, err
}

func (c *conns) cutAll() {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, conn := range c.list {
		conn.Close()
	}
	c.list = nil
}

type env struct {
	t       *testing.T
	ctx     context.Context
	svc     *core.Service
	sim     *sim.Sim
	homeKey noise.KeyPair
	api     http.Handler
	count   *counter
	sealed  swap
	calls   callconn.Handler
	edge    *edge.Server
	edgeSrv *httptest.Server
	link    *link.Link
	conns   *conns
	root    string
	opts    phoneclient.Options
}

// echoCalls is a trivial call handler: every message comes back.
func echoCalls(ctx context.Context, c callconn.Conn) {
	defer c.Close(1000, "")
	for {
		m, err := c.Recv(ctx)
		if err != nil {
			return
		}
		if err := c.Send(ctx, m); err != nil {
			return
		}
	}
}

func newEnv(t *testing.T) *env {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	e := &env{t: t, ctx: ctx, count: &counter{n: map[string]int{}}, conns: &conns{}}

	st, err := store.Open(ctx, t.TempDir()+"/simlink.db")
	if err != nil {
		t.Fatal(err)
	}
	e.sim = sim.New(sim.Options{TimeScale: 0.01, ScanInterval: -1})
	e.svc, err = core.New(ctx, core.Deps{Store: st, Modem: e.sim}, core.Config{})
	if err != nil {
		t.Fatal(err)
	}
	runDone := make(chan struct{})
	go func() { e.svc.Run(ctx); close(runDone) }()

	e.homeKey, _ = noise.GenerateKeyPair()
	e.api = e.count.wrap(httpapi.New(e.svc, httpapi.Options{Keepalive: 300 * time.Millisecond}))
	e.calls = callconn.HandlerFunc(echoCalls)
	e.restartSealed()
	e.svc.SetUnpairHook(func(id string, key []byte) { e.sealed.p.Load().DropKey(key) })

	e.edge, err = edge.New(edge.Config{
		PhoneSecret:  edge.HashSecret(phoneSecret),
		HomeSecret:   edge.HashSecret(homeSecret),
		UnaryTimeout: 3 * time.Second,
	})
	if err != nil {
		t.Fatal(err)
	}
	e.edgeSrv = httptest.NewServer(e.edge)
	e.root = e.edgeSrv.URL + "/a/" + phoneSecret
	e.opts = phoneclient.Options{HTTPClient: e.edgeSrv.Client(), RequestTimeout: 10 * time.Second}

	e.link, err = link.New(link.Config{
		URL:         "ws://" + strings.TrimPrefix(e.edgeSrv.URL, "http://") + "/a/" + homeSecret + "/h",
		Conns:       2,
		MinBackoff:  50 * time.Millisecond,
		MaxBackoff:  200 * time.Millisecond,
		DialContext: e.conns.dial,
		Unary:       &e.sealed,
		Events:      &e.sealed,
		Call:        &e.sealed,
	})
	if err != nil {
		t.Fatal(err)
	}
	linkDone := make(chan struct{})
	go func() { e.link.Run(ctx); close(linkDone) }()
	e.waitConnected(2)

	t.Cleanup(func() {
		cancel()
		<-linkDone
		sctx, scancel := context.WithTimeout(context.Background(), 5*time.Second)
		e.edge.Shutdown(sctx)
		scancel()
		e.edgeSrv.CloseClientConnections()
		e.edgeSrv.Close()
		<-runDone
		e.sim.Close()
		st.Close()
	})
	return e
}

func (e *env) restartSealed() {
	s, err := sealed.New(sealed.Config{Static: e.homeKey, Handler: e.api, Devices: e.svc, Calls: e.calls})
	if err != nil {
		e.t.Fatal(err)
	}
	e.sealed.p.Store(s)
}

func (e *env) waitConnected(n int) {
	e.t.Helper()
	ctx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
	defer cancel()
	if err := e.link.WaitConnected(ctx, n); err != nil {
		e.t.Fatalf("link: %v (stats %+v)", err, e.link.Stats())
	}
	for e.edge.HomeConnections() < n {
		select {
		case <-ctx.Done():
			e.t.Fatalf("edge sees %d home connections", e.edge.HomeConnections())
		case <-time.After(10 * time.Millisecond):
		}
	}
}

func (e *env) pairingLink() phoneclient.PairingLink {
	e.t.Helper()
	code, _, err := e.svc.CreatePairingCode(e.ctx)
	if err != nil {
		e.t.Fatal(err)
	}
	pub := e.homeKey.Public
	return phoneclient.PairingLink{Root: e.root, Code: code, HomeKey: &pub}
}

func (e *env) pair(name string) *phoneclient.Client {
	e.t.Helper()
	// Through the text form, as a scanned QR code would be.
	l, err := phoneclient.ParsePairingLink(e.pairingLink().String())
	if err != nil {
		e.t.Fatal(err)
	}
	c, err := phoneclient.Pair(e.ctx, l, name, e.opts)
	if err != nil {
		e.t.Fatal(err)
	}
	return c
}

func mustDo(t *testing.T, c *phoneclient.Client, method, path string, body any, want int) *phoneclient.Response {
	t.Helper()
	var b []byte
	if body != nil {
		b, _ = json.Marshal(body)
	}
	resp, err := c.Do(context.Background(), method, path, b)
	if err != nil {
		t.Fatalf("%s %s: %v", method, path, err)
	}
	if resp.Status != want {
		t.Fatalf("%s %s: status %d, want %d: %s", method, path, resp.Status, want, resp.Body)
	}
	return resp
}

func TestE2EPairAndRequests(t *testing.T) {
	e := newEnv(t)
	c := e.pair("e2e phone")
	creds := c.Credentials()
	id, ok, err := e.svc.DeviceIDByStaticKey(e.ctx, creds.DeviceKey.Public[:])
	if err != nil || !ok || id != creds.DeviceID {
		t.Fatalf("device key not registered: %q %v %v", id, ok, err)
	}

	var status map[string]any
	if err := mustDo(t, c, "GET", "/v1/status", nil, 200).JSON(&status); err != nil {
		t.Fatal(err)
	}
	if _, ok := status["modem"]; !ok {
		t.Errorf("status %v", status)
	}
	mustDo(t, c, "GET", "/v1/config", nil, 200)
	mustDo(t, c, "GET", "/v1/sync?since=0", nil, 200)
	// Inner errors come through as statuses, not transport errors.
	mustDo(t, c, "GET", "/v1/nope", nil, 404)
	mustDo(t, c, "POST", "/v1/messages", map[string]any{"to": "x", "body": "a", "client_id": "c-1"}, 400)

	// 16 concurrent requests share one session: exactly one more handshake.
	before := e.sealed.p.Load().Sessions()
	var wg sync.WaitGroup
	errs := make(chan error, 16)
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			resp, err := c.Do(context.Background(), "GET", "/v1/status", nil)
			if err == nil && resp.Status != 200 {
				err = errors.New(string(resp.Body))
			}
			errs <- err
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	if after := e.sealed.p.Load().Sessions(); after != before {
		t.Errorf("sessions %d -> %d: concurrent requests did not share the session", before, after)
	}

	// Sending works end to end.
	mustDo(t, c, "POST", "/v1/messages", map[string]any{"to": "+8613800138000", "body": "hello", "client_id": "c-2"}, 201)
	waitFor(t, "the SMS to go out", func() bool { return len(e.sim.Sent()) == 1 })

	// Unpairing over the sealed channel locks the key out at once.
	mustDo(t, c, "DELETE", "/v1/device", nil, 204)
	mustDo(t, c, "GET", "/v1/status", nil, 401)
}

func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestE2EEventStream(t *testing.T) {
	e := newEnv(t)
	c := e.pair("events")
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	stream, err := c.Events(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	ev, err := stream.Next()
	if err != nil || ev.Comment != "connected" {
		t.Fatalf("first event %+v %v", ev, err)
	}
	// Keepalives come from home (300 ms in this test).
	sawKeepalive := false
	deadline := time.Now().Add(3 * time.Second)
	for !sawKeepalive && time.Now().Before(deadline) {
		ev, err := stream.Next()
		if err != nil {
			t.Fatal(err)
		}
		sawKeepalive = ev.IsKeepalive()
	}
	if !sawKeepalive {
		t.Fatal("no keepalive")
	}
	if _, err := e.sim.InjectSMS("+8613800138000", "测试短信", sim.SMSOptions{}); err != nil {
		t.Fatal(err)
	}
	for {
		ev, err := stream.Next()
		if err != nil {
			t.Fatalf("waiting for sync: %v", err)
		}
		if ev.Name == "sync" {
			var d struct {
				Seq json.Number `json:"seq"`
			}
			if err := json.Unmarshal([]byte(ev.Data), &d); err != nil || d.Seq == "" {
				t.Fatalf("sync data %q", ev.Data)
			}
			break
		}
	}
	// The SMS is in the sync log, readable through the sealed channel.
	resp := mustDo(t, c, "GET", "/v1/sync?since=0", nil, 200)
	if !bytes.Contains(resp.Body, []byte("测试短信")) {
		t.Errorf("sync does not contain the message: %s", resp.Body)
	}
}

func TestE2ESessionUnknownRetry(t *testing.T) {
	e := newEnv(t)
	c := e.pair("restart")
	mustDo(t, c, "GET", "/v1/status", nil, 200)
	e.restartSealed() // home's sealed layer restarts: all sessions gone
	if e.sealed.p.Load().Sessions() != 0 {
		t.Fatal("fresh layer has sessions")
	}
	mustDo(t, c, "GET", "/v1/status", nil, 200)
	if n := e.sealed.p.Load().Sessions(); n != 1 {
		t.Errorf("%d sessions after the retry", n)
	}
}

func TestE2EReplayRejected(t *testing.T) {
	e := newEnv(t)
	c := e.pair("replay")
	s, err := c.Handshake(e.ctx)
	if err != nil {
		t.Fatal(err)
	}
	n := s.Next()
	body, _ := json.Marshal(map[string]any{"to": "+8613800138000", "body": "once", "client_id": "replay-1"})
	req, err := c.SealRequest(s, n, "POST", "/v1/messages", body)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := c.PostRelay(e.ctx, "x", req)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := c.OpenResponse(s, n, raw)
	if err != nil || resp.Status != 201 {
		t.Fatalf("first: %v %+v", err, resp)
	}
	// The edge (or anyone on the path) replays the same bytes.
	raw, err = c.PostRelay(e.ctx, "x", req)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(raw, []byte{0x00}) {
		t.Fatalf("replay answered %x", raw)
	}
	if _, err := c.OpenResponse(s, n, raw); !errors.Is(err, seal.ErrSessionUnknown) {
		t.Fatalf("replay decoded as %v", err)
	}
	if got := e.count.get("POST /v1/messages"); got != 1 {
		t.Fatalf("handler ran %d times", got)
	}
	waitFor(t, "the SMS to go out", func() bool { return len(e.sim.Sent()) == 1 })
	time.Sleep(100 * time.Millisecond)
	if len(e.sim.Sent()) != 1 {
		t.Fatal("sent twice")
	}
}

func get(t *testing.T, client *http.Client, method, url string, body io.Reader) (*http.Response, []byte) {
	t.Helper()
	req, _ := http.NewRequest(method, url, body)
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp, b
}

func TestE2EBlandNotFound(t *testing.T) {
	e := newEnv(t)
	client := e.edgeSrv.Client()
	ref, refBody := get(t, client, "GET", e.edgeSrv.URL+"/no/such/page", nil)
	if ref.StatusCode != 404 {
		t.Fatalf("status %d", ref.StatusCode)
	}
	probes := []struct{ method, path string }{
		{"POST", "/a/wrong-secret/x"},
		{"POST", "/a/" + homeSecret + "/x"}, // the home secret is not a phone root
		{"GET", "/a/" + phoneSecret + "/x"}, // wrong method
		{"GET", "/a/" + phoneSecret + "/e"},
		{"GET", "/a/" + phoneSecret + "/c"}, // not a WebSocket upgrade
		{"POST", "/a/" + phoneSecret + "/z"},
		{"POST", "/a/" + phoneSecret + "/x/more"},
		{"GET", "/a/" + phoneSecret + "/h"},
		{"GET", "/a/wrong/h"},
		{"GET", "/"},
	}
	for _, p := range probes {
		resp, body := get(t, client, p.method, e.edgeSrv.URL+p.path, strings.NewReader("x"))
		if resp.StatusCode != 404 || !bytes.Equal(body, refBody) {
			t.Errorf("%s %s: %d %q", p.method, p.path, resp.StatusCode, body)
		}
		for k := range resp.Header {
			if k == "Date" {
				continue
			}
			if resp.Header.Get(k) != ref.Header.Get(k) {
				t.Errorf("%s %s: header %s differs", p.method, p.path, k)
			}
		}
		if len(resp.Header) != len(ref.Header) {
			t.Errorf("%s %s: headers %v vs %v", p.method, p.path, resp.Header, ref.Header)
		}
	}
}

func TestE2EUnknownDeviceOnEventsAndCalls(t *testing.T) {
	e := newEnv(t)
	stranger, _ := noise.GenerateKeyPair()
	pub := e.homeKey.Public
	c, err := phoneclient.New(phoneclient.Credentials{Root: e.root, HomeKey: &pub, DeviceKey: &stranger}, e.opts)
	if err != nil {
		t.Fatal(err)
	}
	// x: a session is granted, but only pairing works through it.
	mustDo(t, c, "GET", "/v1/status", nil, 401)
	// e: home closes the stream; the edge answers 503 (not 401).
	_, err = c.Events(e.ctx)
	var re *phoneclient.RelayError
	if !errors.As(err, &re) || re.Status != 503 || re.Offline {
		t.Fatalf("events: %v", err)
	}
	// c: closed with a policy code before any handshake answer.
	_, err = c.Call(e.ctx)
	if code := phoneclient.CloseCode(err); code != sealed.CloseUnknownDevice {
		t.Fatalf("call: %v (code %d)", err, code)
	}
}

func TestE2EHomeOffline(t *testing.T) {
	e := newEnv(t)
	// A second edge that home never connects to.
	other, err := edge.New(edge.Config{PhoneSecret: edge.HashSecret(phoneSecret), HomeSecret: edge.HashSecret(homeSecret)})
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(other)
	defer srv.Close()
	pub := e.homeKey.Public
	kp, _ := noise.GenerateKeyPair()
	c, _ := phoneclient.New(phoneclient.Credentials{Root: srv.URL + "/a/" + phoneSecret, HomeKey: &pub, DeviceKey: &kp}, e.opts)

	_, err = c.Do(e.ctx, "GET", "/v1/status", nil)
	var re *phoneclient.RelayError
	if !errors.As(err, &re) || re.Status != 503 || !re.Offline {
		t.Fatalf("x: %v", err)
	}
	_, err = c.Events(e.ctx)
	if !errors.As(err, &re) || re.Status != 503 || !re.Offline {
		t.Fatalf("e: %v", err)
	}
	_, err = c.Call(e.ctx)
	if code := phoneclient.CloseCode(err); code != edge.CloseHomeOffline {
		t.Fatalf("c: %v (code %d)", err, code)
	}
}

func TestE2ECallEcho(t *testing.T) {
	e := newEnv(t)
	c := e.pair("caller")
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	cc, err := c.Call(ctx)
	if err != nil {
		t.Fatal(err)
	}
	// The call took a connection of its own; home dials a spare.
	waitFor(t, "a spare connection", func() bool {
		s := e.link.Stats()
		return s.Calls == 1 && s.Connected == 3
	})
	ctrl, _ := seal.MarshalControl(map[string]any{"t": "ping", "n": 17})
	msgs := [][]byte{ctrl}
	for i := 0; i < 50; i++ {
		msgs = append(msgs, seal.EncodeAudio(uint32(i), bytes.Repeat([]byte{0xFF}, 160)))
	}
	go func() {
		for _, m := range msgs {
			if err := cc.Send(ctx, m); err != nil {
				return
			}
		}
	}()
	for i, want := range msgs {
		got, err := cc.Recv(ctx)
		if err != nil {
			t.Fatalf("message %d: %v", i, err)
		}
		if !bytes.Equal(got, want) {
			t.Fatalf("message %d differs", i)
		}
	}
	// Requests keep working while the call runs.
	mustDo(t, c, "GET", "/v1/status", nil, 200)
	cc.Close(1000, "")
	waitFor(t, "the call to end on the gateway", func() bool { return e.link.Stats().Calls == 0 })
}

func TestE2EHomeDropEndsPhoneStreamsAndReconnects(t *testing.T) {
	e := newEnv(t)
	c := e.pair("dropper")
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	stream, err := c.Events(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	cc, err := c.Call(ctx)
	if err != nil {
		t.Fatal(err)
	}
	streamEnded := make(chan time.Time, 1)
	go func() {
		for {
			if _, err := stream.Next(); err != nil {
				streamEnded <- time.Now()
				return
			}
		}
	}()
	callEnded := make(chan time.Time, 1)
	go func() {
		for {
			if _, err := cc.Recv(ctx); err != nil {
				callEnded <- time.Now()
				return
			}
		}
	}()
	time.Sleep(200 * time.Millisecond)

	cut := time.Now()
	e.conns.cutAll() // home's side of every connection dies
	for name, ch := range map[string]chan time.Time{"event stream": streamEnded, "call": callEnded} {
		select {
		case at := <-ch:
			if d := at.Sub(cut); d > 5*time.Second {
				t.Errorf("%s ended %v after the drop", name, d)
			}
		case <-time.After(6 * time.Second):
			t.Fatalf("%s still open 6 s after the drop", name)
		}
	}
	// Home reconnects and everything works again.
	e.waitConnected(2)
	mustDo(t, c, "GET", "/v1/status", nil, 200)
	stream2, err := c.Events(ctx)
	if err != nil {
		t.Fatal(err)
	}
	stream2.Close()
}

// Plaintext mode against a LAN gateway: no edge, no Noise, bearer tokens.
func TestPlaintextLAN(t *testing.T) {
	e := newEnv(t)
	lan := httptest.NewServer(e.api)
	defer lan.Close()
	code, _, err := e.svc.CreatePairingCode(e.ctx)
	if err != nil {
		t.Fatal(err)
	}
	l, err := phoneclient.ParsePairingLink(phoneclient.PairingLink{Root: lan.URL, Code: code}.String())
	if err != nil {
		t.Fatal(err)
	}
	c, err := phoneclient.Pair(e.ctx, l, "lan phone", phoneclient.Options{})
	if err != nil {
		t.Fatal(err)
	}
	if c.Credentials().Sealed() || c.Credentials().Token == "" {
		t.Fatalf("credentials %+v", c.Credentials())
	}
	mustDo(t, c, "GET", "/v1/status", nil, 200)
	ctx, cancel := context.WithTimeout(e.ctx, 10*time.Second)
	defer cancel()
	stream, err := c.Events(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	if ev, err := stream.Next(); err != nil || ev.Comment != "connected" {
		t.Fatalf("%+v %v", ev, err)
	}
	if ev, err := stream.Next(); err != nil || !ev.IsKeepalive() {
		t.Fatalf("%+v %v", ev, err)
	}
	bad, _ := phoneclient.New(phoneclient.Credentials{Root: lan.URL, Token: "nope"}, phoneclient.Options{})
	mustDo(t, bad, "GET", "/v1/status", nil, 401)
}
