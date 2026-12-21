package sealed

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"sync"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/mux"
	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// ServeEvents serves one "e" stream (link.EventsHandler, docs/transport.md
// 5.2): the first DATA is Noise message 1 (raw, no prefix); the answer is
// chunk(message 2); then GET /v1/stream runs against the handler and every
// SSE event it writes, comments such as ": connected" and ": keepalive"
// included, becomes one chunk = length(4) ‖ AEAD(h2c, implicit counter,
// AD empty, Pad(event text without the blank line that ends it)).
//
// A key that belongs to no paired device gets the stream closed without
// an answer.
func (s *Server) ServeEvents(ctx context.Context, st mux.StreamConn) {
	defer st.Close(0)
	hctx, cancel := context.WithTimeout(ctx, s.cfg.HandshakeTimeout)
	msg1, err := st.Read(hctx)
	cancel()
	if err != nil {
		return
	}
	hs, key, err := s.respond("e", msg1)
	if err != nil {
		s.log.Debug("sealed: e handshake rejected", "err", err)
		return
	}
	_, paired, err := s.cfg.Devices.DeviceIDByStaticKey(ctx, key[:])
	if err != nil || !paired {
		if err != nil {
			s.log.Error("sealed: device lookup failed", "err", err)
		}
		return
	}
	msg2, err := hs.WriteMessage(nil)
	if err != nil {
		return
	}
	_, h2c, err := hs.Split()
	if err != nil {
		return
	}
	chunk, _ := seal.AppendChunk(nil, msg2)
	if err := st.Write(ctx, chunk); err != nil {
		return
	}

	ctx, stop := context.WithCancel(ctx)
	defer stop()
	untrack := s.track(key, stop)
	defer untrack()
	// The phone sends nothing after message 1 (it is the whole POST body),
	// so further DATA can only come from a broken or hostile relay: end the
	// stream rather than let it pile up unread.
	go func() {
		if _, err := st.Read(ctx); err == nil {
			s.log.Warn("sealed: data after the handshake on an event stream; closing it")
		}
		stop()
	}()

	r, err := newInnerRequest(core.WithSealedPeer(ctx, key[:]), http.MethodGet, "/v1/stream", nil, st.RemoteIP())
	if err != nil {
		return
	}
	r.Header.Set("Accept", "text/event-stream")
	w := &eventWriter{ctx: ctx, st: st, h2c: h2c, header: http.Header{}}
	s.serveInner(w, r)
}

// eventWriter is the http.ResponseWriter the event stream handler writes
// to. It cuts the SSE text at the blank lines that end events and sends
// each event as one sealed chunk, as soon as it is complete.
type eventWriter struct {
	ctx    context.Context
	st     mux.StreamConn
	h2c    *noise.CipherState
	header http.Header

	mu     sync.Mutex
	status int
	buf    []byte
	err    error
}

var errNotStreaming = errors.New("sealed: event stream handler did not answer 200")

func (w *eventWriter) Header() http.Header { return w.header }

func (w *eventWriter) WriteHeader(code int) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.status != 0 {
		return
	}
	w.status = code
	if code != http.StatusOK && w.err == nil {
		// The handler refused (e.g. 401 after an unpair race): nothing of
		// that response is meaningful to the app, so the stream just ends.
		w.err = errNotStreaming
	}
}

func (w *eventWriter) Write(p []byte) (int, error) {
	w.WriteHeader(http.StatusOK)
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.err != nil {
		return 0, w.err
	}
	w.buf = append(w.buf, p...)
	for {
		i := bytes.Index(w.buf, []byte("\n\n"))
		if i < 0 {
			break
		}
		event := w.buf[:i]
		if len(event) > 0 {
			if err := w.sendLocked(event); err != nil {
				w.err = err
				return 0, err
			}
		}
		w.buf = w.buf[i+2:]
	}
	if len(w.buf) == 0 {
		w.buf = nil
	}
	return len(p), nil
}

func (w *eventWriter) sendLocked(event []byte) error {
	ct, err := seal.SealEvent(w.h2c, event)
	if err != nil {
		return err
	}
	chunk, err := seal.AppendChunk(make([]byte, 0, seal.ChunkHeaderLen+len(ct)), ct)
	if err != nil {
		return err
	}
	return w.st.Write(w.ctx, chunk)
}

// FlushError is what http.ResponseController.Flush calls: events are
// already on their way, so it only reports whether the stream still works.
func (w *eventWriter) FlushError() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.err
}

// Flush implements http.Flusher.
func (w *eventWriter) Flush() {}
