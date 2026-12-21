package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/net/http2"

	"simlink/gateway/internal/edge"
)

const (
	phoneSecret = "phone-secret-for-tests-0123456789abcdef"
	homeSecret  = "home-secret-for-tests-0123456789abcdef0123456789abcdef"
)

func TestSecretCommands(t *testing.T) {
	var out bytes.Buffer
	if err := run(context.Background(), []string{"secret"}, nil, &out, io.Discard, nil); err != nil {
		t.Fatal(err)
	}
	var secret, hash string
	for _, line := range strings.Split(strings.TrimSpace(out.String()), "\n") {
		k, v, _ := strings.Cut(line, ": ")
		switch k {
		case "secret":
			secret = v
		case "sha256":
			hash = v
		}
	}
	if len(secret) != 43 || hash != edge.HashSecret(secret).String() {
		t.Fatalf("output %q", out.String())
	}
	out.Reset()
	if err := run(context.Background(), []string{"hash"}, strings.NewReader(secret+"\n"), &out, io.Discard, nil); err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(out.String()) != hash {
		t.Fatalf("hash %q", out.String())
	}
	if err := run(context.Background(), []string{"hash"}, strings.NewReader("short"), io.Discard, io.Discard, nil); err == nil {
		t.Error("short secret accepted")
	}
}

func baseConfig() map[string]any {
	return map[string]any{
		"listen":              "127.0.0.1:0",
		"tls":                 "off",
		"phone_secret_sha256": edge.HashSecret(phoneSecret).String(),
		"home_secret_sha256":  edge.HashSecret(homeSecret).String(),
	}
}

func writeConfig(t *testing.T, m map[string]any) string {
	t.Helper()
	b, _ := json.Marshal(m)
	p := filepath.Join(t.TempDir(), "config.json")
	if err := os.WriteFile(p, b, 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestConfigValidation(t *testing.T) {
	cases := []struct {
		name   string
		change map[string]any
		ok     bool
	}{
		{"base", nil, true},
		{"autocert", map[string]any{"tls": "autocert", "hostname": "relay.example.com", "cert_cache": "/tmp/x"}, true},
		{"autocert without cache", map[string]any{"tls": "autocert", "hostname": "relay.example.com"}, false},
		{"files without key", map[string]any{"tls": "files", "cert_file": "/x"}, false},
		{"unknown tls", map[string]any{"tls": "maybe"}, false},
		{"no listen", map[string]any{"listen": ""}, false},
		{"bad hash", map[string]any{"phone_secret_sha256": "abc"}, false},
		{"same secrets", map[string]any{"home_secret_sha256": edge.HashSecret(phoneSecret).String()}, false},
		{"bad mode", map[string]any{"unix_mode": "999"}, false},
		{"good mode", map[string]any{"unix_mode": "0660"}, true},
		{"bad timeout", map[string]any{"unary_timeout": "soon"}, false},
		{"timeout", map[string]any{"unary_timeout": "20s"}, true},
		{"bad level", map[string]any{"log_level": "loud"}, false},
		{"unknown field", map[string]any{"listen_adress": "x"}, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			m := baseConfig()
			for k, v := range c.change {
				m[k] = v
			}
			err := run(context.Background(), []string{"-config", writeConfig(t, m), "-check"}, nil, io.Discard, io.Discard, nil)
			if (err == nil) != c.ok {
				t.Fatalf("err %v", err)
			}
		})
	}
}

// start runs the command and returns the listener address and a stop
// function that checks for a clean exit.
func start(t *testing.T, m map[string]any) (string, func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	addrc := make(chan net.Addr, 1)
	errc := make(chan error, 1)
	go func() {
		errc <- run(ctx, []string{"-config", writeConfig(t, m)}, nil, io.Discard, io.Discard, func(a net.Addr) { addrc <- a })
	}()
	select {
	case a := <-addrc:
		return a.String(), func() {
			cancel()
			select {
			case err := <-errc:
				if err != nil {
					t.Errorf("exit: %v", err)
				}
			case <-time.After(15 * time.Second):
				t.Error("no clean shutdown")
			}
		}
	case err := <-errc:
		cancel()
		t.Fatal(err)
	}
	return "", nil
}

func TestServePlain(t *testing.T) {
	addr, stop := start(t, baseConfig())
	defer stop()
	resp, err := http.Post("http://"+addr+"/a/"+phoneSecret+"/x", "application/octet-stream", strings.NewReader("x"))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 503 || resp.Header.Get("X-Relay") != "offline" {
		t.Fatalf("%d %q", resp.StatusCode, resp.Header.Get("X-Relay"))
	}
	resp, err = http.Get("http://" + addr + "/a/" + phoneSecret + "/nothing")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 404 {
		t.Fatalf("%d", resp.StatusCode)
	}
}

func TestServeTLSFiles(t *testing.T) {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(3), Subject: pkix.Name{CommonName: "relay.example.com"},
		DNSNames: []string{"relay.example.com"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
	}
	der, _ := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	dir := t.TempDir()
	cf, kf := filepath.Join(dir, "c.pem"), filepath.Join(dir, "k.pem")
	os.WriteFile(cf, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600)
	kb, _ := x509.MarshalECPrivateKey(key)
	os.WriteFile(kf, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: kb}), 0o600)
	leaf, _ := x509.ParseCertificate(der)
	pool := x509.NewCertPool()
	pool.AddCert(leaf)

	m := baseConfig()
	m["tls"], m["cert_file"], m["key_file"] = "files", cf, kf
	addr, stop := start(t, m)
	defer stop()
	tr := &http.Transport{TLSClientConfig: &tls.Config{ServerName: "relay.example.com", RootCAs: pool}, ForceAttemptHTTP2: true}
	defer tr.CloseIdleConnections()
	req, _ := http.NewRequest("POST", "https://"+addr+"/a/"+phoneSecret+"/x", strings.NewReader("x"))
	resp, err := (&http.Client{Transport: tr}).Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.ProtoMajor != 2 || resp.StatusCode != 503 {
		t.Fatalf("%s %d", resp.Proto, resp.StatusCode)
	}
}

func TestServeUnixSocket(t *testing.T) {
	dir, err := os.MkdirTemp("/tmp", "sedge")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	sock := filepath.Join(dir, "edge.sock")
	m := baseConfig()
	m["listen"], m["unix_mode"], m["proxy_protocol"] = "unix:"+sock, "0600", true
	_, stop := start(t, m)
	defer stop()
	c, err := net.Dial("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	io.WriteString(c, "PROXY TCP4 192.0.2.5 192.0.2.1 5000 443\r\nGET / HTTP/1.1\r\nHost: relay.example.com\r\nConnection: close\r\n\r\n")
	b, _ := io.ReadAll(c)
	if !strings.HasPrefix(string(b), "HTTP/1.1 404") {
		t.Fatalf("got %q", b)
	}
}

// TestServeNotifiesReady: READY=1 once listening (no home connected, no
// certificate issued yet), STOPPING=1 on shutdown.
func TestServeNotifiesReady(t *testing.T) {
	dir, err := os.MkdirTemp("", "sedn")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	sock := filepath.Join(dir, "notify.sock")
	ns, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: sock, Net: "unixgram"})
	if err != nil {
		t.Fatal(err)
	}
	defer ns.Close()
	t.Setenv("NOTIFY_SOCKET", sock)
	read := func() string {
		t.Helper()
		_ = ns.SetReadDeadline(time.Now().Add(5 * time.Second))
		b := make([]byte, 256)
		n, err := ns.Read(b)
		if err != nil {
			t.Fatal(err)
		}
		return string(b[:n])
	}

	m := baseConfig()
	m["tls"], m["hostname"], m["cert_cache"] = "autocert", "relay.example.com", filepath.Join(dir, "certs")
	_, stop := start(t, m)
	if got := read(); got != "READY=1" {
		t.Fatalf("got %q", got)
	}
	stop()
	if got := read(); got != "STOPPING=1" {
		t.Fatalf("got %q", got)
	}
}

// TestServeH2PingsSilentPeer: an HTTP/2 connection whose peer stops
// answering is pinged and closed, so its streams end and free their
// per-source slots instead of waiting for the kernel to give up.
func TestServeH2PingsSilentPeer(t *testing.T) {
	sendPing, pingTimeout := h2SendPingTimeout, h2PingTimeout
	h2SendPingTimeout, h2PingTimeout = 300*time.Millisecond, 300*time.Millisecond
	defer func() { h2SendPingTimeout, h2PingTimeout = sendPing, pingTimeout }()

	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(4), Subject: pkix.Name{CommonName: "relay.example.com"},
		DNSNames: []string{"relay.example.com"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
	}
	der, _ := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	dir := t.TempDir()
	cf, kf := filepath.Join(dir, "c.pem"), filepath.Join(dir, "k.pem")
	os.WriteFile(cf, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600)
	kb, _ := x509.MarshalECPrivateKey(key)
	os.WriteFile(kf, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: kb}), 0o600)
	leaf, _ := x509.ParseCertificate(der)
	pool := x509.NewCertPool()
	pool.AddCert(leaf)

	m := baseConfig()
	m["tls"], m["cert_file"], m["key_file"] = "files", cf, kf
	addr, stop := start(t, m)
	defer stop()

	c, err := tls.Dial("tcp", addr, &tls.Config{ServerName: "relay.example.com", RootCAs: pool, NextProtos: []string{"h2"}})
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if p := c.ConnectionState().NegotiatedProtocol; p != "h2" {
		t.Fatalf("ALPN %q", p)
	}
	if _, err := io.WriteString(c, http2.ClientPreface); err != nil {
		t.Fatal(err)
	}
	fr := http2.NewFramer(c, c)
	if err := fr.WriteSettings(); err != nil {
		t.Fatal(err)
	}
	// From here on the client acknowledges the server's settings and then
	// goes silent: no PING answers. Without liveness probing the server
	// would keep the connection for IdleTimeout (2 minutes) or, with an
	// open stream, indefinitely.
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	pinged := false
	for {
		f, err := fr.ReadFrame()
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				t.Fatalf("connection still open after 5 s (pinged %v)", pinged)
			}
			break // closed by the server
		}
		switch f := f.(type) {
		case *http2.SettingsFrame:
			if !f.IsAck() {
				if err := fr.WriteSettingsAck(); err != nil {
					t.Fatal(err)
				}
			}
		case *http2.PingFrame:
			if !f.IsAck() {
				pinged = true
			}
		}
	}
	if !pinged {
		t.Fatal("closed without a PING first")
	}
}
