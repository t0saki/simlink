package link

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/pem"
	"errors"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
	utls "github.com/refraction-networking/utls"

	"simlink/gateway/internal/edge"
	"simlink/gateway/internal/mux"
)

const (
	phoneSecret = "phone-0123456789abcdef0123456789abcdef"
	homeSecret  = "home-0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
)

func TestChromeSpec(t *testing.T) {
	spec, err := chromeSpec()
	if err != nil {
		t.Fatal(err)
	}
	var alpn []string
	for _, ext := range spec.Extensions {
		switch e := ext.(type) {
		case *utls.ALPNExtension:
			alpn = e.AlpnProtocols
		case *utls.ApplicationSettingsExtension, *utls.ApplicationSettingsExtensionNew:
			t.Error("ALPS extension still present")
		}
	}
	if len(alpn) != 1 || alpn[0] != "http/1.1" {
		t.Errorf("ALPN %v", alpn)
	}
	if len(spec.Extensions) < 10 {
		t.Errorf("only %d extensions: not a browser-like hello", len(spec.Extensions))
	}
}

func TestNewValidatesURL(t *testing.T) {
	for _, u := range []string{
		"https://relay.example.com/a/s/h", "wss:///a/s/h", "wss://relay.example.com/a/s/x",
		"wss://relay.example.com/a//h", "wss://relay.example.com/h", "::",
	} {
		if _, err := New(Config{URL: u}); err == nil {
			t.Errorf("%q accepted", u)
		}
	}
	if _, err := New(Config{URL: "wss://relay.example.com/a/s/h", Proxy: "ftp://x:1"}); err == nil {
		t.Error("bad proxy accepted")
	}
	if _, err := New(Config{URL: "wss://relay.example.com/a/s/h", Proxy: "socks5://127.0.0.1:1080"}); err != nil {
		t.Error(err)
	}
	if _, err := New(Config{URL: "wss://relay.example.com/a/s/h", ExtraCA: []byte("not pem")}); err == nil {
		t.Error("junk CA accepted")
	}
}

// logBuffer is a concurrency-safe log sink.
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

type edgeHarness struct {
	srv  *edge.Server
	http *httptest.Server
	addr string
}

func newEdge(t *testing.T, tlsCfg *tls.Config) *edgeHarness {
	t.Helper()
	return newEdgeWith(t, tlsCfg, edge.Config{})
}

func newEdgeWith(t *testing.T, tlsCfg *tls.Config, cfg edge.Config) *edgeHarness {
	t.Helper()
	cfg.PhoneSecret, cfg.HomeSecret = edge.HashSecret(phoneSecret), edge.HashSecret(homeSecret)
	s, err := edge.New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	hs := httptest.NewUnstartedServer(s)
	if tlsCfg != nil {
		hs.TLS = tlsCfg
		hs.StartTLS()
	} else {
		hs.Start()
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		s.Shutdown(ctx)
		cancel()
		hs.CloseClientConnections()
		hs.Close()
	})
	return &edgeHarness{srv: s, http: hs, addr: hs.Listener.Addr().String()}
}

// run starts the link and stops it at cleanup.
func run(t *testing.T, cfg Config) *Link {
	t.Helper()
	l, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { l.Run(ctx); close(done) }()
	t.Cleanup(func() {
		cancel()
		<-done
	})
	return l
}

func waitConnected(t *testing.T, l *Link, n int) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := l.WaitConnected(ctx, n); err != nil {
		t.Fatalf("connected: %v (stats %+v)", err, l.Stats())
	}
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

type unaryFunc func(ctx context.Context, ip string, req []byte) ([]byte, bool)

func (f unaryFunc) ServeUnary(ctx context.Context, ip string, req []byte) ([]byte, bool) {
	return f(ctx, ip, req)
}

type callFunc func(ctx context.Context, s mux.StreamConn)

func (f callFunc) ServeCallStream(ctx context.Context, s mux.StreamConn) { f(ctx, s) }

func postX(t *testing.T, client *http.Client, base string, body []byte) (int, []byte) {
	t.Helper()
	resp, err := client.Post(base+"/a/"+phoneSecret+"/x", "application/octet-stream", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, b
}

func TestPlainWebSocketDispatch(t *testing.T) {
	e := newEdge(t, nil)
	lb := &logBuffer{}
	l := run(t, Config{
		URL:        "ws://" + e.addr + "/a/" + homeSecret + "/h",
		MinBackoff: 20 * time.Millisecond,
		Logger:     slog.New(slog.NewTextHandler(lb, nil)),
		Unary: unaryFunc(func(ctx context.Context, ip string, req []byte) ([]byte, bool) {
			if string(req) == "refuse" {
				return nil, false
			}
			return append([]byte(ip+":"), req...), true
		}),
	})
	waitConnected(t, l, 2)
	if st := l.Stats(); st.Connected != 2 || st.ViaProxy {
		t.Errorf("stats %+v", st)
	}
	status, body := postX(t, e.http.Client(), e.http.URL, []byte("hello"))
	if status != 200 || string(body) != "127.0.0.1:hello" {
		t.Fatalf("%d %q", status, body)
	}
	if status, _ := postX(t, e.http.Client(), e.http.URL, []byte("refuse")); status != 503 {
		t.Errorf("refused: %d", status)
	}
	if strings.Contains(lb.String(), homeSecret) {
		t.Error("home secret in the log")
	}
}

func TestSpareConnectionForCalls(t *testing.T) {
	e := newEdge(t, nil)
	release := make(chan struct{})
	l := run(t, Config{
		URL:        "ws://" + e.addr + "/a/" + homeSecret + "/h",
		MinBackoff: 20 * time.Millisecond,
		Call: callFunc(func(ctx context.Context, s mux.StreamConn) {
			s.Write(ctx, []byte("answer"))
			select {
			case <-release:
			case <-ctx.Done():
			}
		}),
	})
	waitConnected(t, l, 2)
	ws := dialPhoneCall(t, e)
	defer ws.Close()
	waitFor(t, "a spare connection", func() bool {
		st := l.Stats()
		return st.Calls == 1 && st.Connected == 3
	})
	close(release)
	waitFor(t, "the call to end", func() bool { return l.Stats().Calls == 0 })
	// The extra connection stays; no churn.
	if st := l.Stats(); st.Connected != 3 {
		t.Errorf("stats %+v", st)
	}
}

// A call stream counts as a call only once the handler answers it (after
// authenticating the phone): an unauthenticated /c does not make home dial
// spare connections.
func TestUnansweredCallStreamIsNoCall(t *testing.T) {
	e := newEdge(t, nil)
	started := make(chan struct{}, 1)
	answer := make(chan struct{})
	l := run(t, Config{
		URL:        "ws://" + e.addr + "/a/" + homeSecret + "/h",
		MinBackoff: 20 * time.Millisecond,
		Call: callFunc(func(ctx context.Context, s mux.StreamConn) {
			started <- struct{}{}
			select {
			case <-answer:
				s.Write(ctx, []byte("answer"))
			case <-ctx.Done():
				return
			}
			<-ctx.Done()
		}),
	})
	waitConnected(t, l, 2)
	ws := dialPhoneCall(t, e)
	defer ws.Close()
	<-started
	time.Sleep(300 * time.Millisecond)
	if st := l.Stats(); st.Calls != 0 || st.Connected != 2 || st.Dialing != 0 {
		t.Fatalf("an unanswered call stream counted as a call: %+v", st)
	}
	close(answer)
	waitFor(t, "the answered call to get a spare", func() bool {
		st := l.Stats()
		return st.Calls == 1 && st.Connected == 3
	})
}

// Spare connections for calls stop at MaxConns; further calls share.
func TestMaxConnsCapsSpares(t *testing.T) {
	e := newEdge(t, nil)
	var calls atomic.Int32
	l := run(t, Config{
		URL:        "ws://" + e.addr + "/a/" + homeSecret + "/h",
		Conns:      1,
		MaxConns:   2,
		MinBackoff: 20 * time.Millisecond,
		Call: callFunc(func(ctx context.Context, s mux.StreamConn) {
			s.Write(ctx, []byte("answer"))
			calls.Add(1)
			<-ctx.Done()
		}),
	})
	waitConnected(t, l, 1)
	for i := 0; i < 4; i++ {
		ws := dialPhoneCall(t, e)
		defer ws.Close()
		waitFor(t, "the call to be answered", func() bool { return calls.Load() == int32(i+1) })
		time.Sleep(100 * time.Millisecond)
	}
	if st := l.Stats(); st.Calls != 4 || st.Connected != 2 || st.Dialing != 0 || e.srv.HomeConnections() != 2 {
		t.Fatalf("stats %+v, edge sees %d", st, e.srv.HomeConnections())
	}
}

// An edge that is full (503) is reachable: that is no reason to give up on
// the direct route.
func TestEdgeFullIsNotADirectFailure(t *testing.T) {
	e := newEdgeWith(t, nil, edge.Config{MaxHomeConns: 1})
	// Another home connection holds the only slot.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	other, _, err := websocket.Dial(ctx, "ws://"+e.addr+"/a/"+homeSecret+"/h", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer other.CloseNow()
	waitFor(t, "the edge to hold it", func() bool { return e.srv.HomeConnections() == 1 })
	var used, directAttempts atomic.Int32
	l := run(t, Config{
		URL:           "ws://" + e.addr + "/a/" + homeSecret + "/h",
		Conns:         1,
		Proxy:         "http://user:pass@" + connectProxy(t, &used),
		FallbackAfter: 1,
		MinBackoff:    10 * time.Millisecond,
		MaxBackoff:    20 * time.Millisecond,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if addr == e.addr {
				directAttempts.Add(1)
			}
			var d net.Dialer
			return d.DialContext(ctx, network, addr)
		},
	})
	waitFor(t, "refused attempts", func() bool { return directAttempts.Load() >= 5 || l.Stats().ViaProxy })
	if st := l.Stats(); st.ViaProxy || used.Load() != 0 {
		t.Fatalf("switched to the proxy over 503s: %+v, proxy used %d", st, used.Load())
	}
}

// dialPhoneCall opens /c with a raw WebSocket handshake.
func dialPhoneCall(t *testing.T, e *edgeHarness) net.Conn {
	t.Helper()
	c, err := net.Dial("tcp", e.addr)
	if err != nil {
		t.Fatal(err)
	}
	req := "GET /a/" + phoneSecret + "/c HTTP/1.1\r\nHost: relay.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
		"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
	c.Write([]byte(req))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil || resp.StatusCode != 101 {
		t.Fatalf("upgrade: %v", err)
	}
	return c
}

func TestReconnectAfterDrop(t *testing.T) {
	e := newEdge(t, nil)
	var mu sync.Mutex
	var conns []net.Conn
	l := run(t, Config{
		URL:        "ws://" + e.addr + "/a/" + homeSecret + "/h",
		MinBackoff: 20 * time.Millisecond,
		MaxBackoff: 100 * time.Millisecond,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			var d net.Dialer
			c, err := d.DialContext(ctx, network, addr)
			if err == nil {
				mu.Lock()
				conns = append(conns, c)
				mu.Unlock()
			}
			return c, err
		},
		Unary: unaryFunc(func(ctx context.Context, ip string, req []byte) ([]byte, bool) { return req, true }),
	})
	waitConnected(t, l, 2)
	mu.Lock()
	for _, c := range conns {
		c.Close()
	}
	conns = nil
	mu.Unlock()
	waitFor(t, "the drop to be noticed", func() bool { return l.Stats().Connected < 2 })
	waitConnected(t, l, 2)
	waitFor(t, "the edge to see both", func() bool { return e.srv.HomeConnections() == 2 })
	if status, _ := postX(t, e.http.Client(), e.http.URL, []byte("again")); status != 200 {
		t.Fatalf("after reconnect: %d", status)
	}
}

func TestBackoffJitter(t *testing.T) {
	for i := 0; i < 1000; i++ {
		d := jitter(time.Second)
		if d < 800*time.Millisecond || d > 1200*time.Millisecond {
			t.Fatalf("jitter %v", d)
		}
	}
}

// selfSigned returns a self-signed CA certificate for relay.example.com,
// as PEM, and the server's key pair.
func selfSigned(t *testing.T) ([]byte, tls.Certificate) {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(7),
		Subject:               pkix.Name{CommonName: "relay.example.com"},
		DNSNames:              []string{"relay.example.com"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	cf, kf := filepath.Join(dir, "c.pem"), filepath.Join(dir, "k.pem")
	os.WriteFile(cf, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600)
	kb, _ := x509.MarshalECPrivateKey(key)
	os.WriteFile(kf, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: kb}), 0o600)
	cert, err := tls.LoadX509KeyPair(cf, kf)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), cert
}

func TestTLSModes(t *testing.T) {
	caPEM, cert := selfSigned(t)
	var alpnSeen sync.Map
	tlsCfg := &tls.Config{
		Certificates: []tls.Certificate{cert},
		NextProtos:   []string{"h2", "http/1.1"},
		GetConfigForClient: func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
			alpnSeen.Store(strings.Join(hello.SupportedProtos, ","), hello.ServerName)
			return nil, nil
		},
	}
	e := newEdge(t, tlsCfg)
	// relay.example.com resolves to the test server.
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		if addr != "relay.example.com:443" {
			return nil, errors.New("unexpected address " + addr)
		}
		var d net.Dialer
		return d.DialContext(ctx, network, e.addr)
	}
	for _, mode := range []TLSMode{TLSChrome, TLSStandard} {
		l := run(t, Config{
			URL:         "wss://relay.example.com/a/" + homeSecret + "/h",
			Conns:       1,
			TLS:         mode,
			ExtraCA:     caPEM,
			DialContext: dial,
			MinBackoff:  20 * time.Millisecond,
		})
		waitConnected(t, l, 1)
	}
	// Both clients offered exactly http/1.1 with SNI = the edge's name.
	alpnSeen.Range(func(k, v any) bool {
		if k != "http/1.1" || v != "relay.example.com" {
			t.Errorf("hello offered ALPN %q, SNI %q", k, v)
		}
		return true
	})

	// Without the test CA the system roots reject the certificate.
	lb := &logBuffer{}
	l := run(t, Config{
		URL:         "wss://relay.example.com/a/" + homeSecret + "/h",
		Conns:       1,
		DialContext: dial,
		MinBackoff:  20 * time.Millisecond,
		Logger:      slog.New(slog.NewTextHandler(lb, nil)),
	})
	time.Sleep(300 * time.Millisecond)
	if st := l.Stats(); st.Connected != 0 {
		t.Fatalf("connected with an untrusted certificate: %+v", st)
	}
	if !strings.Contains(lb.String(), "certificate") {
		t.Errorf("log lacks the certificate error:\n%s", lb.String())
	}
	if strings.Contains(lb.String(), homeSecret) {
		t.Error("secret in the log")
	}
}

// connectProxy is a minimal HTTP CONNECT proxy.
func connectProxy(t *testing.T, used *atomic.Int32) string {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect {
			http.Error(w, "no", 405)
			return
		}
		if r.Header.Get("Proxy-Authorization") != "Basic dXNlcjpwYXNz" { // user:pass
			http.Error(w, "auth", http.StatusProxyAuthRequired)
			return
		}
		up, err := net.Dial("tcp", r.Host)
		if err != nil {
			http.Error(w, "dial", 502)
			return
		}
		used.Add(1)
		c, brw, _ := w.(http.Hijacker).Hijack()
		brw.WriteString("HTTP/1.1 200 Connection established\r\n\r\n")
		brw.Flush()
		go func() { io.Copy(up, brw); up.Close() }()
		io.Copy(c, up)
		c.Close()
	}))
	t.Cleanup(srv.Close)
	return strings.TrimPrefix(srv.URL, "http://")
}

// socksProxy is a minimal SOCKS5 server (no auth, CONNECT only).
func socksProxy(t *testing.T, used *atomic.Int32) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				br := bufio.NewReader(c)
				hdr := make([]byte, 2)
				io.ReadFull(br, hdr)
				io.ReadFull(br, make([]byte, hdr[1]))
				c.Write([]byte{5, 0})
				req := make([]byte, 4)
				io.ReadFull(br, req)
				var host string
				switch req[3] {
				case 1:
					a := make([]byte, 4)
					io.ReadFull(br, a)
					host = net.IP(a).String()
				case 3:
					n, _ := br.ReadByte()
					a := make([]byte, n)
					io.ReadFull(br, a)
					host = string(a)
				default:
					return
				}
				pb := make([]byte, 2)
				io.ReadFull(br, pb)
				up, err := net.Dial("tcp", net.JoinHostPort(host, strconv.Itoa(int(binary.BigEndian.Uint16(pb)))))
				if err != nil {
					c.Write([]byte{5, 5, 0, 1, 0, 0, 0, 0, 0, 0})
					return
				}
				used.Add(1)
				c.Write([]byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0})
				go func() { io.Copy(up, br); up.Close() }()
				io.Copy(c, up)
			}()
		}
	}()
	return ln.Addr().String()
}

func TestProxyFallbackAndSwitchBack(t *testing.T) {
	for _, kind := range []string{"http", "socks5"} {
		t.Run(kind, func(t *testing.T) {
			e := newEdge(t, nil)
			var used atomic.Int32
			var proxyURL string
			if kind == "http" {
				proxyURL = "http://user:pass@" + connectProxy(t, &used)
			} else {
				proxyURL = "socks5://" + socksProxy(t, &used)
			}
			var directBroken atomic.Bool
			directBroken.Store(true)
			var directAttempts atomic.Int32
			l := run(t, Config{
				URL:         "ws://" + e.addr + "/a/" + homeSecret + "/h",
				Conns:       1,
				Proxy:       proxyURL,
				MinBackoff:  10 * time.Millisecond,
				MaxBackoff:  20 * time.Millisecond,
				DirectRetry: 300 * time.Millisecond,
				DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
					if addr == e.addr {
						directAttempts.Add(1)
						if directBroken.Load() {
							return nil, errors.New("blocked")
						}
					}
					var d net.Dialer
					return d.DialContext(ctx, network, addr)
				},
			})
			waitConnected(t, l, 1)
			if st := l.Stats(); !st.ViaProxy || used.Load() == 0 {
				t.Fatalf("not via proxy: %+v, proxy used %d", st, used.Load())
			}
			if n := directAttempts.Load(); n < 3 {
				t.Errorf("switched after %d direct attempts", n)
			}
			// Direct works again: the next probe switches back and the
			// proxied connection is retired.
			directBroken.Store(false)
			waitFor(t, "switch back", func() bool { return !l.Stats().ViaProxy })
			before := used.Load()
			waitFor(t, "only direct connections", func() bool { return e.srv.HomeConnections() == 1 && l.Stats().Connected == 1 })
			if used.Load() != before {
				t.Error("still dialling through the proxy")
			}
		})
	}
}

func TestHTTPConnectRefused(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "nope", http.StatusForbidden)
	}))
	defer srv.Close()
	p, _ := parseProxy(srv.URL)
	var d net.Dialer
	_, err := dialViaProxy(context.Background(), d.DialContext, p, "relay.example.com:443")
	if err == nil || !strings.Contains(err.Error(), "403") {
		t.Fatalf("got %v", err)
	}
}
