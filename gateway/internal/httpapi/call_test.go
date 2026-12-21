package httpapi_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/httpapi"
)

func callURL(base string) string { return "ws" + strings.TrimPrefix(base, "http") + "/v1/call" }

func bearerHeader(token string) *websocket.DialOptions {
	return &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": {"Bearer " + token}}}
}

// GET /v1/call upgrades an authenticated request and hands the handler a
// Conn for the paired device; messages pass through unchanged in both
// directions and the handler's close code reaches the phone.
func TestCallChannelMount(t *testing.T) {
	devices := make(chan string, 4)
	handler := callconn.HandlerFunc(func(ctx context.Context, c callconn.Conn) {
		devices <- c.DeviceID()
		for {
			msg, err := c.Recv(ctx)
			if err != nil {
				return
			}
			if string(msg) == "bye" {
				_ = c.Send(ctx, []byte("ended"))
				_ = c.Close(1000, "")
				return
			}
			if err := c.Send(ctx, append([]byte("echo:"), msg...)); err != nil {
				return
			}
		}
	})
	f := newFixture(t, core.Config{}, httpapi.Options{Calls: handler})
	f.token, f.devID = f.pairHTTP("phone")
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	for _, token := range []string{"", "not-a-token"} {
		opts := &websocket.DialOptions{}
		if token != "" {
			opts = bearerHeader(token)
		}
		_, resp, err := websocket.Dial(ctx, callURL(f.srv.URL), opts)
		if err == nil || resp == nil || resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("token %q: want 401 before the upgrade, got %v / %v", token, resp, err)
		}
	}

	ws, _, err := websocket.Dial(ctx, callURL(f.srv.URL), bearerHeader(f.token))
	if err != nil {
		t.Fatal(err)
	}
	if dev := <-devices; dev != f.devID {
		t.Errorf("handler saw device %q, want %q", dev, f.devID)
	}
	if err := ws.Write(ctx, websocket.MessageBinary, []byte{0x01, 0x02, 0x03}); err != nil {
		t.Fatal(err)
	}
	typ, b, err := ws.Read(ctx)
	if err != nil || typ != websocket.MessageBinary || !bytes.Equal(b, []byte("echo:\x01\x02\x03")) {
		t.Fatalf("echo: %v %q %v", typ, b, err)
	}
	if err := ws.Write(ctx, websocket.MessageBinary, []byte("bye")); err != nil {
		t.Fatal(err)
	}
	if _, b, err = ws.Read(ctx); err != nil || string(b) != "ended" {
		t.Fatalf("final message: %q %v (it must be flushed before the close)", b, err)
	}
	if _, _, err = ws.Read(ctx); websocket.CloseStatus(err) != websocket.StatusNormalClosure {
		t.Fatalf("want close 1000, got %v", err)
	}

	// Text messages are not part of the protocol.
	ws2, _, err := websocket.Dial(ctx, callURL(f.srv.URL), bearerHeader(f.token))
	if err != nil {
		t.Fatal(err)
	}
	<-devices
	if err := ws2.Write(ctx, websocket.MessageText, []byte("hello")); err != nil {
		t.Fatal(err)
	}
	if _, _, err = ws2.Read(ctx); websocket.CloseStatus(err) != websocket.StatusUnsupportedData {
		t.Fatalf("text message: want close 1003, got %v", err)
	}
}

// Without a call handler the endpoint is 503 modem_offline, not a 404.
func TestCallChannelUnavailable(t *testing.T) {
	f := paired(t)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, resp, err := websocket.Dial(ctx, callURL(f.srv.URL), bearerHeader(f.token))
	if err == nil || resp == nil || resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("want 503, got %v / %v", resp, err)
	}
	var e apiError
	raw, _ := io.ReadAll(resp.Body)
	if json.Unmarshal(raw, &e) != nil || e.Error.Code != "modem_offline" {
		t.Errorf("body %s", raw)
	}
}

// A phone that stops reading must make Send fail within a bounded time
// instead of blocking the call layer.
func TestCallChannelSendIsBounded(t *testing.T) {
	result := make(chan error, 1)
	handler := callconn.HandlerFunc(func(ctx context.Context, c callconn.Conn) {
		defer c.Close(1000, "")
		big := make([]byte, 60<<10)
		for {
			start := time.Now()
			err := c.Send(ctx, big)
			if err != nil {
				result <- err
				return
			}
			if d := time.Since(start); d > 5*time.Second {
				result <- errors.New("Send blocked for " + d.String())
				return
			}
		}
	})
	f := newFixture(t, core.Config{}, httpapi.Options{Calls: handler})
	f.token, f.devID = f.pairHTTP("phone")
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, callURL(f.srv.URL), bearerHeader(f.token))
	if err != nil {
		t.Fatal(err)
	}
	defer ws.CloseNow()
	// The phone never reads.
	select {
	case err := <-result:
		if err == nil || strings.Contains(err.Error(), "blocked") {
			t.Fatalf("Send: %v", err)
		}
	case <-ctx.Done():
		t.Fatal("Send never failed against a peer that does not read")
	}
}
