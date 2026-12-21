package push

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// Placeholder tokens: long enough to be realistic, obviously fake.
const (
	tokA = "0a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728aa"
	tokB = "f0e0d0c0b0a090807060504030201000f1e1d1c1b1a19181716151413121bbbb"
	tokC = "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcccc"
)

// fakeClock is a settable clock for JWT and expiration tests.
type fakeClock struct {
	mu  sync.Mutex
	now time.Time
}

func newFakeClock() *fakeClock {
	return &fakeClock{now: time.Date(2026, 12, 20, 8, 0, 0, 0, time.UTC)}
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

// testKey returns a fresh P-256 key and its .p8 (PKCS#8 PEM) encoding.
func testKey(t *testing.T) (*ecdsa.PrivateKey, []byte) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return key, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

// logBuffer collects log output from concurrent goroutines.
type logBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *logBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *logBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func (b *logBuffer) logger() *slog.Logger {
	return slog.New(slog.NewTextHandler(b, &slog.HandlerOptions{Level: slog.LevelDebug}))
}

// assertNoSecrets fails if any of the given strings occurs in the log.
func assertNoSecrets(t *testing.T, log string, secrets ...string) {
	t.Helper()
	for _, s := range secrets {
		if s != "" && strings.Contains(log, s) {
			t.Errorf("log contains secret %q:\n%s", s, log)
		}
	}
	if strings.Contains(strings.ToLower(log), "bearer ey") {
		t.Errorf("log contains a JWT:\n%s", log)
	}
}

// recorded is one request as the fake APNs saw it.
type recorded struct {
	Method string
	Path   string
	Proto  int
	Header http.Header
	Body   []byte
}

// response is what the fake APNs answers.
type response struct {
	Status int
	Reason string
	Abort  bool // reset the stream instead of answering (a network error)
	Wait   chan struct{}
}

// fakeAPNs is an HTTP/2 TLS server that records requests and answers from a
// script; when the script runs out it answers 200.
type fakeAPNs struct {
	*httptest.Server
	mu       sync.Mutex
	reqs     []recorded
	script   []response
	conns    atomic.Int32
	idSeq    atomic.Int32
	reachedC chan struct{} // receives once per request, if non-nil
}

func newFakeAPNs(t *testing.T, script ...response) *fakeAPNs {
	t.Helper()
	f := &fakeAPNs{script: script}
	f.Server = httptest.NewUnstartedServer(http.HandlerFunc(f.serve))
	f.EnableHTTP2 = true
	f.Config.ConnState = func(_ net.Conn, s http.ConnState) {
		if s == http.StateNew {
			f.conns.Add(1)
		}
	}
	f.StartTLS()
	t.Cleanup(f.Close)
	return f
}

func (f *fakeAPNs) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	f.mu.Lock()
	f.reqs = append(f.reqs, recorded{r.Method, r.URL.Path, r.ProtoMajor, r.Header.Clone(), body})
	resp := response{Status: http.StatusOK}
	if len(f.script) > 0 {
		resp, f.script = f.script[0], f.script[1:]
	}
	reached := f.reachedC
	f.mu.Unlock()
	if reached != nil {
		reached <- struct{}{}
	}
	if resp.Wait != nil {
		select {
		case <-resp.Wait:
		case <-r.Context().Done():
			return
		}
	}
	if resp.Abort {
		panic(http.ErrAbortHandler)
	}
	w.Header().Set("apns-id", fmt.Sprintf("apns-id-%d", f.idSeq.Add(1)))
	w.Header().Set("apns-unique-id", "11111111-2222-4333-8444-555555555555")
	if resp.Status != 0 && resp.Status != http.StatusOK {
		w.Header().Set("content-type", "application/json")
		w.WriteHeader(resp.Status)
		_, _ = io.WriteString(w, `{"reason":"`+resp.Reason+`"}`)
		return
	}
	w.WriteHeader(http.StatusOK)
}

func (f *fakeAPNs) requests() []recorded {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]recorded(nil), f.reqs...)
}

// transport trusts the fake server's certificate.
func (f *fakeAPNs) transport() *http.Transport {
	pool := x509.NewCertPool()
	pool.AddCert(f.Certificate())
	return &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}
}

type clientOpt func(*ClientConfig)

// newTestClient returns a client whose sandbox and production hosts are both
// srv, with fast retries.
func newTestClient(t *testing.T, srv *fakeAPNs, opts ...clientOpt) (*Client, *ecdsa.PrivateKey) {
	t.Helper()
	key, p8 := testKey(t)
	cfg := ClientConfig{
		KeyP8:          p8,
		KeyID:          "KEYID12345",
		TeamID:         "TEAMID6789",
		SandboxURL:     srv.URL,
		ProductionURL:  srv.URL,
		Transport:      srv.transport(),
		RetryBaseDelay: time.Millisecond,
	}
	for _, o := range opts {
		o(&cfg)
	}
	c, err := NewClient(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(c.Close)
	return c, key
}

// openEnc decrypts an enc value (docs/api.md 5.4) the way the app does.
func openEnc(t *testing.T, key []byte, enc string) []byte {
	t.Helper()
	raw, err := base64.StdEncoding.DecodeString(enc)
	if err != nil {
		t.Fatalf("enc is not standard base64: %v", err)
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatal(err)
	}
	if len(raw) < 12+16 {
		t.Fatalf("enc too short: %d bytes", len(raw))
	}
	plain, err := gcm.Open(nil, raw[:12], raw[12:], nil)
	if err != nil {
		t.Fatalf("decrypt: %v", err)
	}
	return plain
}

// vectorKey is the push key of the shared test vector: bytes 0x00…0x1f.
func vectorKey() []byte {
	k := make([]byte, 32)
	for i := range k {
		k[i] = byte(i)
	}
	return k
}
