package mux

import (
	"context"
	"errors"
	"fmt"
	"net"
	"sync"

	"github.com/coder/websocket"
)

// Transport carries whole binary messages: one frame per message. The
// session reads from one goroutine and serialises its writes.
//
// A transport must tolerate Close being called while a ReadMessage or
// WriteMessage is blocked, and must unblock them.
type Transport interface {
	// ReadMessage returns the next binary message.
	ReadMessage(ctx context.Context) ([]byte, error)
	// WriteMessage sends one binary message.
	WriteMessage(ctx context.Context, msg []byte) error
	// Close closes the connection with a WebSocket close code.
	Close(code int, reason string) error
}

// ErrTextMessage is returned when the peer sends a WebSocket text message;
// the protocol only uses binary messages.
var ErrTextMessage = errors.New("mux: unexpected text message")

// WebSocket adapts a coder/websocket connection. The caller sets the read
// limit (SetReadLimit) before handing the connection over.
//
// Note that coder/websocket closes the whole connection when the context of
// a Read or Write ends; the session therefore never passes per-stream
// contexts down here, only its own lifetime and write timeout.
func WebSocket(c *websocket.Conn) Transport { return wsTransport{c} }

type wsTransport struct{ c *websocket.Conn }

func (w wsTransport) ReadMessage(ctx context.Context) ([]byte, error) {
	typ, b, err := w.c.Read(ctx)
	if err != nil {
		return nil, err
	}
	if typ != websocket.MessageBinary {
		return nil, ErrTextMessage
	}
	return b, nil
}

func (w wsTransport) WriteMessage(ctx context.Context, msg []byte) error {
	return w.c.Write(ctx, websocket.MessageBinary, msg)
}

func (w wsTransport) Close(code int, reason string) error {
	return w.c.Close(websocket.StatusCode(code), reason)
}

// Pipe returns two connected in-memory transports. It exists for tests (of
// this package and of the packages built on it): messages are copied, each
// direction buffers a few messages, and closing either end closes both,
// recording the code so a test can inspect it.
func Pipe() (a, b *PipeTransport) {
	shared := &pipeShared{done: make(chan struct{})}
	ab := make(chan []byte, 16)
	ba := make(chan []byte, 16)
	return &PipeTransport{shared: shared, in: ba, out: ab}, &PipeTransport{shared: shared, in: ab, out: ba}
}

type pipeShared struct {
	once   sync.Once
	done   chan struct{}
	mu     sync.Mutex
	code   int
	reason string
}

// PipeTransport is one end of Pipe.
type PipeTransport struct {
	shared *pipeShared
	in     <-chan []byte
	out    chan<- []byte
}

// ErrPipeClosed is returned by a closed PipeTransport.
var ErrPipeClosed = fmt.Errorf("mux: pipe closed: %w", net.ErrClosed)

// ReadMessage implements Transport.
func (p *PipeTransport) ReadMessage(ctx context.Context) ([]byte, error) {
	select {
	case m := <-p.in:
		return m, nil
	case <-p.shared.done:
		return nil, ErrPipeClosed
	case <-ctx.Done():
		p.Close(1011, "read cancelled")
		return nil, ctx.Err()
	}
}

// WriteMessage implements Transport.
func (p *PipeTransport) WriteMessage(ctx context.Context, msg []byte) error {
	m := append([]byte(nil), msg...)
	select {
	case <-p.shared.done:
		return ErrPipeClosed
	default:
	}
	select {
	case p.out <- m:
		return nil
	case <-p.shared.done:
		return ErrPipeClosed
	case <-ctx.Done():
		p.Close(1011, "write cancelled")
		return ctx.Err()
	}
}

// Close implements Transport. The first close wins.
func (p *PipeTransport) Close(code int, reason string) error {
	p.shared.once.Do(func() {
		p.shared.mu.Lock()
		p.shared.code, p.shared.reason = code, reason
		p.shared.mu.Unlock()
		close(p.shared.done)
	})
	return nil
}

// Closed is closed once either end has been closed.
func (p *PipeTransport) Closed() <-chan struct{} { return p.shared.done }

// CloseCode returns the code of the first Close (0 while open).
func (p *PipeTransport) CloseCode() int {
	p.shared.mu.Lock()
	defer p.shared.mu.Unlock()
	return p.shared.code
}
