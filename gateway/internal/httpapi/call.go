package httpapi

import (
	"context"
	"errors"
	"net"
	"net/http"
	"sync"
	"time"

	"github.com/coder/websocket"

	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/store"
)

const (
	// callReadLimit caps one incoming message. Control messages are a few
	// hundred bytes once padded and audio frames 165; anything near this
	// is not a call channel.
	callReadLimit = 64 << 10
	// callSendQueue is how many messages may wait for the socket (about
	// 300 ms of audio). The call layer drops audio in front of it.
	callSendQueue = 16
	// callSendWait is how long Send waits for room before it declares the
	// peer stalled; the callconn contract forbids blocking for seconds.
	callSendWait = 2 * time.Second
	// callWriteTimeout bounds one socket write.
	callWriteTimeout = 10 * time.Second
	// callDrainTimeout bounds delivering what was queued before a close.
	callDrainTimeout = 2 * time.Second
)

var (
	errSendStalled = errors.New("httpapi: call channel peer is not reading")
	errNotBinary   = errors.New("httpapi: call channel carries binary messages only")
)

// GET /v1/call: the plaintext call channel (docs/transport.md 6.6). The
// device is authenticated like every other request (Bearer token in
// plaintext mode); each binary message is a 6.1 plaintext as is.
func (a *api) callChannel(w http.ResponseWriter, r *http.Request, dev store.Device) {
	if a.calls == nil {
		a.fail(w, r, core.ErrModemOffline)
		return
	}
	// A server-wide timeout must not cut a call; liveness is the call
	// layer's job.
	rc := http.NewResponseController(w)
	_ = rc.SetReadDeadline(time.Time{})
	_ = rc.SetWriteDeadline(time.Time{})
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{CompressionMode: websocket.CompressionDisabled})
	if err != nil {
		a.log.Info("call channel: upgrade failed", "err", err)
		return
	}
	ws.SetReadLimit(callReadLimit)
	c := newWSCallConn(ws, dev.ID, a.addr(r))
	a.calls.ServeCall(r.Context(), c)
	_ = c.Close(int(websocket.StatusGoingAway), "")
}

// wsCallConn adapts a WebSocket to callconn.Conn. Sends go through a
// bounded queue and one writer goroutine, so a stalled peer makes Send
// fail within callSendWait instead of blocking the call.
type wsCallConn struct {
	ws   *websocket.Conn
	dev  string
	addr string

	q          chan []byte
	closing    chan struct{}
	closeOnce  sync.Once
	writerDone chan struct{}
}

var _ callconn.Conn = (*wsCallConn)(nil)

func newWSCallConn(ws *websocket.Conn, dev, addr string) *wsCallConn {
	c := &wsCallConn{
		ws: ws, dev: dev, addr: addr,
		q:          make(chan []byte, callSendQueue),
		closing:    make(chan struct{}),
		writerDone: make(chan struct{}),
	}
	go c.writer()
	return c
}

func (c *wsCallConn) DeviceID() string   { return c.dev }
func (c *wsCallConn) RemoteAddr() string { return c.addr }

// Recv returns the next binary message. A text message breaks the
// protocol and closes the channel.
func (c *wsCallConn) Recv(ctx context.Context) ([]byte, error) {
	typ, b, err := c.ws.Read(ctx)
	if err != nil {
		return nil, err
	}
	if typ != websocket.MessageBinary {
		_ = c.Close(int(websocket.StatusUnsupportedData), "binary messages only")
		return nil, errNotBinary
	}
	return b, nil
}

// Send queues msg for the writer. It waits at most callSendWait for room.
func (c *wsCallConn) Send(ctx context.Context, msg []byte) error {
	select {
	case <-c.closing:
		return net.ErrClosed
	default:
	}
	select {
	case c.q <- msg:
		return nil
	default:
	}
	t := time.NewTimer(callSendWait)
	defer t.Stop()
	select {
	case c.q <- msg:
		return nil
	case <-c.closing:
		return net.ErrClosed
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return errSendStalled
	}
}

func (c *wsCallConn) writer() {
	defer close(c.writerDone)
	for {
		select {
		case m := <-c.q:
			if !c.write(context.Background(), m) {
				return
			}
		case <-c.closing:
			// Deliver what was queued before the close (typically the
			// final "ended"), within a bound.
			ctx, cancel := context.WithTimeout(context.Background(), callDrainTimeout)
			defer cancel()
			for {
				select {
				case m := <-c.q:
					if !c.write(ctx, m) {
						return
					}
				default:
					return
				}
			}
		}
	}
}

func (c *wsCallConn) write(ctx context.Context, m []byte) bool {
	ctx, cancel := context.WithTimeout(ctx, callWriteTimeout)
	defer cancel()
	if err := c.ws.Write(ctx, websocket.MessageBinary, m); err != nil {
		_ = c.ws.CloseNow()
		return false
	}
	return true
}

// Close flushes queued messages, then closes with code. Later calls and
// concurrent ones return once the first has finished.
func (c *wsCallConn) Close(code int, reason string) error {
	var err error
	c.closeOnce.Do(func() {
		close(c.closing)
		select {
		case <-c.writerDone:
		case <-time.After(callDrainTimeout + time.Second):
		}
		err = c.ws.Close(websocket.StatusCode(code), reason)
		if errors.Is(err, net.ErrClosed) {
			err = nil
		}
	})
	return err
}
