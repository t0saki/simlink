package edge

import (
	"context"
	"errors"
	"io"
	"net/http"
	"time"

	"github.com/coder/websocket"

	"simlink/gateway/internal/mux"
)

// CloseHomeOffline is the WebSocket close code on /c when home is not
// connected (docs/transport.md section 2).
const CloseHomeOffline = 4503

// readBody reads a request body up to the configured cap. tooLarge is set
// when the cap was exceeded (413).
func (s *Server) readBody(w http.ResponseWriter, r *http.Request) (body []byte, tooLarge bool, err error) {
	if r.ContentLength > s.cfg.MaxBody {
		return nil, true, nil
	}
	body, err = io.ReadAll(http.MaxBytesReader(w, r.Body, s.cfg.MaxBody))
	if err != nil {
		var mbe *http.MaxBytesError
		if errors.As(err, &mbe) {
			return nil, true, nil
		}
		return nil, false, err
	}
	return body, false, nil
}

// failStatus maps a failure to reach home or hear back from it onto the
// edge's own responses: 504 when home did not answer in time, otherwise
// 503, marked offline when no home connection is left.
func (s *Server) failStatus(err error) (status int, offline bool) {
	if errors.Is(err, context.DeadlineExceeded) {
		return http.StatusGatewayTimeout, false
	}
	return http.StatusServiceUnavailable, s.pool.len() == 0
}

// serveUnary relays POST {root}/x: one DATA each way.
func (s *Server) serveUnary(w http.ResponseWriter, r *http.Request, src string, rec *accessRecord) {
	if !s.limits.allow(src) {
		rec.status = http.StatusTooManyRequests
		plainStatus(w, rec.status, false)
		return
	}
	body, tooLarge, err := s.readBody(w, r)
	switch {
	case tooLarge:
		rec.status = http.StatusRequestEntityTooLarge
		plainStatus(w, rec.status, false)
		return
	case err != nil:
		rec.status = 499 // the phone went away mid-body; nothing to answer
		return
	}
	rec.in.Add(int64(len(body)))

	sess := s.pool.pickRequest()
	if sess == nil {
		rec.status = http.StatusServiceUnavailable
		plainStatus(w, rec.status, true)
		return
	}
	ctx, done := s.lifetime(r)
	defer done()
	ctx, cancel := context.WithTimeout(ctx, s.cfg.UnaryTimeout)
	defer cancel()

	resp, err := s.exchange(ctx, sess, mux.KindUnary, src, body)
	if err != nil {
		if r.Context().Err() != nil {
			rec.status = 499
			return
		}
		var offline bool
		rec.status, offline = s.failStatus(err)
		plainStatus(w, rec.status, offline)
		return
	}
	h := w.Header()
	h.Set("Content-Type", "application/octet-stream")
	h.Set("Cache-Control", "no-store")
	rec.status = http.StatusOK
	w.WriteHeader(http.StatusOK)
	n, _ := w.Write(resp)
	rec.out.Add(int64(n))
}

// errNoAnswer: home closed the stream without sending anything (it refused
// the request, e.g. a failed handshake). Reported as 503.
var errNoAnswer = errors.New("edge: home closed the stream without an answer")

// exchange opens a stream, sends body and returns the first DATA.
func (s *Server) exchange(ctx context.Context, sess *mux.Session, kind mux.Kind, src string, body []byte) ([]byte, error) {
	st, err := sess.Open(ctx, kind, src)
	if err != nil {
		return nil, err
	}
	defer st.Close(0)
	if err := st.Write(ctx, body); err != nil {
		return nil, err
	}
	resp, err := st.Read(ctx)
	if err == io.EOF {
		return nil, errNoAnswer
	}
	return resp, err
}

// serveEvents relays POST {root}/e: the body is the handshake, the
// response is home's chunks, each written and flushed as it arrives.
// Response headers go out only once home has answered.
func (s *Server) serveEvents(w http.ResponseWriter, r *http.Request, src string, rec *accessRecord) {
	if !s.limits.acquireStream(src) {
		rec.status = http.StatusTooManyRequests
		plainStatus(w, rec.status, false)
		return
	}
	defer s.limits.releaseStream(src)
	s.active.Add(1)
	defer s.active.Done()

	body, tooLarge, err := s.readBody(w, r)
	switch {
	case tooLarge:
		rec.status = http.StatusRequestEntityTooLarge
		plainStatus(w, rec.status, false)
		return
	case err != nil:
		rec.status = 499
		return
	}
	rec.in.Add(int64(len(body)))

	sess := s.pool.pickRequest()
	if sess == nil {
		rec.status = http.StatusServiceUnavailable
		plainStatus(w, rec.status, true)
		return
	}
	ctx, done := s.lifetime(r)
	defer done()

	st, err := sess.Open(ctx, mux.KindEvents, src)
	if err != nil {
		rec.status, _ = s.failStatus(err)
		plainStatus(w, rec.status, s.pool.len() == 0)
		return
	}
	defer st.Close(0)
	first, err := func() ([]byte, error) {
		hctx, cancel := context.WithTimeout(ctx, s.cfg.UnaryTimeout)
		defer cancel()
		if err := st.Write(hctx, body); err != nil {
			return nil, err
		}
		b, err := st.Read(hctx)
		if err == io.EOF {
			return nil, errNoAnswer
		}
		return b, err
	}()
	if err != nil {
		if r.Context().Err() != nil {
			rec.status = 499
			return
		}
		var offline bool
		rec.status, offline = s.failStatus(err)
		plainStatus(w, rec.status, offline)
		return
	}

	rc := http.NewResponseController(w)
	h := w.Header()
	h.Set("Content-Type", "application/octet-stream")
	h.Set("Cache-Control", "no-store")
	h.Set("X-Accel-Buffering", "no")
	rec.status = http.StatusOK
	w.WriteHeader(http.StatusOK)

	write := func(b []byte) bool {
		_ = rc.SetWriteDeadline(time.Now().Add(s.cfg.PhoneWriteTimeout))
		n, err := w.Write(b)
		rec.out.Add(int64(n))
		return err == nil && rc.Flush() == nil
	}
	if !write(first) {
		return
	}
	for {
		b, err := st.Read(ctx)
		switch {
		case err == nil:
			if !write(b) {
				return
			}
		case err == io.EOF:
			return // home ended the stream: end the response cleanly
		case ctx.Err() != nil:
			return // the phone left, or the edge is shutting down
		default:
			// Home's side broke (connection lost, stream reset): cut the
			// phone's connection at once instead of ending it cleanly, so
			// the app sees an error and reconnects.
			panic(http.ErrAbortHandler)
		}
	}
}

// serveCall relays the {root}/c WebSocket: each binary message becomes one
// DATA frame and back.
func (s *Server) serveCall(w http.ResponseWriter, r *http.Request, src string, rec *accessRecord) {
	if !s.limits.acquireStream(src) {
		rec.status = http.StatusTooManyRequests
		plainStatus(w, rec.status, false)
		return
	}
	defer s.limits.releaseStream(src)
	s.active.Add(1)
	defer s.active.Done()

	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		// The app is not a browser and nothing here relies on cookies, so
		// the Origin check would only get in the way.
		InsecureSkipVerify: true,
		CompressionMode:    websocket.CompressionDisabled,
	})
	if err != nil {
		rec.status = http.StatusBadRequest
		return
	}
	rec.status = http.StatusSwitchingProtocols
	ws.SetReadLimit(s.cfg.MaxCallMessage)

	ctx, done := s.lifetime(r)
	defer done()
	sess := s.pool.pickCall()
	if sess == nil {
		ws.Close(CloseHomeOffline, "")
		return
	}
	st, err := sess.Open(ctx, mux.KindCall, src)
	if err != nil {
		ws.Close(CloseHomeOffline, "")
		return
	}
	defer st.Close(0)

	// Phone -> home.
	upDone := make(chan struct{})
	go func() {
		defer close(upDone)
		for {
			typ, b, err := ws.Read(ctx)
			if err != nil {
				code := websocket.CloseStatus(err)
				if code > 0 && sendableCode(int(code)) {
					st.Close(uint16(code))
				} else {
					st.Close(0)
				}
				return
			}
			if typ != websocket.MessageBinary {
				st.Close(uint16(websocket.StatusUnsupportedData))
				ws.Close(websocket.StatusUnsupportedData, "")
				return
			}
			rec.in.Add(int64(len(b)))
			if err := st.Write(ctx, b); err != nil {
				return
			}
		}
	}()

	// Home -> phone.
	for {
		b, err := st.Read(ctx)
		if err != nil {
			s.closePhone(ws, st, err)
			break
		}
		wctx, cancel := context.WithTimeout(ctx, s.cfg.PhoneWriteTimeout)
		err = ws.Write(wctx, websocket.MessageBinary, b)
		cancel()
		if err != nil {
			st.Close(1011)
			ws.CloseNow()
			break
		}
		rec.out.Add(int64(len(b)))
	}
	<-upDone
}

// closePhone ends the phone's WebSocket after the home side of a call
// stream ended: with home's own code when it closed the stream, else 1011
// (connection lost) or 1013 (stream reset).
func (s *Server) closePhone(ws *websocket.Conn, st *mux.Stream, err error) {
	code := websocket.StatusInternalError
	switch {
	case err == io.EOF:
		code = websocket.StatusNormalClosure
		if c, ok := st.RemoteCloseCode(); ok && sendableCode(int(c)) {
			code = websocket.StatusCode(c)
		}
	case errors.Is(err, mux.ErrOverflow):
		code = websocket.StatusTryAgainLater
	case errors.Is(err, mux.ErrStreamClosed):
		// The phone side closed the stream (it left, or broke the rules):
		// whoever did that has dealt with the WebSocket already.
		return
	}
	// Close sends the close frame at once; it then waits a bounded time for
	// the phone's reply, which the reader goroutine consumes.
	ws.Close(code, "")
}

// sendableCode reports whether a WebSocket close code may appear in a
// close frame.
func sendableCode(c int) bool {
	return (c >= 1000 && c <= 1003) || (c >= 1007 && c <= 1014) || (c >= 3000 && c <= 4999)
}
