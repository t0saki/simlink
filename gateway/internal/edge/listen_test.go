package edge

import (
	"bufio"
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
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/coder/websocket"
	"golang.org/x/crypto/acme"

	"simlink/gateway/internal/mux"
)

func v2Header(cmd byte, fam byte, addr []byte) []byte {
	h := append([]byte(nil), v2Signature...)
	h = append(h, 0x20|cmd, fam)
	h = binary.BigEndian.AppendUint16(h, uint16(len(addr)))
	return append(h, addr...)
}

func TestReadProxyHeader(t *testing.T) {
	v4 := []byte{192, 0, 2, 33, 10, 0, 0, 1, 0x30, 0x39, 0x01, 0xbb}
	v6 := make([]byte, 36)
	copy(v6, net.ParseIP("2001:db8::42"))
	binary.BigEndian.PutUint16(v6[32:], 443)
	cases := []struct {
		name string
		in   []byte
		addr string // "" = no address (use the socket's)
		err  bool
	}{
		{name: "v1 tcp4", in: []byte("PROXY TCP4 192.0.2.10 203.0.113.1 51234 443\r\nGET"), addr: "192.0.2.10:51234"},
		{name: "v1 tcp6", in: []byte("PROXY TCP6 2001:db8::1 2001:db8::2 4000 443\r\nGET"), addr: "[2001:db8::1]:4000"},
		{name: "v1 unknown", in: []byte("PROXY UNKNOWN\r\nGET /"), addr: ""},
		{name: "v1 family mismatch", in: []byte("PROXY TCP4 2001:db8::1 2001:db8::2 4000 443\r\n"), err: true},
		{name: "v1 no crlf", in: []byte("PROXY TCP4 192.0.2.10 203.0.113.1 51234 443\nGET /"), err: true},
		{name: "v1 bad port", in: []byte("PROXY TCP4 192.0.2.10 203.0.113.1 99999 443\r\n"), err: true},
		{name: "v1 too long", in: append([]byte("PROXY "), make([]byte, 200)...), err: true},
		{name: "v2 tcp4", in: append(v2Header(1, 0x11, v4), "GET"...), addr: "192.0.2.33:12345"},
		{name: "v2 tcp6 with tlv", in: v2Header(1, 0x21, append(v6, 0x04, 0, 1, 'x')), addr: "[2001:db8::42]:443"},
		{name: "v2 local", in: v2Header(0, 0x00, nil), addr: ""},
		{name: "v2 unix", in: v2Header(1, 0x31, make([]byte, 216)), addr: ""},
		{name: "v2 short block", in: v2Header(1, 0x11, v4[:8]), err: true},
		{name: "v2 bad command", in: v2Header(5, 0x11, v4), err: true},
		{name: "plain http", in: []byte("GET / HTTP/1.1\r\nHost: x\r\n\r\n"), err: true},
		{name: "tls hello", in: []byte{0x16, 0x03, 0x01, 0x00, 0xa5, 0x01, 0x00, 0x00, 0xa1, 0x03, 0x03, 0x00}, err: true},
		{name: "short", in: []byte("PROX"), err: true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			br := bufio.NewReader(strings.NewReader(string(c.in)))
			addr, err := readProxyHeader(br)
			if c.err {
				if !errors.Is(err, ErrProxyHeader) {
					t.Fatalf("got %v, %v", addr, err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			got := ""
			if addr != nil {
				got = addr.String()
			}
			if got != c.addr {
				t.Fatalf("addr %q, want %q", got, c.addr)
			}
		})
	}
}

// The listener, net/http and the edge together: the OPEN frame carries
// the address from the PROXY header, and a connection without one is
// dropped.
func TestProxyListenerEndToEnd(t *testing.T) {
	ln, err := Listen(context.Background(), ListenOptions{Address: "tcp:127.0.0.1:0", ProxyProtocol: true})
	if err != nil {
		t.Fatal(err)
	}
	s, _ := New(Config{PhoneSecret: HashSecret(testPhoneSecret), HomeSecret: HashSecret(testHomeSecret)})
	srv := &http.Server{Handler: s}
	go srv.Serve(ln)
	defer srv.Close()

	// Home connects through the proxy too (nginx sends the header on every
	// connection).
	homeIPs := make(chan string, 1)
	dial := func(header string) net.Conn {
		c, err := net.Dial("tcp", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		c.Write([]byte(header))
		return c
	}
	hc := dial("PROXY TCP4 203.0.113.50 203.0.113.1 40000 443\r\n")
	hsess := homeOver(t, hc)
	go func() {
		st, err := hsess.Accept(context.Background())
		if err != nil {
			return
		}
		homeIPs <- st.RemoteIP()
		st.Read(context.Background())
		st.Write(context.Background(), []byte("ok"))
	}()

	pc := dial("PROXY TCP6 2001:db8::99 2001:db8::1 40001 443\r\n")
	defer pc.Close()
	req, _ := http.NewRequest("POST", "http://relay.example.com/a/"+testPhoneSecret+"/x", strings.NewReader("hi"))
	req.Write(pc)
	resp, err := http.ReadResponse(bufio.NewReader(pc), req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("status %d", resp.StatusCode)
	}
	if ip := <-homeIPs; ip != "2001:db8::99" {
		t.Fatalf("remote ip %q", ip)
	}

	// No header: the connection is closed without an answer.
	bad := dial("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
	defer bad.Close()
	bad.SetReadDeadline(time.Now().Add(5 * time.Second))
	if n, err := bad.Read(make([]byte, 1)); n != 0 || err == nil {
		t.Fatalf("headerless connection answered: %d %v", n, err)
	}
}

// homeOver runs the WebSocket client handshake on an existing connection.
func homeOver(t *testing.T, c net.Conn) *mux.Session {
	t.Helper()
	ws, err := dialWS(c, "/a/"+testHomeSecret+"/h")
	if err != nil {
		t.Fatal(err)
	}
	s := mux.NewSession(mux.WebSocket(ws), mux.RoleHome, mux.Config{})
	t.Cleanup(func() { s.Close() })
	return s
}

// dialWS runs a WebSocket handshake over an already connected socket.
func dialWS(c net.Conn, path string) (*websocket.Conn, error) {
	used := false
	tr := &http.Transport{DialContext: func(context.Context, string, string) (net.Conn, error) {
		if used {
			return nil, errors.New("only one connection")
		}
		used = true
		return c, nil
	}}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, "ws://relay.example.com"+path, &websocket.DialOptions{HTTPClient: &http.Client{Transport: tr}})
	if err == nil {
		ws.SetReadLimit(mux.DefaultMaxFrame)
	}
	return ws, err
}

func TestIsLoopback(t *testing.T) {
	for addr, want := range map[string]bool{
		"unix:/run/x.sock": true, "127.0.0.1:8080": true, "tcp:[::1]:80": true, "localhost:1": true,
		"0.0.0.0:443": false, ":443": false, "192.0.2.1:443": false, "junk": false,
	} {
		if IsLoopback(addr) != want {
			t.Errorf("%s: %v", addr, !want)
		}
	}
}

func TestListenUnixSocket(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "edge")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	path := filepath.Join(dir, "e.sock")
	// A stale socket from a previous run is replaced.
	for i := 0; i < 2; i++ {
		ln, err := Listen(context.Background(), ListenOptions{Address: "unix:" + path, UnixMode: 0o660})
		if err != nil {
			t.Fatalf("listen %d: %v", i, err)
		}
		fi, _ := os.Stat(path)
		if fi.Mode().Perm() != 0o660 {
			t.Errorf("mode %v", fi.Mode())
		}
		if i == 0 {
			// Leave the file behind as a crash would.
			ln.(*net.UnixListener).SetUnlinkOnClose(false)
		}
		ln.Close()
	}
	// A numeric group is used as the group id (no lookup); the process's
	// own group is always allowed.
	gid := os.Getgid()
	ln, err := Listen(context.Background(), ListenOptions{Address: "unix:" + path, UnixMode: 0o660, UnixGroup: strconv.Itoa(gid)})
	if err != nil {
		t.Fatalf("numeric group: %v", err)
	}
	if st, ok := mustStat(t, path).Sys().(*syscall.Stat_t); ok && int(st.Gid) != gid {
		t.Errorf("socket gid %d, want %d", st.Gid, gid)
	}
	ln.Close()
	if _, err := Listen(context.Background(), ListenOptions{Address: "unix:" + path, UnixGroup: "no-such-group-simlink"}); err == nil {
		t.Error("unknown group name accepted")
	}
	os.Remove(path)
	// A regular file is not clobbered.
	os.WriteFile(path, []byte("x"), 0o600)
	if _, err := Listen(context.Background(), ListenOptions{Address: "unix:" + path}); err == nil {
		t.Error("regular file replaced")
	}
}

func mustStat(t *testing.T, path string) os.FileInfo {
	t.Helper()
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return fi
}

// selfSigned writes a certificate for relay.example.com and returns its
// pool and file paths.
func selfSigned(t *testing.T) (*x509.CertPool, string, string) {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "relay.example.com"},
		DNSNames:     []string{"relay.example.com"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		IsCA:         true,
		KeyUsage:     x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},

		BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	certFile, keyFile := filepath.Join(dir, "cert.pem"), filepath.Join(dir, "key.pem")
	os.WriteFile(certFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600)
	kb, _ := x509.MarshalECPrivateKey(key)
	os.WriteFile(keyFile, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: kb}), 0o600)
	cert, _ := x509.ParseCertificate(der)
	pool := x509.NewCertPool()
	pool.AddCert(cert)
	return pool, certFile, keyFile
}

func TestFileTLSNegotiatesH2AndHTTP1(t *testing.T) {
	pool, certFile, keyFile := selfSigned(t)
	cfg, err := FileTLS(certFile, keyFile, nil)
	if err != nil {
		t.Fatal(err)
	}
	ln, _ := Listen(context.Background(), ListenOptions{Address: "127.0.0.1:0"})
	s, _ := New(Config{PhoneSecret: HashSecret(testPhoneSecret), HomeSecret: HashSecret(testHomeSecret)})
	srv := &http.Server{Handler: s, TLSConfig: cfg}
	go srv.Serve(tls.NewListener(ln, cfg))
	defer srv.Close()

	for _, alpn := range [][]string{{"h2", "http/1.1"}, {"http/1.1"}} {
		c, err := tls.Dial("tcp", ln.Addr().String(), &tls.Config{ServerName: "relay.example.com", RootCAs: pool, NextProtos: alpn})
		if err != nil {
			t.Fatal(err)
		}
		if got := c.ConnectionState().NegotiatedProtocol; got != alpn[0] {
			t.Errorf("offered %v, got %q", alpn, got)
		}
		c.Close()
	}
	// A real HTTP/2 request gets the bland 404 over h2.
	tr := &http.Transport{TLSClientConfig: &tls.Config{ServerName: "relay.example.com", RootCAs: pool}, ForceAttemptHTTP2: true}
	defer tr.CloseIdleConnections()
	req, _ := http.NewRequest("GET", "https://"+ln.Addr().String()+"/", nil)
	req.Host = "relay.example.com"
	resp, err := tr.RoundTrip(req)
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.ProtoMajor != 2 || resp.StatusCode != 404 {
		t.Errorf("%s %d", resp.Proto, resp.StatusCode)
	}
}

func TestAutocertConfig(t *testing.T) {
	cfg, err := AutocertTLS(AutocertOptions{Hostname: "relay.example.com", CacheDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{"h2", "http/1.1", acme.ALPNProto} {
		if !slices.Contains(cfg.NextProtos, p) {
			t.Errorf("NextProtos %v lacks %q", cfg.NextProtos, p)
		}
	}
	// Other names are refused before any ACME traffic.
	_, err = cfg.GetCertificate(&tls.ClientHelloInfo{ServerName: "other.example.com"})
	if err == nil || !strings.Contains(err.Error(), "not configured in HostWhitelist") {
		t.Errorf("foreign SNI: %v", err)
	}
	if _, err := AutocertTLS(AutocertOptions{Hostname: "x"}); err == nil {
		t.Error("missing cache dir accepted")
	}
}
