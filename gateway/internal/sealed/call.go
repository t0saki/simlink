package sealed

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync"
	"time"

	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/mux"
	"simlink/gateway/internal/noise"
)

// Call channel close codes chosen by this layer (WebSocket close codes,
// relayed to the phone by the edge).
const (
	// CloseUnknownDevice ends a "c" stream whose key belongs to no paired
	// device, or whose device was unpaired.
	CloseUnknownDevice = 1008
	// CloseBroken ends a channel that failed (undecryptable message,
	// overflowing send queue, stalled writes).
	CloseBroken = 1011
)

// Errors of call channel connections.
var (
	ErrCallClosed   = errors.New("sealed: call channel closed")
	ErrSendOverflow = errors.New("sealed: call channel send queue overflow")
)

// ServeCallStream serves one "c" stream (link.CallHandler,
// docs/transport.md 6.1): the first DATA is Noise message 1, the reply
// DATA is message 2 (empty payload), and from then on each DATA is one
// message encrypted with the implicit counter of its direction and empty
// AD. The decrypted channel goes to Config.Calls as a callconn.Conn.
func (s *Server) ServeCallStream(ctx context.Context, st mux.StreamConn) {
	if s.cfg.Calls == nil {
		st.Close(CloseUnknownDevice)
		return
	}
	hctx, cancel := context.WithTimeout(ctx, s.cfg.HandshakeTimeout)
	msg1, err := st.Read(hctx)
	cancel()
	if err != nil {
		st.Close(CloseBroken)
		return
	}
	hs, key, err := s.respond("c", msg1)
	if err != nil {
		s.log.Debug("sealed: c handshake rejected", "err", err)
		st.Close(CloseUnknownDevice)
		return
	}
	// Track the stream before checking the device: the unpair hook runs
	// after the removal is committed, so either the lookup below sees the
	// device gone or DropKey sees this stream and revokes it.
	revoked, revoke := context.WithCancel(context.Background())
	defer revoke()
	untrack := s.track(key, revoke)
	defer untrack()
	deviceID, paired, err := s.cfg.Devices.DeviceIDByStaticKey(ctx, key[:])
	if err != nil || !paired {
		if err != nil {
			s.log.Error("sealed: device lookup failed", "err", err)
		}
		st.Close(CloseUnknownDevice)
		return
	}
	msg2, err := hs.WriteMessage(nil)
	if err != nil {
		st.Close(CloseBroken)
		return
	}
	c2h, h2c, err := hs.Split()
	if err != nil {
		st.Close(CloseBroken)
		return
	}
	if revoked.Err() != nil {
		st.Close(CloseUnknownDevice)
		return
	}
	if err := st.Write(ctx, msg2); err != nil {
		st.Close(CloseBroken)
		return
	}

	cc := newCallConn(st, c2h, h2c, deviceID, s.cfg.CallSendQueue, s.cfg.CallWriteTimeout)
	// Runs at once if the device was unpaired since the lookup.
	unwatch := context.AfterFunc(revoked, func() { cc.Close(CloseUnknownDevice, "device unpaired") })
	defer unwatch()
	s.cfg.Calls.ServeCall(ctx, cc)
	// The handler must have closed the conn; make sure, then let queued
	// messages (the final "ended" state) reach the phone.
	cc.Close(1000, "")
	cc.wait()
}

// callConn is a callconn.Conn over a sealed "c" stream.
//
// Send encrypts at once (keeping the counter in send order) and queues the
// ciphertext; one writer goroutine drains the queue onto the stream. The
// queue is bounded: when it is full the peer or the network has stalled,
// and the channel is declared dead instead of blocking the caller, as
// callconn.Conn requires.
type callConn struct {
	st           mux.StreamConn
	c2h, h2c     *noise.CipherState
	device       string
	writeTimeout time.Duration

	queue      chan []byte
	closed     chan struct{} // Close or failure
	writerDone chan struct{}
	recvCtx    context.Context
	recvStop   context.CancelFunc
	writeCtx   context.Context
	writeStop  context.CancelFunc

	once  sync.Once
	mu    sync.Mutex
	code  int
	abort bool  // failed: do not flush the queue
	err   error // why the channel ended
}

var _ callconn.Conn = (*callConn)(nil)

func newCallConn(st mux.StreamConn, c2h, h2c *noise.CipherState, device string, queue int, writeTimeout time.Duration) *callConn {
	c := &callConn{
		st: st, c2h: c2h, h2c: h2c, device: device, writeTimeout: writeTimeout,
		queue:      make(chan []byte, queue),
		closed:     make(chan struct{}),
		writerDone: make(chan struct{}),
	}
	c.recvCtx, c.recvStop = context.WithCancel(context.Background())
	c.writeCtx, c.writeStop = context.WithCancel(context.Background())
	go c.writer()
	return c
}

// Recv implements callconn.Conn.
func (c *callConn) Recv(ctx context.Context) ([]byte, error) {
	select {
	case <-c.closed:
		return nil, c.endErr()
	default:
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(c.recvCtx, cancel)
	defer stop()
	ct, err := c.st.Read(ctx)
	if err != nil {
		select {
		case <-c.closed:
			return nil, c.endErr()
		default:
		}
		if errors.Is(err, io.EOF) {
			c.end(0, false, fmt.Errorf("%w: phone closed the channel", ErrCallClosed))
			return nil, c.endErr()
		}
		return nil, err
	}
	pt, err := c.c2h.Decrypt(nil, nil, ct)
	if err != nil {
		c.end(CloseBroken, true, fmt.Errorf("sealed: call message failed to decrypt: %w", err))
		return nil, c.endErr()
	}
	return pt, nil
}

// Send implements callconn.Conn. It never blocks on the network.
func (c *callConn) Send(ctx context.Context, msg []byte) error {
	select {
	case <-c.closed:
		return c.endErr()
	default:
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	ct, err := c.h2c.Encrypt(nil, nil, msg)
	if err != nil {
		c.end(CloseBroken, true, err)
		return c.endErr()
	}
	select {
	case c.queue <- ct:
		return nil
	default:
		c.end(CloseBroken, true, ErrSendOverflow)
		return ErrSendOverflow
	}
}

// Close implements callconn.Conn. Messages already queued are still
// delivered (briefly) before the stream's CLOSE carries the code.
func (c *callConn) Close(code int, reason string) error {
	c.end(code, false, ErrCallClosed)
	return nil
}

// DeviceID implements callconn.Conn.
func (c *callConn) DeviceID() string { return c.device }

// RemoteAddr implements callconn.Conn.
func (c *callConn) RemoteAddr() string { return c.st.RemoteIP() }

// end records the first reason the channel ended and wakes everyone.
func (c *callConn) end(code int, abort bool, err error) {
	c.once.Do(func() {
		c.mu.Lock()
		c.code, c.abort, c.err = code, abort, err
		c.mu.Unlock()
		close(c.closed)
		c.recvStop()
		if abort {
			c.writeStop()
		}
	})
}

func (c *callConn) endErr() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.err == nil {
		return ErrCallClosed
	}
	return c.err
}

func (c *callConn) wait() { <-c.writerDone }

// flushBudget bounds delivering the queue after Close.
const flushBudget = 2 * time.Second

func (c *callConn) writer() {
	defer close(c.writerDone)
	defer c.writeStop()
	for {
		select {
		case ct := <-c.queue:
			if !c.write(c.writeCtx, ct) {
				c.end(CloseBroken, true, fmt.Errorf("sealed: call write stalled or failed"))
				c.closeStream()
				return
			}
		case <-c.st.Done():
			// The stream ended under us (the phone left, home's connection
			// died).
			c.end(0, true, fmt.Errorf("%w: stream ended", ErrCallClosed))
			return
		case <-c.closed:
			c.mu.Lock()
			abort := c.abort
			c.mu.Unlock()
			if !abort {
				ctx, cancel := context.WithTimeout(c.writeCtx, flushBudget)
				c.flush(ctx)
				cancel()
			}
			c.closeStream()
			return
		}
	}
}

func (c *callConn) flush(ctx context.Context) {
	for {
		select {
		case ct := <-c.queue:
			if !c.write(ctx, ct) {
				return
			}
		default:
			return
		}
	}
}

func (c *callConn) write(ctx context.Context, ct []byte) bool {
	wctx, cancel := context.WithTimeout(ctx, c.writeTimeout)
	defer cancel()
	return c.st.Write(wctx, ct) == nil
}

func (c *callConn) closeStream() {
	c.mu.Lock()
	code := c.code
	c.mu.Unlock()
	if code < 0 || code > 0xFFFF {
		code = CloseBroken
	}
	c.st.Close(uint16(code))
}
