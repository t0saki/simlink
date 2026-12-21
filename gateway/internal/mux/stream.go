package mux

import (
	"context"
	"io"
	"sync"
)

type streamState int

const (
	stateOpen streamState = iota
	stateRemoteClosed
	stateLocalClosed
	stateFailed
)

// StreamConn is what the stream handlers on either side need from a
// stream. *Stream implements it; tests may substitute their own.
type StreamConn interface {
	// Kind is the entry the stream came from.
	Kind() Kind
	// RemoteIP is the phone's address as the edge saw it ("" if unknown).
	RemoteIP() string
	// Read returns the next DATA payload. After the peer's CLOSE it returns
	// what was already queued, then io.EOF.
	Read(ctx context.Context) ([]byte, error)
	// Write sends one DATA frame.
	Write(ctx context.Context, p []byte) error
	// Close ends the stream, sending CLOSE with code (0: no code).
	Close(code uint16) error
	// Done is closed when the stream has ended for any reason.
	Done() <-chan struct{}
	// Context is cancelled when the stream ends.
	Context() context.Context
}

var _ StreamConn = (*Stream)(nil)

// Stream is one logical stream. Read may be called from one goroutine and
// Write from another; Close may be called from anywhere.
type Stream struct {
	s        *Session
	id       uint32
	kind     Kind
	remoteIP string
	ctx      context.Context
	cancel   context.CancelFunc

	mu     sync.Mutex
	queue  [][]byte
	queued int
	state  streamState
	code   uint16
	err    error
	wake   chan struct{}
	done   chan struct{}
}

func newStream(s *Session, id uint32, kind Kind, ip string) *Stream {
	ctx, cancel := context.WithCancel(context.Background())
	return &Stream{
		s: s, id: id, kind: kind, remoteIP: ip, ctx: ctx, cancel: cancel,
		wake: make(chan struct{}, 1),
		done: make(chan struct{}),
	}
}

// ID is the stream id.
func (st *Stream) ID() uint32 { return st.id }

// Kind implements StreamConn.
func (st *Stream) Kind() Kind { return st.kind }

// RemoteIP implements StreamConn.
func (st *Stream) RemoteIP() string { return st.remoteIP }

// Done implements StreamConn.
func (st *Stream) Done() <-chan struct{} { return st.done }

// Context implements StreamConn.
func (st *Stream) Context() context.Context { return st.ctx }

// Session returns the connection the stream runs on.
func (st *Stream) Session() *Session { return st.s }

// RemoteCloseCode returns the code of the peer's CLOSE; ok is false if the
// peer has not closed the stream (or closed it without a code).
func (st *Stream) RemoteCloseCode() (code uint16, ok bool) {
	st.mu.Lock()
	defer st.mu.Unlock()
	return st.code, st.state == stateRemoteClosed && st.code != 0
}

// Err returns nil while the stream is open, io.EOF after the peer closed
// it, ErrStreamClosed after a local Close, or the failure (ErrOverflow,
// ErrConnLost…).
func (st *Stream) Err() error {
	st.mu.Lock()
	defer st.mu.Unlock()
	return st.err
}

// deliver queues a DATA payload. It returns false if the queue bound would
// be exceeded; the caller then resets the stream.
func (st *Stream) deliver(p []byte) bool {
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.state != stateOpen {
		return true // ended locally; the frame is simply dropped
	}
	cfg := st.s.cfg
	if len(st.queue) > 0 && (len(st.queue) >= cfg.StreamQueueFrames || st.queued+len(p) > cfg.StreamQueueBytes) {
		return false
	}
	if !st.s.reserve(len(p)) {
		return false
	}
	st.queue = append(st.queue, p)
	st.queued += len(p)
	select {
	case st.wake <- struct{}{}:
	default:
	}
	return true
}

// end moves the stream to a terminal state once and reports whether this
// call did it. A local close or failure discards unread data; a remote
// close keeps it for Read.
func (st *Stream) end(state streamState, code uint16, err error) bool {
	st.mu.Lock()
	if st.state != stateOpen {
		if state == stateLocalClosed && st.state == stateRemoteClosed {
			// Closing after the peer did: drop the leftovers, report closed.
			st.dropLocked()
			st.state, st.err = stateLocalClosed, ErrStreamClosed
		}
		st.mu.Unlock()
		return false
	}
	st.state, st.code = state, code
	switch state {
	case stateRemoteClosed:
		st.err = io.EOF
	case stateLocalClosed:
		st.err = ErrStreamClosed
		st.dropLocked()
	default:
		st.err = err
	}
	st.mu.Unlock()
	close(st.done)
	st.cancel()
	return true
}

// discard drops unread data (after a reset nothing more is delivered).
func (st *Stream) discard() {
	st.mu.Lock()
	st.dropLocked()
	st.mu.Unlock()
}

// dropLocked drops unread data and returns its bytes to the session.
func (st *Stream) dropLocked() {
	st.s.release(st.queued)
	st.queue, st.queued = nil, 0
}

// Read implements StreamConn.
func (st *Stream) Read(ctx context.Context) ([]byte, error) {
	for {
		st.mu.Lock()
		if len(st.queue) > 0 {
			p := st.queue[0]
			st.queue[0] = nil
			st.queue = st.queue[1:]
			st.queued -= len(p)
			st.s.release(len(p))
			st.mu.Unlock()
			return p, nil
		}
		if st.state != stateOpen {
			err := st.err
			st.mu.Unlock()
			return nil, err
		}
		st.mu.Unlock()
		select {
		case <-st.wake:
		case <-st.done:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
}

// Write implements StreamConn.
func (st *Stream) Write(ctx context.Context, p []byte) error {
	if HeaderLen+len(p) > st.s.cfg.MaxFrame {
		return ErrFrameTooLarge
	}
	if err := st.Err(); err != nil {
		if err == io.EOF {
			return ErrStreamClosed
		}
		return err
	}
	return st.s.writeFrame(ctx, Frame{Type: FrameData, Stream: st.id, Payload: p})
}

// Close implements StreamConn. It is idempotent; only the first close of a
// stream the peer has not closed sends a CLOSE frame.
func (st *Stream) Close(code uint16) error {
	if st.end(stateLocalClosed, 0, nil) {
		st.s.remove(st)
		st.s.sendCtrl(Frame{Type: FrameClose, Stream: st.id, Payload: EncodeClose(code)}, true)
	}
	return nil
}
