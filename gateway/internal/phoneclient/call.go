package phoneclient

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"

	"github.com/coder/websocket"

	"simlink/gateway/internal/noise"
)

// CallConn is the phone's end of a call channel (docs/transport.md 6.1 and
// 6.6). Messages are the plaintext of 6.1 (type byte + content; build them
// with the seal package). Send and Recv may run in different goroutines.
//
// As with coder/websocket underneath, a context that ends during Send or
// Recv closes the whole channel.
type CallConn struct {
	ws     *websocket.Conn
	send   *noise.CipherState // c2h; nil in plaintext mode
	recv   *noise.CipherState // h2c
	sealed bool
}

// Call opens a call channel: in sealed mode WebSocket {root}/c plus the
// Noise handshake, in plaintext mode {root}/v1/call with the bearer token.
func (c *Client) Call(ctx context.Context) (*CallConn, error) {
	u, err := wsURL(c.creds.Root)
	if err != nil {
		return nil, err
	}
	opts := &websocket.DialOptions{HTTPClient: c.http, CompressionMode: websocket.CompressionDisabled}
	if !c.creds.Sealed() {
		opts.HTTPHeader = http.Header{"Authorization": {"Bearer " + c.creds.Token}}
		ws, _, err := websocket.Dial(ctx, u+"/v1/call", opts)
		if err != nil {
			return nil, err
		}
		ws.SetReadLimit(1 << 20)
		return &CallConn{ws: ws}, nil
	}

	hs, err := c.initiator("c")
	if err != nil {
		return nil, err
	}
	ws, _, err := websocket.Dial(ctx, u+"/c", opts)
	if err != nil {
		return nil, err
	}
	ws.SetReadLimit(1 << 20)
	fail := func(err error) (*CallConn, error) {
		ws.CloseNow()
		return nil, err
	}
	msg1, err := hs.WriteMessage(nil)
	if err != nil {
		return fail(err)
	}
	if err := ws.Write(ctx, websocket.MessageBinary, msg1); err != nil {
		return fail(err)
	}
	typ, msg2, err := ws.Read(ctx)
	if err != nil {
		return fail(err)
	}
	if typ != websocket.MessageBinary {
		return fail(errors.New("phoneclient: call channel sent text"))
	}
	if _, err := hs.ReadMessage(msg2); err != nil {
		return fail(fmt.Errorf("%w: call handshake: %v", ErrBadResponse, err))
	}
	c2h, h2c, err := hs.Split()
	if err != nil {
		return fail(err)
	}
	return &CallConn{ws: ws, send: c2h, recv: h2c, sealed: true}, nil
}

func wsURL(root string) (string, error) {
	switch {
	case strings.HasPrefix(root, "https://"):
		return "wss://" + strings.TrimPrefix(root, "https://"), nil
	case strings.HasPrefix(root, "http://"):
		return "ws://" + strings.TrimPrefix(root, "http://"), nil
	}
	return "", errors.New("phoneclient: root must be http(s)")
}

// Send writes one message.
func (cc *CallConn) Send(ctx context.Context, msg []byte) error {
	out := msg
	if cc.sealed {
		var err error
		if out, err = cc.send.Encrypt(nil, nil, msg); err != nil {
			return err
		}
	}
	return cc.ws.Write(ctx, websocket.MessageBinary, out)
}

// Recv returns the next message.
func (cc *CallConn) Recv(ctx context.Context) ([]byte, error) {
	typ, b, err := cc.ws.Read(ctx)
	if err != nil {
		return nil, err
	}
	if typ != websocket.MessageBinary {
		cc.ws.Close(websocket.StatusUnsupportedData, "")
		return nil, errors.New("phoneclient: call channel sent text")
	}
	if !cc.sealed {
		return b, nil
	}
	pt, err := cc.recv.Decrypt(nil, nil, b)
	if err != nil {
		cc.ws.Close(websocket.StatusPolicyViolation, "")
		return nil, fmt.Errorf("%w: call message: %v", ErrBadResponse, err)
	}
	return pt, nil
}

// Close closes the channel with a WebSocket close code.
func (cc *CallConn) Close(code int, reason string) error {
	return cc.ws.Close(websocket.StatusCode(code), reason)
}

// CloseCode extracts the WebSocket close code from a Recv/Send error, or
// -1 if the error is not a close.
func CloseCode(err error) int { return int(websocket.CloseStatus(err)) }
