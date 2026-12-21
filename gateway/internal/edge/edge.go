// Package edge is the untrusted relay of docs/transport.md sections 2 and
// 3. Phones reach it at {root}/x, {root}/e and {root}/c with root =
// /a/<phone-secret>; home dials in at /a/<home-secret>/h and keeps a few
// WebSocket connections open, each carrying a mux.Session. The edge copies
// opaque bytes between the two sides: it never parses, changes or logs
// payloads, and the only responses it makes up itself are 404, 413, 429,
// 503 and 504 (never 401).
package edge

import (
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"simlink/gateway/internal/mux"
)

// SecretHash is the SHA-256 of a path secret. The edge stores only these,
// so its configuration does not hand out the secrets themselves.
type SecretHash [sha256.Size]byte

// HashSecret returns the SHA-256 of secret.
func HashSecret(secret string) SecretHash { return sha256.Sum256([]byte(secret)) }

// ParseSecretHash parses 64 hex characters.
func ParseSecretHash(s string) (SecretHash, error) {
	var h SecretHash
	b, err := hex.DecodeString(strings.TrimSpace(s))
	if err != nil || len(b) != len(h) {
		return h, errors.New("edge: secret hash must be 64 hex characters (SHA-256)")
	}
	copy(h[:], b)
	return h, nil
}

// String returns the hex form.
func (h SecretHash) String() string { return hex.EncodeToString(h[:]) }

// matches compares in constant time. Hashing first also makes the
// comparison independent of the candidate's length.
func (h SecretHash) matches(candidate string) bool {
	c := sha256.Sum256([]byte(candidate))
	return subtle.ConstantTimeCompare(c[:], h[:]) == 1
}

// Config configures a Server. Zero values mean the defaults.
type Config struct {
	// PhoneSecret and HomeSecret are the hashes of the two path secrets.
	PhoneSecret SecretHash
	HomeSecret  SecretHash

	// MaxBody caps /x and /e request bodies (default 1 MiB, 413 beyond).
	MaxBody int64
	// RatePerMinute is the per-source request budget across x, e and c
	// (default 600). Requests beyond it get 429.
	RatePerMinute int
	// MaxStreamsPerSource caps concurrent /e and /c streams per source
	// (default 8).
	MaxStreamsPerSource int
	// UnaryTimeout is how long /x waits for home's answer (default 15 s,
	// then 504). It also bounds the wait for the handshake answer on /e.
	UnaryTimeout time.Duration
	// MaxHomeConns caps simultaneous home connections (default 16).
	MaxHomeConns int
	// MaxCallMessage caps one phone WebSocket message on /c (default 1 MiB).
	MaxCallMessage int64
	// PhoneWriteTimeout bounds one write towards a phone on /e and /c
	// (default 10 s); a phone that cannot take data for that long is
	// dropped.
	PhoneWriteTimeout time.Duration
	// Mux tunes the home connections (pings, dead timer, buffers).
	Mux mux.Config
	// Logger receives the access log; default discards.
	Logger *slog.Logger
	// Now is the clock; nil means time.Now.
	Now func() time.Time
}

func (c Config) withDefaults() Config {
	if c.MaxBody <= 0 {
		c.MaxBody = 1 << 20
	}
	if c.RatePerMinute <= 0 {
		c.RatePerMinute = 600
	}
	if c.MaxStreamsPerSource <= 0 {
		c.MaxStreamsPerSource = 8
	}
	if c.UnaryTimeout <= 0 {
		c.UnaryTimeout = 15 * time.Second
	}
	if c.MaxHomeConns <= 0 {
		c.MaxHomeConns = 16
	}
	if c.MaxCallMessage <= 0 {
		c.MaxCallMessage = 1 << 20
	}
	if c.PhoneWriteTimeout <= 0 {
		c.PhoneWriteTimeout = 10 * time.Second
	}
	if c.Logger == nil {
		c.Logger = slog.New(slog.DiscardHandler)
	}
	if c.Now == nil {
		c.Now = time.Now
	}
	return c
}

// Server is the relay. It is an http.Handler; serve it with net/http over
// TLS (or plain HTTP behind another TLS terminator).
type Server struct {
	cfg    Config
	log    *slog.Logger
	ctx    context.Context
	cancel context.CancelFunc
	pool   *pool
	limits *limiter
	active sync.WaitGroup
}

// New returns a Server.
func New(cfg Config) (*Server, error) {
	cfg = cfg.withDefaults()
	if cfg.PhoneSecret == (SecretHash{}) || cfg.HomeSecret == (SecretHash{}) {
		return nil, errors.New("edge: both secret hashes are required")
	}
	if cfg.PhoneSecret == cfg.HomeSecret {
		return nil, errors.New("edge: phone and home secrets must differ")
	}
	ctx, cancel := context.WithCancel(context.Background())
	mcfg := cfg.Mux
	fresh := mcfg.PingInterval
	if fresh <= 0 {
		fresh = mux.DefaultPingInterval
	}
	return &Server{
		cfg:    cfg,
		log:    cfg.Logger,
		ctx:    ctx,
		cancel: cancel,
		pool:   newPool(cfg.Now, fresh+10*time.Second),
		limits: newLimiter(cfg.RatePerMinute, cfg.MaxStreamsPerSource, cfg.Now),
	}, nil
}

// HomeConnections returns the number of live home connections.
func (s *Server) HomeConnections() int { return s.pool.len() }

// Shutdown ends every home connection and phone stream, then waits for
// their handlers to return or ctx to end. Pair it with http.Server's
// Shutdown, which does not track hijacked WebSocket connections.
func (s *Server) Shutdown(ctx context.Context) error {
	s.cancel()
	done := make(chan struct{})
	go func() {
		s.active.Wait()
		close(done)
	}()
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// notFoundPage is the one 404 body for everything the edge does not serve,
// so a wrong secret, a wrong method and a path that never existed look
// exactly alike.
const notFoundPage = "<html>\r\n<head><title>404 Not Found</title></head>\r\n<body>\r\n<center><h1>404 Not Found</h1></center>\r\n</body>\r\n</html>\r\n"

func notFound(w http.ResponseWriter) {
	h := w.Header()
	h.Set("Content-Type", "text/html")
	h.Set("Content-Length", strconv.Itoa(len(notFoundPage)))
	w.WriteHeader(http.StatusNotFound)
	_, _ = w.Write([]byte(notFoundPage))
}

// plainStatus writes one of the edge's own error responses: an empty body,
// and X-Relay: offline when home is not connected.
func plainStatus(w http.ResponseWriter, status int, offline bool) {
	h := w.Header()
	if offline {
		h.Set("X-Relay", "offline")
	}
	h.Set("Content-Length", "0")
	h.Set("Cache-Control", "no-store")
	w.WriteHeader(status)
}

// ServeHTTP routes /a/<secret>/<entry>; anything else is the 404 page.
func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	start := s.cfg.Now()
	src := clientIP(r)
	rec := &accessRecord{entry: "-", status: 0}
	defer func() {
		level := slog.LevelInfo
		if rec.entry == "-" {
			level = slog.LevelDebug // scanners: keep them out of the normal log
		}
		s.log.Log(context.Background(), level, "relay",
			"src", src, "entry", rec.entry, "status", rec.status,
			"in", rec.in.Load(), "out", rec.out.Load(), "ms", s.cfg.Now().Sub(start).Milliseconds())
	}()

	entry, secret, ok := splitPath(r.URL.Path)
	if !ok {
		rec.status = http.StatusNotFound
		notFound(w)
		return
	}
	switch entry {
	case "h":
		if !s.cfg.HomeSecret.matches(secret) || !isWebSocketUpgrade(r) {
			break
		}
		rec.entry = "h"
		s.serveHome(w, r, src, rec)
		return
	case "x", "e", "c":
		if !s.cfg.PhoneSecret.matches(secret) {
			break
		}
		switch {
		case entry == "x" && r.Method == http.MethodPost:
			rec.entry = "x"
			s.serveUnary(w, r, src, rec)
			return
		case entry == "e" && r.Method == http.MethodPost:
			rec.entry = "e"
			s.serveEvents(w, r, src, rec)
			return
		case entry == "c" && isWebSocketUpgrade(r):
			rec.entry = "c"
			s.serveCall(w, r, src, rec)
			return
		}
	}
	rec.status = http.StatusNotFound
	notFound(w)
}

// splitPath parses /a/<secret>/<entry> with nothing after the entry.
func splitPath(p string) (entry, secret string, ok bool) {
	rest, ok := strings.CutPrefix(p, "/a/")
	if !ok {
		return "", "", false
	}
	secret, entry, ok = strings.Cut(rest, "/")
	if !ok || secret == "" || len(secret) > 512 || strings.Contains(entry, "/") {
		return "", "", false
	}
	return entry, secret, true
}

// isWebSocketUpgrade mirrors the checks websocket.Accept makes, so that a
// request it would reject with its own error page gets the bland 404.
func isWebSocketUpgrade(r *http.Request) bool {
	return r.Method == http.MethodGet && r.ProtoAtLeast(1, 1) &&
		headerHasToken(r.Header, "Connection", "upgrade") &&
		headerHasToken(r.Header, "Upgrade", "websocket") &&
		r.Header.Get("Sec-WebSocket-Version") == "13" &&
		len(r.Header.Values("Sec-WebSocket-Key")) == 1
}

func headerHasToken(h http.Header, key, token string) bool {
	for _, v := range h.Values(key) {
		for t := range strings.SplitSeq(v, ",") {
			if strings.EqualFold(strings.TrimSpace(t), token) {
				return true
			}
		}
	}
	return false
}

// clientIP is the phone's address: the PROXY protocol source if the
// listener speaks it, else the socket peer. Empty for a unix socket peer.
func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	if host == "@" || strings.HasPrefix(host, "/") {
		return ""
	}
	return host
}

// lifetime returns a context that ends with the request or the server.
func (s *Server) lifetime(r *http.Request) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithCancel(r.Context())
	stop := context.AfterFunc(s.ctx, cancel)
	return ctx, func() {
		stop()
		cancel()
	}
}

func (s *Server) String() string {
	return fmt.Sprintf("edge(%d home connections)", s.pool.len())
}
