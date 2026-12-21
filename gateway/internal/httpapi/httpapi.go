// Package httpapi serves the app-facing /v1 API of docs/api.md (sections
// 2–4 and 3.8; there is no SIP) on top of package core, the plaintext call
// channel of docs/transport.md 6.6, and a separate admin API for the local
// machine.
//
// The same handler serves plaintext mode, where requests carry a bearer
// token, and sealed mode, where the transport has already authenticated
// the device's Noise static key and says so in the request context
// (core.WithSealedPeer).
package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"time"

	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/store"
)

// Options tune the handler. Zero values mean the default.
type Options struct {
	// Keepalive is the event stream comment interval; default 15 s.
	Keepalive time.Duration
	// MaxBody caps request bodies; default 1 MiB.
	MaxBody int64
	// ClientAddr names the client for rate limiting. The default is the
	// host part of RemoteAddr; behind a reverse proxy supply one that reads
	// the proxy's header.
	ClientAddr func(*http.Request) string
	// Logger for request logs; default the service's logger.
	Logger *slog.Logger
	// Calls serves the plaintext call channel, GET /v1/call
	// (docs/transport.md 6.6). Without it that endpoint answers 503.
	Calls callconn.Handler
}

type api struct {
	svc       *core.Service
	log       *slog.Logger
	keepalive time.Duration
	maxBody   int64
	addr      func(*http.Request) string
	calls     callconn.Handler
}

// New returns the handler for /v1/*.
func New(svc *core.Service, opts Options) http.Handler {
	a := &api{svc: svc, log: opts.Logger, keepalive: opts.Keepalive, maxBody: opts.MaxBody, addr: opts.ClientAddr, calls: opts.Calls}
	if a.log == nil {
		a.log = svc.Logger()
	}
	if a.keepalive <= 0 {
		a.keepalive = 15 * time.Second
	}
	if a.maxBody <= 0 {
		a.maxBody = 1 << 20
	}
	if a.addr == nil {
		a.addr = remoteHost
	}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /v1/pair", a.pair)
	mux.HandleFunc("PUT /v1/device", a.authed(a.putDevice))
	mux.HandleFunc("DELETE /v1/device", a.authed(a.deleteDevice))
	mux.HandleFunc("GET /v1/config", a.authed(a.config))
	mux.HandleFunc("GET /v1/status", a.authed(a.status))
	mux.HandleFunc("GET /v1/sync", a.authed(a.sync))
	mux.HandleFunc("POST /v1/messages", a.authed(a.postMessage))
	mux.HandleFunc("DELETE /v1/messages/{id}", a.authed(a.deleteMessage))
	mux.HandleFunc("POST /v1/threads/read", a.authed(a.readThread))
	mux.HandleFunc("DELETE /v1/threads", a.authed(a.deleteThread))
	mux.HandleFunc("POST /v1/calls/seen", a.authed(a.callsSeen))
	mux.HandleFunc("GET /v1/calls/{id}", a.authed(a.getCall))
	mux.HandleFunc("POST /v1/calls/{id}/ready", a.authed(a.callReady))
	mux.HandleFunc("POST /v1/calls/{id}/reject", a.authed(a.callReject))
	mux.HandleFunc("POST /v1/calls/{id}/hangup", a.authed(a.callHangup))
	mux.HandleFunc("GET /v1/stream", a.authed(a.stream))
	mux.HandleFunc("GET /v1/call", a.authed(a.callChannel))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		a.fail(w, r, core.NotFound("没有这个接口"))
	})
	return a.logged(mux)
}

func remoteHost(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// --- responses ---

func writeJSON(w http.ResponseWriter, status int, v any) {
	b, err := json.Marshal(v)
	if err != nil {
		status = http.StatusInternalServerError
		b = []byte(`{"error":{"code":"internal","message":"服务端内部错误"}}`)
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_, _ = w.Write(b)
}

// fail writes the error envelope of docs/api.md 1.4. Unexpected errors are
// logged and answered as 500 internal without detail.
func (a *api) fail(w http.ResponseWriter, r *http.Request, err error) {
	e, known := core.AsError(err)
	if !known {
		a.log.Error("request failed", "method", r.Method, "path", r.URL.Path, "err", err)
	}
	body := map[string]any{}
	for k, v := range e.Extra {
		body[k] = v
	}
	body["code"], body["message"] = e.Code, e.Message
	writeJSON(w, e.Status, map[string]any{"error": body})
}

// --- request bodies ---

// object is a decoded JSON request body. Unknown fields are ignored.
type object map[string]any

func (a *api) readObject(w http.ResponseWriter, r *http.Request) (object, error) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, a.maxBody))
	if err != nil {
		var tooBig *http.MaxBytesError
		if errors.As(err, &tooBig) {
			return nil, &core.Error{Status: http.StatusRequestEntityTooLarge, Code: "bad_request", Message: "请求体太大"}
		}
		return nil, core.BadRequest("读不到请求体")
	}
	if len(bytes.TrimSpace(body)) == 0 {
		return object{}, nil
	}
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		return nil, core.ErrBadJSON
	}
	if dec.More() {
		return nil, core.ErrBadJSON
	}
	obj, ok := v.(map[string]any)
	if !ok {
		return nil, &core.Error{Status: http.StatusBadRequest, Code: "bad_json", Message: "请求体应为 JSON 对象"}
	}
	return obj, nil
}

func missing(key string) error { return core.BadRequest("缺少字段或类型不对：" + key) }

// optString returns a string field; absent and null give ok=false. Any
// other type is an error.
func (o object) optString(key string) (string, bool, error) {
	v, present := o[key]
	if !present || v == nil {
		return "", false, nil
	}
	s, isStr := v.(string)
	if !isStr {
		return "", false, missing(key)
	}
	return s, true, nil
}

// needString0 requires a string field that may be empty (a peer).
func (o object) needString0(key string) (string, error) {
	s, ok, err := o.optString(key)
	if err != nil || !ok {
		return "", missing(key)
	}
	return s, nil
}

// needInt requires an integer field (JSON number without fraction).
func (o object) needInt(key string) (int64, error) {
	n, ok := o[key].(json.Number)
	if !ok {
		return 0, missing(key)
	}
	v, err := n.Int64()
	if err != nil {
		return 0, missing(key)
	}
	return v, nil
}

// --- authentication ---

type deviceHandler func(w http.ResponseWriter, r *http.Request, dev store.Device)

// authed resolves the calling device. A sealed request is the device
// registered with its static key, whatever its Authorization header says;
// an unknown static key gets 401 here (only POST /v1/pair accepts it).
// Plaintext requests need "Authorization: Bearer <token>".
func (a *api) authed(h deviceHandler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var dev store.Device
		var err error
		if key, sealed := core.SealedPeer(r.Context()); sealed {
			dev, err = a.svc.DeviceByStaticKey(r.Context(), key)
		} else {
			dev, err = a.svc.Authenticate(r.Context(), bearer(r))
		}
		if err != nil {
			a.fail(w, r, err)
			return
		}
		h(w, r, dev)
	}
}

func bearer(r *http.Request) string {
	h := r.Header.Get("Authorization")
	scheme, token, ok := strings.Cut(h, " ")
	if !ok || !strings.EqualFold(scheme, "Bearer") {
		return ""
	}
	return strings.TrimSpace(token)
}

// --- logging ---

type recorder struct {
	http.ResponseWriter
	status int
}

func (r *recorder) WriteHeader(code int) {
	if r.status == 0 {
		r.status = code
	}
	r.ResponseWriter.WriteHeader(code)
}

func (r *recorder) Write(b []byte) (int, error) {
	if r.status == 0 {
		r.status = http.StatusOK
	}
	return r.ResponseWriter.Write(b)
}

// Unwrap lets http.ResponseController reach Flush and deadlines.
func (r *recorder) Unwrap() http.ResponseWriter { return r.ResponseWriter }

// logged logs each request with its path (never the query string, which
// can hold a phone number), status and duration.
func (a *api) logged(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &recorder{ResponseWriter: w}
		next.ServeHTTP(rec, r)
		_, sealed := core.SealedPeer(r.Context())
		level := slog.LevelDebug
		if rec.status >= 400 {
			level = slog.LevelInfo
		}
		a.log.Log(r.Context(), level, "http", "method", r.Method, "path", r.URL.Path, "status", rec.status,
			"ms", time.Since(start).Milliseconds(), "sealed", sealed)
	})
}
