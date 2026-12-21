package phoneclient

import (
	"bytes"
	"context"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

func TestPairingLink(t *testing.T) {
	kp, _ := noise.GenerateKeyPair()
	pub := kp.Public
	l := PairingLink{Root: "https://relay.example.com/a/secret", Code: "123456", HomeKey: &pub}
	got, err := ParsePairingLink(l.String())
	if err != nil {
		t.Fatal(err)
	}
	if got.Root != l.Root || got.Code != l.Code || got.HomeKey == nil || *got.HomeKey != pub {
		t.Fatalf("round trip %+v", got)
	}
	if strings.Contains(l.String(), "%3D") {
		t.Errorf("padding in %q", l.String())
	}
	// Padded standard base64 for k is accepted too.
	std := "simlink://pair?u=" + base64.RawURLEncoding.EncodeToString([]byte("http://192.0.2.1:8080")) +
		"&c=9&k=" + strings.NewReplacer("+", "%2B", "/", "%2F", "=", "%3D").Replace(base64.StdEncoding.EncodeToString(pub[:]))
	got, err = ParsePairingLink(std)
	if err != nil || got.HomeKey == nil || *got.HomeKey != pub {
		t.Fatalf("std base64: %+v %v", got, err)
	}
	plain, err := ParsePairingLink("simlink://pair?u=" + base64.RawURLEncoding.EncodeToString([]byte("http://192.0.2.1:8080/")) + "&c=1")
	if err != nil || plain.HomeKey != nil || plain.Root != "http://192.0.2.1:8080" {
		t.Fatalf("plain: %+v %v", plain, err)
	}
	bad := []string{
		"https://pair?u=x&c=1",
		"simlink://other?u=x&c=1",
		"simlink://pair?c=1",
		"simlink://pair?u=" + base64.RawURLEncoding.EncodeToString([]byte("ftp://x")) + "&c=1",
		"simlink://pair?u=" + base64.RawURLEncoding.EncodeToString([]byte("https://x")),
		"simlink://pair?u=" + base64.RawURLEncoding.EncodeToString([]byte("https://x")) + "&c=1&k=AAAA",
		"simlink://pair?u=" + base64.RawURLEncoding.EncodeToString([]byte("https://x")) + "&c=1&k=",
	}
	for _, s := range bad {
		if _, err := ParsePairingLink(s); err == nil {
			t.Errorf("%q accepted", s)
		}
	}
}

func TestParseEvent(t *testing.T) {
	cases := []struct {
		in   string
		want Event
	}{
		{": keepalive", Event{Comment: "keepalive"}},
		{": connected", Event{Comment: "connected"}},
		{"event: sync\ndata: {\"seq\":3}", Event{Name: "sync", Data: `{"seq":3}`}},
		{"event: x\ndata: a\ndata: b", Event{Name: "x", Data: "a\nb"}},
		{"event:call\r\ndata:{}", Event{Name: "call", Data: "{}"}},
	}
	for _, c := range cases {
		if got := parseEvent(c.in); got != c.want {
			t.Errorf("%q: %+v", c.in, got)
		}
	}
	if !parseEvent(": keepalive").IsKeepalive() || parseEvent(": connected").IsKeepalive() {
		t.Error("IsKeepalive")
	}
}

func TestNewValidates(t *testing.T) {
	kp, _ := noise.GenerateKeyPair()
	if _, err := New(Credentials{}, Options{}); err == nil {
		t.Error("empty root accepted")
	}
	if _, err := New(Credentials{Root: "https://x", DeviceKey: &kp}, Options{}); err == nil {
		t.Error("half sealed accepted")
	}
	c, err := New(Credentials{Root: "https://x/"}, Options{})
	if err != nil || c.Credentials().Root != "https://x" || c.Credentials().Sealed() {
		t.Errorf("%v %+v", err, c.Credentials())
	}
}

// Plaintext call channel (transport.md 6.6): bearer token, raw messages.
func TestPlainCallChannel(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/call" || r.Header.Get("Authorization") != "Bearer tok" {
			http.Error(w, "no", http.StatusUnauthorized)
			return
		}
		ws, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		ctx := context.Background()
		for {
			typ, b, err := ws.Read(ctx)
			if err != nil {
				return
			}
			ws.Write(ctx, typ, b)
		}
	}))
	defer srv.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	c, _ := New(Credentials{Root: srv.URL, Token: "tok"}, Options{})
	cc, err := c.Call(ctx)
	if err != nil {
		t.Fatal(err)
	}
	msg, _ := seal.MarshalControl(map[string]any{"t": "ping", "n": 1})
	cc.Send(ctx, msg)
	got, err := cc.Recv(ctx)
	if err != nil || !bytes.Equal(got, msg) {
		t.Fatalf("%x %v", got, err)
	}
	cc.Close(1000, "")

	bad, _ := New(Credentials{Root: srv.URL, Token: "wrong"}, Options{})
	if _, err := bad.Call(ctx); err == nil {
		t.Error("wrong token accepted")
	}
}
