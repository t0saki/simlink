// Package link is home's side of the home <-> edge connection
// (docs/transport.md section 3). Home has no inbound port: it dials out to
// wss://<host>/a/<home-secret>/h and keeps N WebSocket connections open
// (default 2), each running a mux.Session. Streams the edge opens are
// handed to three handlers by kind: unary requests ("x"), event streams
// ("e") and call channels ("c").
//
// When a call occupies a connection, another one is dialled so that N
// connections stay free for requests and the next call. Lost connections
// are redialled with jittered exponential backoff. If direct connections
// keep failing, an optional HTTP CONNECT or SOCKS5 proxy is used instead,
// with a direct attempt every 10 minutes.
package link

import (
	"context"
	"crypto/x509"
	"errors"
	"fmt"
	"log/slog"
	"math/rand/v2"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"

	"simlink/gateway/internal/mux"
)

// UnaryHandler answers one "x" request. ok=false closes the stream without
// an answer (the edge then answers 503).
type UnaryHandler interface {
	ServeUnary(ctx context.Context, remoteIP string, req []byte) (resp []byte, ok bool)
}

// EventsHandler serves one "e" stream: the first DATA is the phone's
// handshake, then the handler writes chunks until it is done or the stream
// ends. The link closes the stream when the handler returns.
type EventsHandler interface {
	ServeEvents(ctx context.Context, s mux.StreamConn)
}

// CallHandler serves one "c" stream: one DATA per phone WebSocket message
// each way. The link closes the stream when the handler returns. The
// stream counts as a call (and makes the link dial a spare connection)
// from the handler's first Write on it: a handler answers only a stream it
// has authenticated, so a phone that never gets past the handshake does not
// occupy a connection.
type CallHandler interface {
	ServeCallStream(ctx context.Context, s mux.StreamConn)
}

// TLSMode chooses the TLS client for wss:// URLs.
type TLSMode int

const (
	// TLSChrome uses uTLS with a Chrome ClientHello (see chromeHello).
	TLSChrome TLSMode = iota
	// TLSStandard uses crypto/tls. For tests and odd environments.
	TLSStandard
)

// Config configures a Link. Zero values mean the defaults.
type Config struct {
	// URL is wss://<host>/a/<home-secret>/h. ws:// (no TLS) is accepted for
	// tests and for an edge reached over a trusted local network.
	URL string
	// Conns is how many connections to keep free of calls (default 2).
	Conns int
	// MaxConns caps the connections live or being dialled (default 8, at
	// least Conns). Past it, further calls share connections.
	MaxConns int
	// TLS selects the TLS client (default TLSChrome).
	TLS TLSMode
	// ExtraCA is PEM certificates trusted in addition to the system roots,
	// and InsecureSkipVerify turns certificate checks off. Both exist for
	// tests only, are off by default, and are logged loudly when used.
	ExtraCA            []byte
	InsecureSkipVerify bool
	// Proxy is the fallback egress: http://host:port (CONNECT) or
	// socks5://host:port, optionally with user:password@.
	Proxy string
	// FallbackAfter consecutive direct failures switch to the proxy
	// (default 3); DirectRetry is how often a direct connection is tried
	// again while on the proxy (default 10 minutes).
	FallbackAfter int
	DirectRetry   time.Duration
	// MinBackoff and MaxBackoff bound the redial delay (default 1 s, 30 s),
	// which doubles per failure with ±20 % jitter.
	MinBackoff, MaxBackoff time.Duration
	// DialTimeout bounds one connection attempt (default 20 s).
	DialTimeout time.Duration
	// DialContext opens TCP connections (to the edge, or to the proxy).
	// Nil uses a net.Dialer.
	DialContext func(ctx context.Context, network, addr string) (net.Conn, error)

	// The stream handlers. A nil handler refuses its kind of stream.
	Unary  UnaryHandler
	Events EventsHandler
	Call   CallHandler
	// RequestTimeout bounds waiting for an "x" request body and writing its
	// answer (default 15 s, the edge's own limit).
	RequestTimeout time.Duration

	// Mux tunes the sessions.
	Mux mux.Config
	// Logger; default discards.
	Logger *slog.Logger
}

func (c Config) withDefaults() Config {
	if c.Conns <= 0 {
		c.Conns = 2
	}
	if c.MaxConns <= 0 {
		c.MaxConns = 8
	}
	if c.MaxConns < c.Conns {
		c.MaxConns = c.Conns
	}
	if c.FallbackAfter <= 0 {
		c.FallbackAfter = 3
	}
	if c.DirectRetry <= 0 {
		c.DirectRetry = 10 * time.Minute
	}
	if c.MinBackoff <= 0 {
		c.MinBackoff = time.Second
	}
	if c.MaxBackoff <= 0 {
		c.MaxBackoff = 30 * time.Second
	}
	if c.MaxBackoff < c.MinBackoff {
		c.MaxBackoff = c.MinBackoff
	}
	if c.DialTimeout <= 0 {
		c.DialTimeout = 20 * time.Second
	}
	if c.RequestTimeout <= 0 {
		c.RequestTimeout = 15 * time.Second
	}
	if c.Logger == nil {
		c.Logger = slog.New(slog.DiscardHandler)
	}
	return c
}

type route int

const (
	routeDirect route = iota
	routeProxy
)

func (r route) String() string {
	if r == routeProxy {
		return "proxy"
	}
	return "direct"
}

// conn is one live connection.
type conn struct {
	sess     *mux.Session
	route    route
	calls    int
	retiring bool
}

// Link maintains the connections. Create it with New and call Run.
type Link struct {
	cfg    Config
	log    *slog.Logger
	url    *url.URL
	secret string         // the path secret, scrubbed from every error and log
	roots  *x509.CertPool // nil: the system roots
	proxy  *url.URL
	dial   dialFunc

	mu         sync.Mutex
	conns      map[*conn]struct{}
	dialing    int
	failures   int // consecutive direct failures
	viaProxy   bool
	lastDirect time.Time // last direct attempt while on the proxy
	probing    bool
	// redialAt delays the next attempt after a connection was lost, and
	// redialBackoff grows while connections keep dying young, so an edge
	// that accepts and then drops connections is not hammered.
	redialAt      time.Time
	redialBackoff time.Duration
	changed       chan struct{} // closed and replaced on every change
	kick          chan struct{}
}

// Stats is a snapshot of the link's state.
type Stats struct {
	Connected int  // live connections
	Calls     int  // call streams open
	Dialing   int  // connection attempts in progress
	ViaProxy  bool // new connections use the fallback proxy
}

// New validates cfg and returns a Link.
func New(cfg Config) (*Link, error) {
	cfg = cfg.withDefaults()
	u, err := url.Parse(cfg.URL)
	if err != nil {
		return nil, errors.New("link: invalid edge URL")
	}
	switch u.Scheme {
	case "wss", "ws":
	default:
		return nil, fmt.Errorf("link: edge URL scheme %q (want wss or ws)", u.Scheme)
	}
	if u.Host == "" {
		return nil, errors.New("link: edge URL has no host")
	}
	parts := strings.Split(strings.Trim(u.Path, "/"), "/")
	if len(parts) != 3 || parts[0] != "a" || parts[1] == "" || parts[2] != "h" {
		return nil, errors.New("link: edge URL path must be /a/<home-secret>/h")
	}
	l := &Link{
		cfg:     cfg,
		log:     cfg.Logger,
		url:     u,
		secret:  parts[1],
		conns:   map[*conn]struct{}{},
		changed: make(chan struct{}),
		kick:    make(chan struct{}, 1),
	}
	if cfg.Proxy != "" {
		if l.proxy, err = parseProxy(cfg.Proxy); err != nil {
			return nil, err
		}
	}
	if len(cfg.ExtraCA) > 0 {
		if l.roots, err = x509.SystemCertPool(); err != nil {
			l.roots = x509.NewCertPool()
		}
		if !l.roots.AppendCertsFromPEM(cfg.ExtraCA) {
			return nil, errors.New("link: ExtraCA holds no PEM certificate")
		}
	}
	l.dial = cfg.DialContext
	if l.dial == nil {
		d := &net.Dialer{KeepAlive: 30 * time.Second}
		l.dial = d.DialContext
	}
	return l, nil
}

// Run keeps the connections up until ctx ends, then closes them and waits
// for every handler to return.
func (l *Link) Run(ctx context.Context) error {
	if l.url.Scheme == "ws" {
		l.log.Warn("edge connection without TLS (ws://): only for tests or a trusted local network")
	}
	if l.cfg.InsecureSkipVerify {
		l.log.Error("TLS CERTIFICATE VERIFICATION IS OFF for the edge connection: tests only, never in production")
	} else if l.roots != nil {
		l.log.Warn("edge certificates from an extra CA are trusted: tests only")
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var wg sync.WaitGroup
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for {
		l.reconcile(ctx, &wg)
		select {
		case <-ctx.Done():
			l.mu.Lock()
			for c := range l.conns {
				c.sess.Close()
			}
			l.mu.Unlock()
			wg.Wait()
			return nil
		case <-l.kick:
		case <-tick.C:
		}
	}
}

// Stats returns a snapshot.
func (l *Link) Stats() Stats {
	l.mu.Lock()
	defer l.mu.Unlock()
	st := Stats{Connected: len(l.conns), Dialing: l.dialing, ViaProxy: l.viaProxy}
	for c := range l.conns {
		st.Calls += c.calls
	}
	return st
}

// WaitConnected blocks until at least n connections are live.
func (l *Link) WaitConnected(ctx context.Context, n int) error {
	for {
		l.mu.Lock()
		ok := len(l.conns) >= n
		ch := l.changed
		l.mu.Unlock()
		if ok {
			return nil
		}
		select {
		case <-ch:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

// changedLocked wakes WaitConnected and the supervisor.
func (l *Link) changedLocked() {
	close(l.changed)
	l.changed = make(chan struct{})
	select {
	case l.kick <- struct{}{}:
	default:
	}
}

// reconcile starts dialers until Conns connections without a call exist
// or are being dialled (never more than MaxConns in all), probes the direct route while on the proxy, and
// retires proxied connections once direct works again and no call is
// open.
func (l *Link) reconcile(ctx context.Context, wg *sync.WaitGroup) {
	if ctx.Err() != nil {
		return
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	free, calls := l.dialing, 0
	for c := range l.conns {
		if c.calls == 0 {
			free++
		}
		calls += c.calls
	}
	for total := len(l.conns) + l.dialing; free < l.cfg.Conns && total < l.cfg.MaxConns; free, total = free+1, total+1 {
		l.dialing++
		wg.Add(1)
		go func() {
			defer wg.Done()
			l.dialLoop(ctx, wg)
		}()
	}
	if l.viaProxy && !l.probing && time.Since(l.lastDirect) >= l.cfg.DirectRetry {
		l.probing = true
		l.lastDirect = time.Now()
		wg.Add(1)
		go func() {
			defer wg.Done()
			l.probeDirect(ctx, wg)
		}()
	}
	if !l.viaProxy && calls == 0 {
		for c := range l.conns {
			if c.route == routeProxy && !c.retiring {
				c.retiring = true
				l.log.Info("direct route works again; retiring a proxied connection")
				c.sess.Close()
			}
		}
	}
}

// currentRoute is the route new connections take.
func (l *Link) currentRoute() route {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.viaProxy {
		return routeProxy
	}
	return routeDirect
}

// dialLoop connects once, retrying with backoff, then serves the
// connection until it dies.
func (l *Link) dialLoop(ctx context.Context, wg *sync.WaitGroup) {
	l.mu.Lock()
	first := time.Until(l.redialAt)
	l.mu.Unlock()
	if first > 0 && !sleep(ctx, first) {
		l.mu.Lock()
		l.dialing--
		l.mu.Unlock()
		return
	}
	backoff := l.cfg.MinBackoff
	for {
		r := l.currentRoute()
		sess, err := l.connect(ctx, r)
		if err == nil {
			c := l.register(sess, r)
			l.serve(ctx, c, wg)
			return
		}
		if ctx.Err() != nil {
			l.mu.Lock()
			l.dialing--
			l.mu.Unlock()
			return
		}
		l.noteFailure(r, err)
		wait := jitter(backoff)
		backoff = min(backoff*2, l.cfg.MaxBackoff)
		if !sleep(ctx, wait) {
			l.mu.Lock()
			l.dialing--
			l.mu.Unlock()
			return
		}
	}
}

// sleep waits d or until ctx ends; it reports whether d elapsed.
func sleep(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return true
	case <-ctx.Done():
		return false
	}
}

// stableAfter: a connection that lived this long resets the redial backoff.
const stableAfter = 30 * time.Second

// jitter spreads d by ±20 %.
func jitter(d time.Duration) time.Duration {
	return time.Duration(float64(d) * (0.8 + 0.4*rand.Float64()))
}

func (l *Link) noteFailure(r route, err error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	// A full edge answered over this route, so the route works.
	if r == routeDirect && !errors.Is(err, errEdgeFull) {
		l.failures++
		if l.proxy != nil && !l.viaProxy && l.failures >= l.cfg.FallbackAfter {
			l.viaProxy = true
			l.lastDirect = time.Now()
			l.log.Warn("direct connections keep failing; switching to the fallback proxy",
				"failures", l.failures, "proxy", l.proxy.Host)
		}
	}
	l.log.Warn("edge connection failed", "route", r.String(), "host", l.url.Host, "err", err)
}

func (l *Link) register(sess *mux.Session, r route) *conn {
	c := &conn{sess: sess, route: r}
	l.mu.Lock()
	defer l.mu.Unlock()
	l.dialing--
	if r == routeDirect {
		l.failures = 0
	}
	l.conns[c] = struct{}{}
	l.changedLocked()
	l.log.Info("edge connected", "route", r.String(), "host", l.url.Host, "conns", len(l.conns))
	return c
}

// probeDirect tries one direct connection while the link runs on the
// proxy. On success the connection joins the pool and new connections go
// direct again.
func (l *Link) probeDirect(ctx context.Context, wg *sync.WaitGroup) {
	sess, err := l.connect(ctx, routeDirect)
	l.mu.Lock()
	l.probing = false
	if err != nil {
		l.mu.Unlock()
		if ctx.Err() == nil {
			l.log.Info("direct route still failing; staying on the proxy", "err", err)
		}
		return
	}
	l.viaProxy = false
	l.dialing++ // register expects a dialer slot
	l.mu.Unlock()
	l.log.Info("direct route works again")
	c := l.register(sess, routeDirect)
	l.serve(ctx, c, wg)
}

// errEdgeFull: the edge answered 503, it holds as many home connections as
// it accepts. Not a failure of the route.
var errEdgeFull = errors.New("edge answered HTTP 503 (no room for another home connection)")

// connect dials the edge over route r and starts a session.
func (l *Link) connect(ctx context.Context, r route) (*mux.Session, error) {
	ctx, cancel := context.WithTimeout(ctx, l.cfg.DialTimeout)
	defer cancel()
	tr := l.transport(r)
	defer tr.CloseIdleConnections()
	client := &http.Client{
		Transport: tr,
		// The edge never redirects; following one could leak the secret.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	ws, resp, err := websocket.Dial(ctx, l.url.String(), &websocket.DialOptions{
		HTTPClient:      client,
		CompressionMode: websocket.CompressionDisabled,
	})
	if err != nil {
		if resp != nil {
			if resp.StatusCode == http.StatusServiceUnavailable {
				return nil, errEdgeFull
			}
			return nil, fmt.Errorf("edge answered HTTP %d", resp.StatusCode)
		}
		return nil, l.scrub(err)
	}
	maxFrame := l.cfg.Mux.MaxFrame
	if maxFrame <= 0 {
		maxFrame = mux.DefaultMaxFrame
	}
	ws.SetReadLimit(int64(maxFrame))
	return mux.NewSession(mux.WebSocket(ws), mux.RoleHome, l.cfg.Mux), nil
}

// scrub removes the home secret from an error message (net/http errors
// quote the URL).
func (l *Link) scrub(err error) error {
	msg := err.Error()
	if !strings.Contains(msg, l.secret) {
		return err
	}
	return errors.New(strings.ReplaceAll(msg, l.secret, "<secret>"))
}

// transport builds the HTTP transport for one attempt over route r.
func (l *Link) transport(r route) *http.Transport {
	host := l.url.Hostname()
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		if r == routeProxy && l.proxy != nil {
			return dialViaProxy(ctx, l.dial, l.proxy, addr)
		}
		return l.dial(ctx, network, addr)
	}
	tr := &http.Transport{
		Proxy:             nil, // the fallback proxy is explicit, never from the environment
		DialContext:       dial,
		ForceAttemptHTTP2: false,
		DisableKeepAlives: true,
	}
	if l.url.Scheme != "wss" {
		return tr
	}
	// The TLS handshake is done here rather than by http.Transport: for an
	// Upgrade request the transport would drop ALPN altogether, and the
	// protocol asks for exactly "http/1.1".
	tr.DialTLSContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		raw, err := dial(ctx, network, addr)
		if err != nil {
			return nil, err
		}
		var c net.Conn
		if l.cfg.TLS == TLSStandard {
			c, err = standardHandshake(ctx, raw, host, l.roots, l.cfg.InsecureSkipVerify)
		} else {
			c, err = chromeHandshake(ctx, raw, host, l.roots, l.cfg.InsecureSkipVerify)
		}
		if err != nil {
			raw.Close()
			return nil, err
		}
		return c, nil
	}
	return tr
}

// serve hands the connection's streams to the handlers until it dies.
func (l *Link) serve(ctx context.Context, c *conn, wg *sync.WaitGroup) {
	stop := context.AfterFunc(ctx, func() { c.sess.Close() })
	defer stop()
	var handlers sync.WaitGroup
	for {
		st, err := c.sess.Accept(ctx)
		if err != nil {
			break
		}
		handlers.Add(1)
		go func() {
			defer handlers.Done()
			l.dispatch(ctx, c, st)
		}()
	}
	l.mu.Lock()
	delete(l.conns, c)
	if time.Since(c.sess.Created()) < stableAfter {
		l.redialBackoff = min(max(l.redialBackoff*2, l.cfg.MinBackoff), l.cfg.MaxBackoff)
	} else {
		l.redialBackoff = l.cfg.MinBackoff
	}
	l.redialAt = time.Now().Add(jitter(l.redialBackoff))
	l.changedLocked()
	n := len(l.conns)
	l.mu.Unlock()
	if ctx.Err() == nil {
		l.log.Warn("edge connection lost", "route", c.route.String(), "conns", n, "reason", l.scrub(errOrUnknown(c.sess.Err())))
	}
	c.sess.Wait()
	handlers.Wait()
}

func errOrUnknown(err error) error {
	if err == nil {
		return errors.New("unknown")
	}
	return err
}

func (l *Link) dispatch(ctx context.Context, c *conn, st *mux.Stream) {
	defer st.Close(0)
	// Handlers stop when the stream ends (the phone left, the edge gave
	// up) or the link shuts down.
	hctx, cancel := context.WithCancel(st.Context())
	defer cancel()
	stop := context.AfterFunc(ctx, cancel)
	defer stop()

	switch st.Kind() {
	case mux.KindUnary:
		if l.cfg.Unary != nil {
			l.serveUnary(hctx, st)
		}
	case mux.KindEvents:
		if l.cfg.Events != nil {
			l.cfg.Events.ServeEvents(hctx, st)
		}
	case mux.KindCall:
		if l.cfg.Call == nil {
			return
		}
		var counted, finished bool // guarded by l.mu
		cs := &callStream{Stream: st, answered: func() {
			l.mu.Lock()
			if !finished {
				counted = true
				c.calls++
				l.changedLocked() // dial a spare so Conns connections stay free
			}
			l.mu.Unlock()
		}}
		defer func() {
			l.mu.Lock()
			finished = true
			if counted {
				c.calls--
				l.changedLocked()
			}
			l.mu.Unlock()
		}()
		l.cfg.Call.ServeCallStream(hctx, cs)
	}
}

// callStream is a "c" stream that reports the handler's first Write (see
// CallHandler).
type callStream struct {
	*mux.Stream
	once     sync.Once
	answered func()
}

func (cs *callStream) Write(ctx context.Context, p []byte) error {
	cs.once.Do(cs.answered)
	return cs.Stream.Write(ctx, p)
}

func (l *Link) serveUnary(ctx context.Context, st *mux.Stream) {
	rctx, cancel := context.WithTimeout(ctx, l.cfg.RequestTimeout)
	req, err := st.Read(rctx)
	cancel()
	if err != nil {
		return
	}
	resp, ok := l.cfg.Unary.ServeUnary(ctx, st.RemoteIP(), req)
	if !ok {
		return
	}
	wctx, cancel := context.WithTimeout(ctx, l.cfg.RequestTimeout)
	defer cancel()
	_ = st.Write(wctx, resp)
}
