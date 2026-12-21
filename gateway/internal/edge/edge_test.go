package edge

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"simlink/gateway/internal/mux"
)

const (
	testPhoneSecret = "phone-0123456789abcdef0123456789abcdef"
	testHomeSecret  = "home-0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
)

// logBuffer collects the access log so tests can check what it holds.
type logBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *logBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *logBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

type harness struct {
	t    *testing.T
	srv  *Server
	http *httptest.Server
	root string
	log  *logBuffer
}

func newHarness(t *testing.T, tweak func(*Config)) *harness {
	t.Helper()
	lb := &logBuffer{}
	cfg := Config{
		PhoneSecret: HashSecret(testPhoneSecret),
		HomeSecret:  HashSecret(testHomeSecret),
		Logger:      slog.New(slog.NewTextHandler(lb, &slog.HandlerOptions{Level: slog.LevelDebug})),
	}
	if tweak != nil {
		tweak(&cfg)
	}
	s, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	h := &harness{t: t, srv: s, http: httptest.NewServer(s), log: lb}
	h.root = h.http.URL + "/a/" + testPhoneSecret
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		s.Shutdown(ctx)
		h.http.CloseClientConnections()
		h.http.Close()
	})
	return h
}

// home dials in like internal/link does and returns the home session.
func (h *harness) home() *mux.Session {
	h.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	before := h.srv.HomeConnections()
	ws, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(h.http.URL, "http")+"/a/"+testHomeSecret+"/h", nil)
	if err != nil {
		h.t.Fatal(err)
	}
	ws.SetReadLimit(mux.DefaultMaxFrame)
	sess := mux.NewSession(mux.WebSocket(ws), mux.RoleHome, mux.Config{})
	h.t.Cleanup(func() { sess.Close(); sess.Wait() })
	deadline := time.Now().Add(5 * time.Second)
	for h.srv.HomeConnections() <= before {
		if time.Now().After(deadline) {
			h.t.Fatal("home connection not registered")
		}
		time.Sleep(5 * time.Millisecond)
	}
	return sess
}

// serveHome answers every x stream with f(body) and closes it.
func serveHome(sess *mux.Session, f func(st *mux.Stream, body []byte) []byte) {
	go func() {
		for {
			st, err := sess.Accept(context.Background())
			if err != nil {
				return
			}
			go func() {
				defer st.Close(0)
				body, err := st.Read(context.Background())
				if err != nil {
					return
				}
				if resp := f(st, body); resp != nil {
					st.Write(context.Background(), resp)
				}
			}()
		}
	}()
}

func post(t *testing.T, url string, body []byte) (*http.Response, []byte) {
	t.Helper()
	resp, err := http.Post(url, "application/octet-stream", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp, b
}

func TestSplitPath(t *testing.T) {
	cases := []struct {
		path, entry, secret string
		ok                  bool
	}{
		{"/a/s3cret/x", "x", "s3cret", true},
		{"/a/s3cret/h", "h", "s3cret", true},
		{"/a/s3cret/", "", "s3cret", true},
		{"/a/s3cret", "", "", false},
		{"/a//x", "", "", false},
		{"/a/s/x/y", "", "", false},
		{"/b/s/x", "", "", false},
		{"/", "", "", false},
		{"/a/" + strings.Repeat("s", 513) + "/x", "", "", false},
	}
	for _, c := range cases {
		e, s, ok := splitPath(c.path)
		if ok != c.ok || e != c.entry || s != c.secret {
			t.Errorf("%q: %q %q %v", c.path, e, s, ok)
		}
	}
}

func TestSecretHashes(t *testing.T) {
	h := HashSecret("abc")
	p, err := ParseSecretHash(h.String())
	if err != nil || p != h {
		t.Fatal(err)
	}
	if !h.matches("abc") || h.matches("abd") || h.matches("") {
		t.Error("matching")
	}
	for _, bad := range []string{"", "zz", strings.Repeat("a", 63)} {
		if _, err := ParseSecretHash(bad); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
	if _, err := New(Config{PhoneSecret: h}); err == nil {
		t.Error("missing home secret accepted")
	}
	if _, err := New(Config{PhoneSecret: h, HomeSecret: h}); err == nil {
		t.Error("equal secrets accepted")
	}
}

func TestUnaryRelay(t *testing.T) {
	h := newHarness(t, nil)
	home := h.home()
	var gotIP string
	var mu sync.Mutex
	serveHome(home, func(st *mux.Stream, body []byte) []byte {
		mu.Lock()
		gotIP = st.RemoteIP()
		mu.Unlock()
		if st.Kind() != mux.KindUnary {
			t.Errorf("kind %v", st.Kind())
		}
		return append([]byte("echo:"), body...)
	})
	body := bytes.Repeat([]byte{0, 1, 2, 0xFF}, 1000)
	resp, b := post(t, h.root+"/x", body)
	if resp.StatusCode != 200 || !bytes.Equal(b, append([]byte("echo:"), body...)) {
		t.Fatalf("status %d, %d bytes", resp.StatusCode, len(b))
	}
	if resp.Header.Get("Content-Type") != "application/octet-stream" {
		t.Errorf("content type %q", resp.Header.Get("Content-Type"))
	}
	mu.Lock()
	if gotIP != "127.0.0.1" {
		t.Errorf("remote ip %q", gotIP)
	}
	mu.Unlock()
	// The access log has sizes and the entry, never the payload.
	log := h.log.String()
	if !strings.Contains(log, "entry=x") || !strings.Contains(log, "in=4000") || strings.Contains(log, "echo:") {
		t.Errorf("log:\n%s", log)
	}
	if strings.Contains(log, testPhoneSecret) || strings.Contains(log, testHomeSecret) {
		t.Error("secret in log")
	}
}

func TestUnaryErrors(t *testing.T) {
	h := newHarness(t, func(c *Config) {
		c.MaxBody = 100
		c.UnaryTimeout = 200 * time.Millisecond
	})
	// No home yet.
	resp, _ := post(t, h.root+"/x", []byte("hi"))
	if resp.StatusCode != 503 || resp.Header.Get("X-Relay") != "offline" {
		t.Fatalf("offline: %d %q", resp.StatusCode, resp.Header.Get("X-Relay"))
	}
	home := h.home()
	serveHome(home, func(st *mux.Stream, body []byte) []byte {
		switch string(body) {
		case "slow":
			time.Sleep(time.Second)
			return []byte("late")
		case "refuse":
			return nil // close without an answer
		}
		return body
	})
	cases := []struct {
		name   string
		body   []byte
		status int
	}{
		{"ok", []byte("fine"), 200},
		{"too large", bytes.Repeat([]byte("x"), 101), 413},
		{"timeout", []byte("slow"), 504},
		{"refused", []byte("refuse"), 503},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			resp, _ := post(t, h.root+"/x", c.body)
			if resp.StatusCode != c.status {
				t.Fatalf("status %d", resp.StatusCode)
			}
			if c.status != 200 && resp.Header.Get("X-Relay") != "" {
				t.Errorf("X-Relay %q with home online", resp.Header.Get("X-Relay"))
			}
		})
	}
	// Chunked upload without a length is capped too.
	pr, pw := io.Pipe()
	go func() { pw.Write(bytes.Repeat([]byte("y"), 500)); pw.Close() }()
	r, err := http.Post(h.root+"/x", "application/octet-stream", pr)
	if err != nil {
		t.Fatal(err)
	}
	r.Body.Close()
	if r.StatusCode != 413 {
		t.Errorf("chunked: %d", r.StatusCode)
	}
}

func TestRateLimits(t *testing.T) {
	h := newHarness(t, func(c *Config) {
		c.RatePerMinute = 3
		c.MaxStreamsPerSource = 1
	})
	home := h.home()
	serveHome(home, func(st *mux.Stream, body []byte) []byte { return body })
	for i := 0; i < 3; i++ {
		if resp, _ := post(t, h.root+"/x", []byte("a")); resp.StatusCode != 200 {
			t.Fatalf("request %d: %d", i, resp.StatusCode)
		}
	}
	if resp, _ := post(t, h.root+"/x", []byte("a")); resp.StatusCode != 429 {
		t.Fatalf("4th request: %d", resp.StatusCode)
	}
	// 404s for wrong secrets are not 429 (a scanner learns nothing).
	if resp, _ := post(t, h.http.URL+"/a/nope/x", nil); resp.StatusCode != 404 {
		t.Fatalf("wrong secret: %d", resp.StatusCode)
	}
}

func TestStreamLimit(t *testing.T) {
	lim := newLimiter(600, 2, time.Now)
	if !lim.acquireStream("192.0.2.1") || !lim.acquireStream("192.0.2.1") {
		t.Fatal("first two refused")
	}
	if lim.acquireStream("192.0.2.1") {
		t.Fatal("third stream allowed")
	}
	if !lim.acquireStream("192.0.2.2") {
		t.Fatal("other source refused")
	}
	lim.releaseStream("192.0.2.1")
	if !lim.acquireStream("192.0.2.1") {
		t.Fatal("slot not released")
	}
	// IPv6 sources share a /64.
	if !lim.acquireStream("2001:db8::1") || !lim.acquireStream("2001:db8::2") || lim.acquireStream("2001:db8::ffff") {
		t.Error("IPv6 /64 grouping")
	}
	if !lim.acquireStream("2001:db8:0:1::1") {
		t.Error("other /64 refused")
	}
}

func TestRateRefill(t *testing.T) {
	now := time.Unix(1000, 0)
	lim := newLimiter(60, 8, func() time.Time { return now })
	for i := 0; i < 60; i++ {
		if !lim.allow("198.51.100.1") {
			t.Fatalf("request %d refused", i)
		}
	}
	if lim.allow("198.51.100.1") {
		t.Fatal("over budget")
	}
	now = now.Add(2 * time.Second) // 1 token per second
	if !lim.allow("198.51.100.1") || !lim.allow("198.51.100.1") || lim.allow("198.51.100.1") {
		t.Error("refill")
	}
	// Idle full buckets are swept.
	now = now.Add(5 * time.Minute)
	lim.allow("198.51.100.2")
	if _, ok := lim.sources["198.51.100.1"]; ok {
		t.Error("idle source kept")
	}
}

func openEvents(t *testing.T, url string, body []byte) (*http.Response, error) {
	req, _ := http.NewRequest("POST", url, bytes.NewReader(body))
	return http.DefaultClient.Do(req)
}

func TestEventsRelay(t *testing.T) {
	h := newHarness(t, nil)
	home := h.home()
	release := make(chan struct{})
	more := make(chan []byte)
	go func() {
		st, err := home.Accept(context.Background())
		if err != nil {
			return
		}
		hello, _ := st.Read(context.Background())
		<-release // home "thinks" before accepting
		st.Write(context.Background(), append([]byte("accept:"), hello...))
		for b := range more {
			st.Write(context.Background(), b)
		}
		st.Close(0)
	}()

	got := make(chan *http.Response, 1)
	go func() {
		resp, err := openEvents(t, h.root+"/e", []byte("msg1"))
		if err != nil {
			t.Error(err)
			close(got)
			return
		}
		got <- resp
	}()
	select {
	case <-got:
		t.Fatal("headers sent before home accepted the stream")
	case <-time.After(200 * time.Millisecond):
	}
	close(release)
	resp := <-got
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	buf := make([]byte, 64)
	n, _ := io.ReadAtLeast(resp.Body, buf, len("accept:msg1"))
	if string(buf[:n]) != "accept:msg1" {
		t.Fatalf("first chunk %q", buf[:n])
	}
	// Each DATA is flushed on its own while the stream stays open.
	more <- []byte("chunk-2")
	n, _ = io.ReadAtLeast(resp.Body, buf, len("chunk-2"))
	if string(buf[:n]) != "chunk-2" {
		t.Fatalf("second chunk %q", buf[:n])
	}
	close(more)
	if rest, err := io.ReadAll(resp.Body); err != nil || len(rest) != 0 {
		t.Fatalf("clean end: %q %v", rest, err)
	}
}

func TestEventsHomeDiesDropsPhone(t *testing.T) {
	h := newHarness(t, nil)
	home := h.home()
	go func() {
		st, err := home.Accept(context.Background())
		if err != nil {
			return
		}
		st.Read(context.Background())
		st.Write(context.Background(), []byte("hello"))
	}()
	resp, err := openEvents(t, h.root+"/e", []byte("m"))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	buf := make([]byte, 5)
	io.ReadFull(resp.Body, buf)
	start := time.Now()
	home.Close()
	_, err = io.ReadAll(resp.Body)
	if err == nil {
		t.Error("the phone saw a clean end although home died")
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Errorf("phone dropped after %v", d)
	}
}

func TestEventsRefusedAndTimeout(t *testing.T) {
	h := newHarness(t, func(c *Config) { c.UnaryTimeout = 200 * time.Millisecond })
	home := h.home()
	go func() {
		for i := 0; ; i++ {
			st, err := home.Accept(context.Background())
			if err != nil {
				return
			}
			if i == 0 {
				st.Close(0) // unknown device: closed without an answer
			}
			// the second one never answers
		}
	}()
	for _, want := range []int{503, 504} {
		resp, err := openEvents(t, h.root+"/e", []byte("m"))
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != want {
			t.Errorf("got %d, want %d", resp.StatusCode, want)
		}
	}
}

func dialCall(t *testing.T, h *harness) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(h.root, "http")+"/c", nil)
	if err != nil {
		t.Fatal(err)
	}
	return ws
}

func TestCallRelay(t *testing.T) {
	h := newHarness(t, nil)
	// Home offline: the handshake completes, then 4503.
	ws := dialCall(t, h)
	_, _, err := ws.Read(context.Background())
	if websocket.CloseStatus(err) != CloseHomeOffline {
		t.Fatalf("offline: %v", err)
	}

	home := h.home()
	streams := make(chan *mux.Stream, 4)
	go func() {
		for {
			st, err := home.Accept(context.Background())
			if err != nil {
				return
			}
			streams <- st
		}
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// Messages both ways; home closes with its own code.
	ws = dialCall(t, h)
	ws.Write(ctx, websocket.MessageBinary, []byte("up-1"))
	st := <-streams
	if st.Kind() != mux.KindCall {
		t.Fatalf("kind %v", st.Kind())
	}
	if b, _ := st.Read(ctx); string(b) != "up-1" {
		t.Fatalf("home got %q", b)
	}
	st.Write(ctx, []byte("down-1"))
	if _, b, err := ws.Read(ctx); err != nil || string(b) != "down-1" {
		t.Fatalf("phone got %q %v", b, err)
	}
	st.Close(4000)
	if _, _, err := ws.Read(ctx); websocket.CloseStatus(err) != 4000 {
		t.Fatalf("close: %v", err)
	}

	// The phone closes: home sees CLOSE with the phone's code.
	ws = dialCall(t, h)
	ws.Write(ctx, websocket.MessageBinary, []byte("x"))
	st = <-streams
	st.Read(ctx)
	ws.Close(websocket.StatusNormalClosure, "")
	if _, err := st.Read(ctx); err != io.EOF {
		t.Fatalf("home read: %v", err)
	}
	if code, ok := st.RemoteCloseCode(); !ok || code != 1000 {
		t.Errorf("code %d %v", code, ok)
	}

	// Text messages are refused.
	ws = dialCall(t, h)
	ws.Write(ctx, websocket.MessageText, []byte("hello"))
	if _, _, err := ws.Read(ctx); websocket.CloseStatus(err) != websocket.StatusUnsupportedData {
		t.Fatalf("text: %v", err)
	}
	<-streams

	// Home's connection dies: the phone is dropped promptly.
	ws = dialCall(t, h)
	ws.Write(ctx, websocket.MessageBinary, []byte("x"))
	<-streams
	start := time.Now()
	home.Close()
	if _, _, err := ws.Read(ctx); err == nil || time.Since(start) > 5*time.Second {
		t.Fatalf("after home died: %v after %v", err, time.Since(start))
	}
}

func TestHomeConnectionCap(t *testing.T) {
	h := newHarness(t, func(c *Config) { c.MaxHomeConns = 1 })
	h.home()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, resp, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(h.http.URL, "http")+"/a/"+testHomeSecret+"/h", nil)
	if err == nil || resp == nil || resp.StatusCode != 503 {
		t.Fatalf("second home connection: %v", err)
	}
}

func TestShutdownEndsHomeConnections(t *testing.T) {
	h := newHarness(t, nil)
	home := h.home()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := h.srv.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	select {
	case <-home.Done():
	case <-ctx.Done():
		t.Fatal("home session survived shutdown")
	}
	if !errors.Is(home.Err(), mux.ErrConnLost) && home.Err() == nil {
		t.Fatal("no error")
	}
}
