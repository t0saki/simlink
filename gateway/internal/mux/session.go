package mux

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"sync"
	"sync/atomic"
	"time"
)

// Role says which end of the connection a Session is.
type Role int

const (
	// RoleEdge opens streams and allocates their ids.
	RoleEdge Role = iota + 1
	// RoleHome accepts streams.
	RoleHome
)

func (r Role) String() string {
	switch r {
	case RoleEdge:
		return "edge"
	case RoleHome:
		return "home"
	default:
		return fmt.Sprintf("Role(%d)", int(r))
	}
}

// Stream CLOSE codes used by this package. On a "c" stream the code is a
// WebSocket close code, so these are valid ones.
const (
	// CodeOverflow resets a stream whose reader fell too far behind, or
	// refuses a stream when home's accept backlog is full ("try again
	// later").
	CodeOverflow uint16 = 1013
)

// Defaults for Config.
const (
	DefaultPingInterval      = 20 * time.Second
	DefaultDeadTimeout       = 45 * time.Second
	DefaultWriteTimeout      = 10 * time.Second
	DefaultStreamQueueFrames = 256
	DefaultStreamQueueBytes  = 4 << 20
	DefaultAcceptBacklog     = 64
	DefaultMaxUnaryStreams   = 256
	DefaultMaxEventStreams   = 32
	DefaultMaxCallStreams    = 32
	DefaultSessionQueueBytes = 32 << 20
	// DefaultMaxFrame bounds one frame (header included). An "x" request
	// body is at most 1 MiB; responses and sealed frames are allowed more.
	// Set the WebSocket read limit to the same value on both ends.
	DefaultMaxFrame = 16<<20 + HeaderLen
)

// Config tunes a Session. Zero values mean the defaults above.
type Config struct {
	// PingInterval is how often a PING is sent.
	PingInterval time.Duration
	// DeadTimeout: a connection that delivers no frame at all for this long
	// is closed.
	DeadTimeout time.Duration
	// WriteTimeout bounds a single frame write; a write that takes longer
	// means the connection is stalled, and it is closed.
	WriteTimeout time.Duration
	// StreamQueueFrames and StreamQueueBytes bound what one stream may hold
	// unread. See Session for the overflow policy.
	StreamQueueFrames int
	StreamQueueBytes  int
	// SessionQueueBytes bounds the bytes queued unread across all streams
	// of the session (at least MaxFrame). A DATA frame that does not fit
	// resets its stream, as the per-stream bounds do.
	SessionQueueBytes int
	// AcceptBacklog is how many opened streams may wait for Accept (home).
	AcceptBacklog int
	// MaxUnaryStreams, MaxEventStreams and MaxCallStreams cap how many
	// streams of each kind home keeps open on one connection; an OPEN
	// beyond the cap is refused with CodeOverflow. Together with
	// SessionQueueBytes they bound what one connection can cost home,
	// whatever the edge sends.
	MaxUnaryStreams int
	MaxEventStreams int
	MaxCallStreams  int
	// MaxFrame is the largest frame Stream.Write will send.
	MaxFrame int
}

func (c Config) withDefaults() Config {
	if c.PingInterval <= 0 {
		c.PingInterval = DefaultPingInterval
	}
	if c.DeadTimeout <= 0 {
		c.DeadTimeout = DefaultDeadTimeout
	}
	if c.WriteTimeout <= 0 {
		c.WriteTimeout = DefaultWriteTimeout
	}
	if c.StreamQueueFrames <= 0 {
		c.StreamQueueFrames = DefaultStreamQueueFrames
	}
	if c.StreamQueueBytes <= 0 {
		c.StreamQueueBytes = DefaultStreamQueueBytes
	}
	if c.AcceptBacklog <= 0 {
		c.AcceptBacklog = DefaultAcceptBacklog
	}
	if c.MaxFrame <= 0 {
		c.MaxFrame = DefaultMaxFrame
	}
	if c.SessionQueueBytes <= 0 {
		c.SessionQueueBytes = DefaultSessionQueueBytes
	}
	if c.SessionQueueBytes < c.MaxFrame {
		c.SessionQueueBytes = c.MaxFrame
	}
	if c.MaxUnaryStreams <= 0 {
		c.MaxUnaryStreams = DefaultMaxUnaryStreams
	}
	if c.MaxEventStreams <= 0 {
		c.MaxEventStreams = DefaultMaxEventStreams
	}
	if c.MaxCallStreams <= 0 {
		c.MaxCallStreams = DefaultMaxCallStreams
	}
	return c
}

// maxStreams is the cap on open streams of kind k (home).
func (c Config) maxStreams(k Kind) int {
	switch k {
	case KindUnary:
		return c.MaxUnaryStreams
	case KindEvents:
		return c.MaxEventStreams
	default:
		return c.MaxCallStreams
	}
}

// Errors reported by sessions and streams.
var (
	// ErrConnLost: the connection under the stream died. Session.Err says why.
	ErrConnLost = errors.New("mux: connection lost")
	// ErrSessionClosed is the cause after a local Session.Close.
	ErrSessionClosed = errors.New("mux: session closed")
	// ErrDead is the cause when nothing arrived for DeadTimeout.
	ErrDead = errors.New("mux: no frames from peer, connection presumed dead")
	// ErrOverflow: the stream was reset because its reader fell behind.
	ErrOverflow = errors.New("mux: stream reset, reader too slow")
	// ErrStreamClosed: the stream was closed locally (or refused).
	ErrStreamClosed = errors.New("mux: stream closed")
	// ErrFrameTooLarge: Stream.Write was given more than MaxFrame allows.
	ErrFrameTooLarge = errors.New("mux: frame too large")
	// ErrWrongRole: Open on home or Accept on the edge.
	ErrWrongRole = errors.New("mux: operation not valid for this role")
	// ErrIDsExhausted: 2^32-1 streams were opened on one connection.
	ErrIDsExhausted = errors.New("mux: stream ids exhausted")
)

// Session multiplexes streams over one Transport.
//
// Reading: a single goroutine reads frames and never blocks on a stream.
// Each stream has a bounded queue (StreamQueueFrames frames and
// StreamQueueBytes bytes; a single frame is always accepted into an empty
// queue), and all streams together hold at most SessionQueueBytes. A DATA
// frame that would exceed either bound resets that stream: it
// fails locally with ErrOverflow and a CLOSE with CodeOverflow goes to the
// peer, while every other stream carries on. So a slow consumer (a phone
// on a slow or lossy link, a stuck handler) costs only its own stream,
// and the app reconnects it, instead of stalling the connection reader and
// with it every other stream. The bound is generous (seconds of audio,
// hundreds of events) so this only triggers for a reader that is truly
// stuck.
//
// Writing: frames are written one at a time. Stream writes wait for their
// turn subject to the caller's context; once a frame is on its way it is
// bounded by WriteTimeout and a timeout kills the connection (a stalled
// TCP connection is useless to every stream on it). Replies the reader
// must send (PONG, CLOSE) go through a separate queue drained by its own
// goroutine so the reader never blocks on the network.
type Session struct {
	t       Transport
	role    Role
	cfg     Config
	created time.Time

	ioCtx    context.Context // ends after shutdown has closed the transport
	ioCancel context.CancelFunc
	writeSem chan struct{}
	ctrl     chan []byte
	accept   chan *Stream

	// openMu keeps OPEN frames on the wire in id order (home rejects an id
	// that is not larger than every id before it).
	openMu sync.Mutex

	mu         sync.Mutex
	streams    map[uint32]*Stream
	counts     [4]int // active streams per Kind
	nextID     uint32 // edge: last id allocated
	lastOpened uint32 // home: highest id seen in OPEN
	closed     bool
	err        error

	queued   atomic.Int64 // bytes queued unread across all streams
	lastRecv atomic.Int64 // unix nanoseconds
	done     chan struct{}
	once     sync.Once
	wg       sync.WaitGroup
}

// NewSession starts a session over t. It owns t from now on.
func NewSession(t Transport, role Role, cfg Config) *Session {
	cfg = cfg.withDefaults()
	ioCtx, ioCancel := context.WithCancel(context.Background())
	s := &Session{
		t:        t,
		role:     role,
		cfg:      cfg,
		created:  time.Now(),
		ioCtx:    ioCtx,
		ioCancel: ioCancel,
		writeSem: make(chan struct{}, 1),
		ctrl:     make(chan []byte, 256),
		accept:   make(chan *Stream, cfg.AcceptBacklog),
		streams:  map[uint32]*Stream{},
		done:     make(chan struct{}),
	}
	s.lastRecv.Store(s.created.UnixNano())
	s.wg.Add(3)
	go s.readLoop()
	go s.ctrlLoop()
	go s.keepalive()
	return s
}

// Role returns the session's role.
func (s *Session) Role() Role { return s.role }

// Created is when the session started; the edge prefers older connections.
func (s *Session) Created() time.Time { return s.created }

// LastReceived is when the last frame of any kind arrived.
func (s *Session) LastReceived() time.Time { return time.Unix(0, s.lastRecv.Load()) }

// Done is closed when the session has ended.
func (s *Session) Done() <-chan struct{} { return s.done }

// Err returns why the session ended, or nil while it runs.
func (s *Session) Err() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.err
}

// NumStreams returns the number of active streams.
func (s *Session) NumStreams() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.counts[KindUnary] + s.counts[KindEvents] + s.counts[KindCall]
}

// NumStreamsOf returns the number of active streams of one kind.
func (s *Session) NumStreamsOf(k Kind) int {
	if !k.Valid() {
		return 0
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.counts[k]
}

// Close ends the session and every stream on it with a normal close.
func (s *Session) Close() error {
	s.shutdown(1000, "", ErrSessionClosed)
	return nil
}

// Wait blocks until the session's goroutines have exited (after Done).
func (s *Session) Wait() { s.wg.Wait() }

// Open starts a new stream (edge only). The OPEN frame has been written
// when Open returns.
func (s *Session) Open(ctx context.Context, kind Kind, remoteIP string) (*Stream, error) {
	if s.role != RoleEdge {
		return nil, ErrWrongRole
	}
	if !kind.Valid() {
		return nil, fmt.Errorf("mux: invalid kind %d", kind)
	}
	if len(remoteIP) > MaxRemoteIPLen {
		remoteIP = remoteIP[:MaxRemoteIPLen]
	}
	s.openMu.Lock()
	defer s.openMu.Unlock()
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, ErrConnLost
	}
	if s.nextID == ^uint32(0) {
		s.mu.Unlock()
		return nil, ErrIDsExhausted
	}
	s.nextID++
	st := newStream(s, s.nextID, kind, remoteIP)
	s.streams[st.id] = st
	s.counts[kind]++
	s.mu.Unlock()

	if err := s.writeFrame(ctx, Frame{Type: FrameOpen, Stream: st.id, Payload: EncodeOpen(kind, remoteIP)}); err != nil {
		s.remove(st)
		st.end(stateFailed, 0, err)
		return nil, err
	}
	return st, nil
}

// Accept returns the next stream the edge opened (home only).
func (s *Session) Accept(ctx context.Context) (*Stream, error) {
	if s.role != RoleHome {
		return nil, ErrWrongRole
	}
	select {
	case <-s.done:
		return nil, s.lostErr()
	default:
	}
	select {
	case st := <-s.accept:
		return st, nil
	case <-s.done:
		return nil, s.lostErr()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (s *Session) lostErr() error {
	if err := s.Err(); err != nil && !errors.Is(err, ErrConnLost) {
		return fmt.Errorf("%w: %w", ErrConnLost, err)
	}
	return ErrConnLost
}

// shutdown ends the session once: streams fail, the transport is closed
// with code, and the I/O goroutines stop.
func (s *Session) shutdown(code int, reason string, cause error) {
	s.once.Do(func() {
		s.mu.Lock()
		s.closed = true
		s.err = cause
		streams := s.streams
		s.streams = map[uint32]*Stream{}
		s.counts = [4]int{}
		s.mu.Unlock()
		lost := s.lostErr()
		for _, st := range streams {
			st.end(stateFailed, 0, lost)
		}
		// Close the transport off the caller's goroutine: a WebSocket close
		// handshake can take seconds, and shutdown is called from the reader.
		s.wg.Add(1)
		close(s.done)
		go func() {
			defer s.wg.Done()
			_ = s.t.Close(code, reason)
			s.ioCancel()
		}()
	})
}

func (s *Session) remove(st *Stream) {
	s.mu.Lock()
	if s.streams[st.id] == st {
		delete(s.streams, st.id)
		s.counts[st.kind]--
	}
	s.mu.Unlock()
}

// writeFrame writes one frame, waiting for its turn subject to ctx.
func (s *Session) writeFrame(ctx context.Context, f Frame) error {
	select {
	case s.writeSem <- struct{}{}:
	case <-s.done:
		return s.lostErr()
	case <-ctx.Done():
		return ctx.Err()
	}
	defer func() { <-s.writeSem }()
	return s.writeLocked(EncodeFrame(f))
}

// writeLocked writes msg; the caller holds writeSem.
func (s *Session) writeLocked(msg []byte) error {
	select {
	case <-s.done:
		return s.lostErr()
	default:
	}
	ctx, cancel := context.WithTimeout(s.ioCtx, s.cfg.WriteTimeout)
	defer cancel()
	if err := s.t.WriteMessage(ctx, msg); err != nil {
		s.shutdown(1011, "write failed", fmt.Errorf("mux: write: %w", err))
		return s.lostErr()
	}
	return nil
}

// sendCtrl queues a frame for the control writer. CLOSE frames wait for
// room (they must not be lost); PONGs are dropped when the queue is full.
func (s *Session) sendCtrl(f Frame, mustSend bool) {
	msg := EncodeFrame(f)
	if !mustSend {
		select {
		case s.ctrl <- msg:
		default:
		}
		return
	}
	select {
	case s.ctrl <- msg:
	case <-s.done:
	}
}

func (s *Session) ctrlLoop() {
	defer s.wg.Done()
	for {
		select {
		case msg := <-s.ctrl:
			select {
			case s.writeSem <- struct{}{}:
			case <-s.done:
				return
			}
			err := s.writeLocked(msg)
			<-s.writeSem
			if err != nil {
				return
			}
		case <-s.done:
			return
		}
	}
}

func (s *Session) keepalive() {
	defer s.wg.Done()
	ping := time.NewTicker(s.cfg.PingInterval)
	defer ping.Stop()
	// Check for silence several times per DeadTimeout so a dead peer is
	// noticed close to the deadline rather than up to a ping interval late.
	check := time.NewTicker(max(s.cfg.DeadTimeout/9, time.Millisecond))
	defer check.Stop()
	for {
		select {
		case <-ping.C:
			var p [PingLen]byte
			_, _ = rand.Read(p[:])
			s.sendCtrl(Frame{Type: FramePing, Payload: p[:]}, false)
		case now := <-check.C:
			if now.Sub(s.LastReceived()) >= s.cfg.DeadTimeout {
				s.shutdown(1011, "peer silent", ErrDead)
				return
			}
		case <-s.done:
			return
		}
	}
}

func (s *Session) readLoop() {
	defer s.wg.Done()
	for {
		msg, err := s.t.ReadMessage(s.ioCtx)
		if err != nil {
			s.shutdown(1011, "read failed", fmt.Errorf("mux: read: %w", err))
			return
		}
		s.lastRecv.Store(time.Now().UnixNano())
		f, err := ParseFrame(msg)
		if err == nil {
			err = s.handle(f)
		}
		if err != nil {
			s.shutdown(1002, "protocol error", err)
			return
		}
	}
}

func (s *Session) handle(f Frame) error {
	switch f.Type {
	case FramePing:
		s.sendCtrl(Frame{Type: FramePong, Payload: f.Payload}, false)
		return nil
	case FramePong:
		return nil
	case FrameOpen:
		return s.handleOpen(f)
	}

	s.mu.Lock()
	st := s.streams[f.Stream]
	known := s.knownLocked(f.Stream)
	if st != nil && f.Type == FrameClose {
		delete(s.streams, f.Stream)
		s.counts[st.kind]--
	}
	s.mu.Unlock()
	if st == nil {
		if !known {
			return fmt.Errorf("%w: %v for stream %d that was never opened", ErrProtocol, f.Type, f.Stream)
		}
		// A frame that crossed our own CLOSE: the stream is gone already.
		return nil
	}
	switch f.Type {
	case FrameData:
		if !st.deliver(f.Payload) {
			s.reset(st, CodeOverflow, ErrOverflow)
		}
	case FrameClose:
		code, _ := ParseClose(f.Payload)
		st.end(stateRemoteClosed, code, nil)
	}
	return nil
}

// knownLocked reports whether id was ever a stream on this connection.
func (s *Session) knownLocked(id uint32) bool {
	if s.role == RoleEdge {
		return id != 0 && id <= s.nextID
	}
	return id != 0 && id <= s.lastOpened
}

func (s *Session) handleOpen(f Frame) error {
	if s.role != RoleHome {
		return fmt.Errorf("%w: OPEN sent to the edge", ErrProtocol)
	}
	kind, ip, err := ParseOpen(f.Payload)
	if err != nil {
		return err
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	// Ids are allocated in increasing order, so a reused or stale id is a
	// broken peer.
	if f.Stream <= s.lastOpened {
		s.mu.Unlock()
		return fmt.Errorf("%w: OPEN reuses stream id %d", ErrProtocol, f.Stream)
	}
	s.lastOpened = f.Stream
	if s.counts[kind] >= s.cfg.maxStreams(kind) {
		// Refused before it exists: frames that follow for this id are
		// dropped as having crossed the CLOSE.
		s.mu.Unlock()
		s.sendCtrl(Frame{Type: FrameClose, Stream: f.Stream, Payload: EncodeClose(CodeOverflow)}, true)
		return nil
	}
	st := newStream(s, f.Stream, kind, ip)
	s.streams[st.id] = st
	s.counts[kind]++
	s.mu.Unlock()
	select {
	case s.accept <- st:
	default:
		s.reset(st, CodeOverflow, ErrStreamClosed)
	}
	return nil
}

// reserve takes n bytes of the session's queue budget; release gives them
// back.
func (s *Session) reserve(n int) bool {
	if s.queued.Add(int64(n)) > int64(s.cfg.SessionQueueBytes) {
		s.queued.Add(-int64(n))
		return false
	}
	return true
}

func (s *Session) release(n int) { s.queued.Add(-int64(n)) }

// reset fails a stream locally and tells the peer.
func (s *Session) reset(st *Stream, code uint16, cause error) {
	s.remove(st)
	if st.end(stateFailed, 0, cause) {
		st.discard()
		s.sendCtrl(Frame{Type: FrameClose, Stream: st.id, Payload: EncodeClose(code)}, true)
	}
}
