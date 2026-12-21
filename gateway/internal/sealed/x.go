package sealed

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// ServeUnary handles one "x" request body (link.UnaryHandler). ok=false
// means "close the stream without an answer": the body was not even a
// well-formed handshake or request, or the handshake failed. Unknown,
// expired and replayed sessions get the one-byte 0x00 answer instead.
func (s *Server) ServeUnary(ctx context.Context, remoteIP string, req []byte) ([]byte, bool) {
	x, err := seal.ParseXRequest(req)
	if err != nil {
		return nil, false
	}
	if x.Kind == seal.XHandshake {
		return s.handshakeX(ctx, remoteIP, x.Handshake)
	}
	return s.requestX(ctx, remoteIP, x)
}

func (s *Server) handshakeX(ctx context.Context, remoteIP string, msg1 []byte) ([]byte, bool) {
	hs, key, err := s.respond("x", msg1)
	if err != nil {
		s.log.Debug("sealed: x handshake rejected", "err", err)
		return nil, false
	}
	_, paired, err := s.cfg.Devices.DeviceIDByStaticKey(ctx, key[:])
	if err != nil {
		s.log.Error("sealed: device lookup failed", "err", err)
		return nil, false
	}
	// Keys of no paired device are let in on "x" only, to pair
	// (docs/transport.md 4.2); httpapi refuses them everything else.
	ttl := s.cfg.SessionTTL
	if !paired {
		ttl = s.cfg.PairingTTL
	}
	sid, err := s.newSID()
	if err != nil {
		s.log.Error("sealed: session id", "err", err)
		return nil, false
	}
	info, err := seal.EncodeSessionInfo(seal.SessionInfo{SID: sid, TTL: int(ttl.Seconds())})
	if err != nil {
		s.log.Error("sealed: session info", "err", err)
		return nil, false
	}
	msg2, err := hs.WriteMessage(info)
	if err != nil {
		s.log.Error("sealed: x handshake reply", "err", err)
		return nil, false
	}
	c2h, h2c, err := hs.Split()
	if err != nil {
		s.log.Error("sealed: x handshake split", "err", err)
		return nil, false
	}
	sess := &xSession{sid: sid, key: key, src: sourceOf(remoteIP), paired: paired, c2h: c2h, h2c: h2c, expires: s.cfg.Now().Add(ttl)}
	if err := s.sessions.add(sess); err != nil {
		s.log.Warn("sealed: x session not stored", "err", err)
		return nil, false
	}
	return msg2, true
}

func (s *Server) requestX(ctx context.Context, remoteIP string, x seal.XBody) ([]byte, bool) {
	sess := s.sessions.get(x.SID)
	if sess == nil {
		return seal.SessionUnknownBody(), true
	}
	// Check before decrypting, record only after authentication: a forged
	// large n must not move the window (docs/transport.md 4.4).
	if !sess.window.Check(x.N) {
		return seal.SessionUnknownBody(), true
	}
	envelope, err := seal.OpenRequest(sess.c2h, x)
	if err != nil {
		// Not from the session's owner (tampered or garbage): no answer.
		s.log.Debug("sealed: x request failed to authenticate")
		return nil, false
	}
	if !sess.window.Accept(x.N) {
		return seal.SessionUnknownBody(), true // a concurrent duplicate won
	}
	resp, status := s.dispatch(ctx, sess.key, remoteIP, envelope)
	if status/100 == 2 && !s.sessions.isPaired(sess) {
		// A pairing session can only succeed at POST /v1/pair: once its key
		// belongs to a device, it stops counting as a pairing session.
		if _, paired, err := s.cfg.Devices.DeviceIDByStaticKey(ctx, sess.key[:]); err == nil && paired {
			s.sessions.markPaired(sess)
		}
	}
	out, err := seal.SealResponse(sess.h2c, x.SID, x.N, resp)
	if err != nil {
		s.log.Error("sealed: sealing response", "err", err)
		return nil, false
	}
	return out, true
}

// hopHeaders are never copied between the envelope and the handler.
var hopHeaders = map[string]bool{
	"connection": true, "content-length": true, "host": true, "keep-alive": true,
	"proxy-connection": true, "te": true, "trailer": true, "transfer-encoding": true, "upgrade": true,
}

// dispatch runs one decrypted request envelope through the handler and
// returns the response envelope and its status. It always produces an
// envelope: problems with an authenticated request are answered inside it.
func (s *Server) dispatch(ctx context.Context, key noise.PublicKey, remoteIP string, envelope []byte) ([]byte, int) {
	hdr, body, err := seal.DecodeRequestEnvelope(envelope)
	if err != nil {
		return errorEnvelope(http.StatusBadRequest, "bad_request", "请求信封无效"), http.StatusBadRequest
	}
	r, err := newInnerRequest(core.WithSealedPeer(ctx, key[:]), hdr.Method, hdr.Path, body, remoteIP)
	if err != nil {
		return errorEnvelope(http.StatusBadRequest, "bad_request", "请求无效"), http.StatusBadRequest
	}
	for k, v := range hdr.Header {
		if !hopHeaders[k] {
			r.Header.Set(k, v)
		}
	}
	w := &bufferedResponse{header: http.Header{}, limit: s.cfg.MaxResponse}
	if !s.serveInner(w, r) {
		return errorEnvelope(http.StatusInternalServerError, "internal", "服务端内部错误"), http.StatusInternalServerError
	}
	if w.overflow {
		s.log.Error("sealed: response too large", "path", r.URL.Path, "limit", s.cfg.MaxResponse)
		return errorEnvelope(http.StatusInternalServerError, "internal", "服务端内部错误"), http.StatusInternalServerError
	}
	status := w.status
	if status == 0 {
		status = http.StatusOK
	}
	h := map[string]string{}
	for k, vs := range w.header {
		lk := strings.ToLower(k)
		if hopHeaders[lk] || len(vs) == 0 {
			continue
		}
		h[lk] = strings.Join(vs, ", ")
	}
	out, err := seal.EncodeResponseEnvelope(seal.ResponseHeader{Status: status, Header: h}, w.body.Bytes())
	if err != nil {
		s.log.Error("sealed: encoding response envelope", "err", err)
		return errorEnvelope(http.StatusInternalServerError, "internal", "服务端内部错误"), http.StatusInternalServerError
	}
	return out, status
}

// serveInner calls the handler, turning a panic into false (net/http
// would have recovered it for a plaintext request).
func (s *Server) serveInner(w http.ResponseWriter, r *http.Request) (ok bool) {
	defer func() {
		if v := recover(); v != nil {
			if v == http.ErrAbortHandler {
				return
			}
			s.log.Error("sealed: handler panic", "path", r.URL.Path, "panic", fmt.Sprint(v))
			ok = false
		}
	}()
	s.cfg.Handler.ServeHTTP(w, r)
	return true
}

// newInnerRequest builds the request the handler sees: target is the path
// and query relative to the root (docs/transport.md 4.4), RemoteAddr the
// phone's address as the edge reported it (rate limits key on it).
func newInnerRequest(ctx context.Context, method, target string, body []byte, remoteIP string) (*http.Request, error) {
	if !strings.HasPrefix(target, "/") || strings.HasPrefix(target, "//") {
		return nil, fmt.Errorf("sealed: bad target")
	}
	var rd io.Reader = http.NoBody
	if len(body) > 0 {
		rd = bytes.NewReader(body)
	}
	r, err := http.NewRequestWithContext(ctx, method, "http://sealed"+target, rd)
	if err != nil {
		return nil, err
	}
	r.RequestURI = target
	r.ContentLength = int64(len(body))
	r.RemoteAddr = net.JoinHostPort(remoteIP, "0")
	return r, nil
}

// errorEnvelope is a response envelope with the error body of api.md 1.4.
func errorEnvelope(status int, code, message string) []byte {
	body, _ := json.Marshal(map[string]any{"error": map[string]string{"code": code, "message": message}})
	out, err := seal.EncodeResponseEnvelope(seal.ResponseHeader{
		Status: status,
		Header: map[string]string{"content-type": "application/json; charset=utf-8"},
	}, body)
	if err != nil {
		// Cannot happen for these fixed inputs; keep the type honest.
		return []byte{0, 2, '{', '}'}
	}
	return out
}

// bufferedResponse collects a handler's response in memory.
type bufferedResponse struct {
	header   http.Header
	status   int
	body     bytes.Buffer
	limit    int
	overflow bool
}

func (w *bufferedResponse) Header() http.Header { return w.header }

func (w *bufferedResponse) WriteHeader(code int) {
	if w.status == 0 {
		w.status = code
	}
}

func (w *bufferedResponse) Write(p []byte) (int, error) {
	if w.status == 0 {
		w.status = http.StatusOK
	}
	if w.body.Len()+len(p) > w.limit {
		w.overflow = true
		return 0, fmt.Errorf("sealed: response exceeds %s bytes", strconv.Itoa(w.limit))
	}
	return w.body.Write(p)
}

// Flush is a no-op: the response is sent whole.
func (w *bufferedResponse) Flush() {}
