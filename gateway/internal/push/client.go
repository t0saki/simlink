package push

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	mrand "math/rand/v2"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// Apple's hosts (docs/api.md 5.0).
const (
	SandboxURL    = "https://api.sandbox.push.apple.com"
	ProductionURL = "https://api.push.apple.com"
)

// Payload limits enforced by APNs.
const (
	MaxPayloadBytes     = 4096 // alert notifications
	MaxVoIPPayloadBytes = 5120 // VoIP pushes
)

// alertTTL is how long APNs keeps an alert for an offline phone.
const alertTTL = 24 * time.Hour

// ClientConfig configures a Client. Only the key material is required.
type ClientConfig struct {
	// KeyP8 is the content of AuthKey_<KEYID>.p8. It may be empty in dry-run
	// mode, in which case a throwaway key is generated so the JWT path still
	// runs.
	KeyP8  []byte
	KeyID  string
	TeamID string

	// DryRun builds and signs everything, logs the request shape with
	// secrets redacted, and sends nothing.
	DryRun bool

	// SandboxURL and ProductionURL override Apple's hosts (tests, or a relay
	// that forwards to Apple). Scheme and host only, no trailing path.
	SandboxURL    string
	ProductionURL string

	// Transport, if set, is cloned and used for all requests: set its Proxy
	// for an outbound HTTP CONNECT proxy, its DialContext for a custom dialer
	// (e.g. golang.org/x/net/proxy for SOCKS5), or its TLSClientConfig for
	// tests. The clone is forced to HTTP/2 only, because APNs rejects
	// HTTP/1.1. If nil, a transport without any proxy is used; environment
	// proxy variables are deliberately not honoured implicitly.
	Transport *http.Transport

	// Clock is used for JWT iat/reuse and apns-expiration. Default time.Now.
	Clock func() time.Time

	Logger *slog.Logger

	// RequestTimeout bounds one HTTP attempt. Default 10s.
	RequestTimeout time.Duration
	// MaxAlertAttempts bounds attempts for an alert push on 429, 5xx and
	// network errors. Default 3. VoIP pushes always get exactly one.
	MaxAlertAttempts int
	// RetryBaseDelay is the first backoff delay; it doubles per attempt
	// with ±20% jitter. Default 1s.
	RetryBaseDelay time.Duration
}

// Client sends pushes to APNs. It is safe for concurrent use; all requests
// share one HTTP/2 connection per host, as Apple asks.
type Client struct {
	http           *http.Client
	transport      *http.Transport
	tokens         *providerToken
	baseURL        map[Environment]string
	dryRun         bool
	clock          func() time.Time
	log            *slog.Logger
	requestTimeout time.Duration
	maxAttempts    int
	retryBase      time.Duration
}

// NewClient validates the configuration and signs a first provider token so
// a wrong key fails at startup rather than on the first incoming call.
func NewClient(cfg ClientConfig) (*Client, error) {
	c := &Client{
		dryRun:         cfg.DryRun,
		clock:          cfg.Clock,
		log:            cfg.Logger,
		requestTimeout: cfg.RequestTimeout,
		maxAttempts:    cfg.MaxAlertAttempts,
		retryBase:      cfg.RetryBaseDelay,
		baseURL: map[Environment]string{
			Sandbox:    SandboxURL,
			Production: ProductionURL,
		},
	}
	if c.clock == nil {
		c.clock = time.Now
	}
	if c.log == nil {
		c.log = slog.New(slog.DiscardHandler)
	}
	if c.requestTimeout <= 0 {
		c.requestTimeout = 10 * time.Second
	}
	if c.maxAttempts <= 0 {
		c.maxAttempts = 3
	}
	if c.retryBase <= 0 {
		c.retryBase = time.Second
	}
	for env, u := range map[Environment]string{Sandbox: cfg.SandboxURL, Production: cfg.ProductionURL} {
		if u == "" {
			continue
		}
		parsed, err := url.Parse(u)
		if err != nil || parsed.Scheme != "https" || parsed.Host == "" || (parsed.Path != "" && parsed.Path != "/") {
			return nil, fmt.Errorf("push: %s URL must be https://host[:port]", env)
		}
		c.baseURL[env] = strings.TrimSuffix(u, "/")
	}

	var key *ecdsa.PrivateKey
	keyID, teamID := cfg.KeyID, cfg.TeamID
	switch {
	case len(cfg.KeyP8) > 0:
		k, err := ParseP8Key(cfg.KeyP8)
		if err != nil {
			return nil, err
		}
		key = k
	case cfg.DryRun:
		k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return nil, fmt.Errorf("push: dry-run key: %w", err)
		}
		key = k
	default:
		return nil, errors.New("push: APNs auth key (.p8) is required unless dry-run")
	}
	if cfg.DryRun {
		if keyID == "" {
			keyID = "DRYRUNKEY0"
		}
		if teamID == "" {
			teamID = "DRYRUNTEAM"
		}
	}
	if keyID == "" || teamID == "" {
		return nil, errors.New("push: APNs key ID and team ID are required")
	}
	c.tokens = &providerToken{key: key, keyID: keyID, teamID: teamID, clock: c.clock}
	if _, err := c.tokens.get(); err != nil {
		return nil, err
	}

	c.transport = newTransport(cfg.Transport)
	c.http = &http.Client{
		Transport: c.transport,
		// APNs never redirects; following one would carry the JWT elsewhere.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	return c, nil
}

// newTransport returns an HTTP/2-only transport derived from base.
func newTransport(base *http.Transport) *http.Transport {
	var t *http.Transport
	if base != nil {
		t = base.Clone()
	} else {
		dialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
		t = &http.Transport{
			DialContext:         dialer.DialContext,
			TLSHandshakeTimeout: 10 * time.Second,
			// Apple wants long-lived connections; the ping below detects
			// ones that died silently (NAT timeouts, proxies).
			IdleConnTimeout: time.Hour,
		}
	}
	// For HTTP/2 this limits connections being dialled at once, not the total:
	// a burst of pushes on a cold client then shares one new connection
	// instead of each dialling its own, which APNs would see as abuse.
	t.MaxConnsPerHost = 1
	protocols := new(http.Protocols)
	protocols.SetHTTP2(true)
	t.Protocols = protocols
	if t.HTTP2 == nil {
		t.HTTP2 = &http.HTTP2Config{
			SendPingTimeout: time.Minute,
			PingTimeout:     10 * time.Second,
		}
	}
	return t
}

// Close releases idle connections.
func (c *Client) Close() {
	c.transport.CloseIdleConnections()
}

// DryRun reports whether the client only logs.
func (c *Client) DryRun() bool { return c.dryRun }

// Notification is one push to one device token.
type Notification struct {
	Kind       Kind
	Token      string      // hex device token: VoIP token for KindVoIP, APNs token for KindAlert
	Env        Environment // which APNs host the token belongs to
	BundleID   string      // the topic is BundleID for alerts and BundleID+".voip" for VoIP
	CollapseID string      // VoIP only, required: the call_id
	Payload    []byte      // complete JSON body
}

func (n Notification) topic() string {
	if n.Kind == KindVoIP {
		return n.BundleID + ".voip"
	}
	return n.BundleID
}

// validate checks everything that ends up in the URL or headers, so bad
// input from a device record can never reach the wire.
func (n Notification) validate() error {
	if n.Kind != KindVoIP && n.Kind != KindAlert {
		return errors.New("push: unknown notification kind")
	}
	if !validToken(n.Token) {
		return errors.New("push: device token is not lowercase hex")
	}
	if n.Env != Sandbox && n.Env != Production {
		return errors.New("push: unknown APNs environment")
	}
	if !validBundleID(n.BundleID) {
		return errors.New("push: invalid bundle id")
	}
	limit := MaxPayloadBytes
	if n.Kind == KindVoIP {
		limit = MaxVoIPPayloadBytes
		if !validCollapseID(n.CollapseID) {
			return errors.New("push: VoIP push needs a call_id collapse id of 1–64 printable bytes")
		}
	} else if n.CollapseID != "" {
		return errors.New("push: alert pushes carry no collapse id (docs/api.md 5.0)")
	}
	if len(n.Payload) == 0 || len(n.Payload) > limit {
		return fmt.Errorf("push: payload size %d outside 1..%d", len(n.Payload), limit)
	}
	return nil
}

// Outcome classifies a send (docs/api.md 5.0, response handling).
type Outcome int

const (
	OutcomeSent      Outcome = iota + 1 // 200
	OutcomeDryRun                       // built and logged, nothing sent
	OutcomeTokenDead                    // 410, or 400 BadDeviceToken: forget the token
	OutcomeBadTopic                     // bundle id and token or team disagree: configuration
	OutcomeAuth                         // provider token rejected (expired, invalid key/key ID/team ID)
	OutcomeTransient                    // 429, 5xx or network error, after any retries
	OutcomeRejected                     // other 4xx, or refused locally before sending
)

func (o Outcome) String() string {
	switch o {
	case OutcomeSent:
		return "sent"
	case OutcomeDryRun:
		return "dry-run"
	case OutcomeTokenDead:
		return "token-dead"
	case OutcomeBadTopic:
		return "bad-topic"
	case OutcomeAuth:
		return "auth"
	case OutcomeTransient:
		return "transient"
	case OutcomeRejected:
		return "rejected"
	default:
		return "unknown"
	}
}

// Result is the outcome of Client.Send. Reason and Err never contain the
// full device token or the JWT.
type Result struct {
	Outcome  Outcome
	Status   int    // HTTP status of the last attempt, 0 if none
	Reason   string // APNs "reason", or a local description
	APNsID   string // apns-id response header
	UniqueID string // apns-unique-id (sandbox only), searchable in the push console
	Attempts int    // HTTP attempts made
	Err      error  // network or local error, if any
}

// APNs reasons the client acts on.
const (
	reasonExpiredProviderToken = "ExpiredProviderToken"
	reasonBadDeviceToken       = "BadDeviceToken"
)

// classify maps an APNs response to an Outcome.
func classify(status int, reason string) Outcome {
	switch {
	case status == http.StatusOK:
		return OutcomeSent
	case status == http.StatusGone:
		return OutcomeTokenDead
	case status == http.StatusBadRequest && reason == reasonBadDeviceToken:
		return OutcomeTokenDead
	case status == http.StatusBadRequest && (reason == "DeviceTokenNotForTopic" || reason == "TopicDisallowed" ||
		reason == "BadTopic" || reason == "MissingTopic"):
		return OutcomeBadTopic
	case status == http.StatusForbidden:
		return OutcomeAuth
	case status == http.StatusTooManyRequests || status >= 500:
		return OutcomeTransient
	default:
		return OutcomeRejected
	}
}

// Send delivers n. Alert pushes are retried with exponential backoff on 429,
// 5xx and network errors, up to MaxAlertAttempts, and once immediately after
// a provider-token refresh. VoIP pushes get exactly one HTTP attempt whatever
// happens: a repeated VoIP push for the same call is worse than none
// (docs/api.md 5.1).
func (c *Client) Send(ctx context.Context, n Notification) Result {
	if err := n.validate(); err != nil {
		return Result{Outcome: OutcomeRejected, Reason: err.Error(), Err: err}
	}
	if c.dryRun {
		return c.dryRunSend(n)
	}
	maxAttempts := c.maxAttempts
	if n.Kind == KindVoIP {
		maxAttempts = 1
	}
	for attempt := 1; ; attempt++ {
		res, tokenRefreshed := c.attempt(ctx, n)
		res.Attempts = attempt
		if attempt >= maxAttempts || ctx.Err() != nil {
			return res
		}
		switch {
		case res.Outcome == OutcomeAuth && tokenRefreshed:
			c.log.Debug("apns retry with fresh provider token", "kind", n.Kind, "token", MaskToken(n.Token))
		case res.Outcome == OutcomeTransient:
			delay := c.backoff(attempt)
			c.log.Debug("apns retry", "kind", n.Kind, "token", MaskToken(n.Token),
				"status", res.Status, "reason", res.Reason, "attempt", attempt, "delay", delay)
			if !sleep(ctx, delay) {
				return res
			}
		default:
			return res
		}
	}
}

// attempt makes one HTTP request. tokenRefreshed reports that APNs called the
// provider token expired and a different one will be used next time.
func (c *Client) attempt(ctx context.Context, n Notification) (res Result, tokenRefreshed bool) {
	jwt, err := c.tokens.get()
	if err != nil {
		return Result{Outcome: OutcomeAuth, Reason: "cannot sign provider token", Err: err}, false
	}
	ctx, cancel := context.WithTimeout(ctx, c.requestTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.url(n), bytes.NewReader(n.Payload))
	if err != nil {
		err = redact(err, n.Token)
		return Result{Outcome: OutcomeRejected, Reason: err.Error(), Err: err}, false
	}
	req.Header = c.headers(n)
	req.Header.Set("authorization", "bearer "+jwt)

	resp, err := c.http.Do(req)
	if err != nil {
		err = redact(err, n.Token)
		return Result{Outcome: OutcomeTransient, Reason: err.Error(), Err: err}, false
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<10))
	// Drain what is left so the stream ends cleanly; the connection is shared.
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))

	res = Result{
		Status:   resp.StatusCode,
		APNsID:   resp.Header.Get("apns-id"),
		UniqueID: resp.Header.Get("apns-unique-id"),
	}
	if resp.StatusCode != http.StatusOK {
		var apnsErr struct {
			Reason string `json:"reason"`
		}
		if json.Unmarshal(body, &apnsErr) == nil && apnsErr.Reason != "" {
			res.Reason = apnsErr.Reason
		} else {
			res.Reason = http.StatusText(resp.StatusCode)
		}
	}
	res.Outcome = classify(resp.StatusCode, res.Reason)
	if res.Reason == reasonExpiredProviderToken {
		tokenRefreshed = c.tokens.expired(jwt)
		if !tokenRefreshed {
			c.log.Warn("apns says the provider token expired although it is younger than 20 minutes; check the system clock")
		}
	}
	return res, tokenRefreshed
}

func (c *Client) url(n Notification) string {
	return c.baseURL[n.Env] + "/3/device/" + n.Token
}

// headers builds the table of docs/api.md 5.0 (authorization is added by the
// caller so dry-run output never sees it).
func (c *Client) headers(n Notification) http.Header {
	h := make(http.Header, 7)
	h.Set("content-type", "application/json")
	h.Set("apns-topic", n.topic())
	h.Set("apns-priority", "10")
	if n.Kind == KindVoIP {
		h.Set("apns-push-type", "voip")
		// 0: deliver now or never. A call push that arrives late only makes
		// iOS flash a call screen for a call that is already over.
		h.Set("apns-expiration", "0")
		h.Set("apns-collapse-id", n.CollapseID)
	} else {
		h.Set("apns-push-type", "alert")
		// Keep it for a phone that is offline for a while.
		h.Set("apns-expiration", strconv.FormatInt(c.clock().Add(alertTTL).Unix(), 10))
	}
	return h
}

func (c *Client) backoff(attempt int) time.Duration {
	d := c.retryBase << (attempt - 1)
	if d <= 0 || d > 30*time.Second {
		d = 30 * time.Second
	}
	return time.Duration(float64(d) * (0.8 + 0.4*mrand.Float64()))
}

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

// dryRunSend logs what would be sent. The JWT is signed (so key problems
// show up) but only its shape is logged; the token is masked, a VoIP "from"
// is masked and the ciphertext is reduced to its length.
func (c *Client) dryRunSend(n Notification) Result {
	jwt, err := c.tokens.get()
	if err != nil {
		return Result{Outcome: OutcomeAuth, Reason: "cannot sign provider token", Err: err}
	}
	h := c.headers(n)
	h.Set("authorization", "bearer <redacted>")
	headers := make([]any, 0, 2*len(h))
	for k := range h {
		headers = append(headers, slog.String(strings.ToLower(k), h.Get(k)))
	}
	c.log.Info("apns dry-run",
		"method", http.MethodPost,
		"url", c.baseURL[n.Env]+"/3/device/"+MaskToken(n.Token),
		slog.Group("headers", headers...),
		"payload", redactPayload(n.Payload),
		"jwt", fmt.Sprintf("ES256, %d segments, %d bytes", strings.Count(jwt, ".")+1, len(jwt)),
	)
	return Result{Outcome: OutcomeDryRun}
}

// redactPayload returns the payload JSON with the fields that carry personal
// data masked.
func redactPayload(p []byte) string {
	var m map[string]any
	dec := json.NewDecoder(bytes.NewReader(p))
	dec.UseNumber()
	if err := dec.Decode(&m); err != nil {
		return fmt.Sprintf("<%d bytes, not a JSON object>", len(p))
	}
	if from, ok := m["from"].(string); ok {
		m["from"] = maskNumber(from)
	}
	if enc, ok := m["enc"].(string); ok {
		m["enc"] = fmt.Sprintf("<%d base64 chars>", len(enc))
	}
	out, err := json.Marshal(m)
	if err != nil {
		return fmt.Sprintf("<%d bytes>", len(p))
	}
	return string(out)
}

// redactedError carries a transport error whose text has the device token
// masked: *url.Error embeds the full request URL, and the token is in it.
type redactedError struct {
	msg   string
	cause error
}

func (e *redactedError) Error() string { return e.msg }
func (e *redactedError) Unwrap() error { return e.cause }

func redact(err error, token string) error {
	cause := err
	var ue *url.Error
	if errors.As(err, &ue) {
		cause = ue.Err
	}
	msg := cause.Error()
	if token != "" {
		msg = strings.ReplaceAll(msg, token, MaskToken(token))
	}
	return &redactedError{msg: msg, cause: cause}
}
