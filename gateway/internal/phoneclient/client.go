// Package phoneclient is a Go implementation of the phone side of the
// Simlink transport (docs/transport.md): pairing, sealed "x" requests with
// session reuse and one retry on "session unknown", the sealed event
// stream and the call channel, plus the plaintext mode against a LAN
// gateway. End-to-end tests and debugging tools use it; the app has its
// own Swift implementation of the same protocol.
package phoneclient

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// Credentials are what pairing yields (the app's Credentials).
type Credentials struct {
	Root      string // root URL without trailing slash
	DeviceID  string
	Token     string // bearer token (plaintext mode; sent inside envelopes too)
	PushKey   string
	HomeKey   *noise.PublicKey // sealed mode: home's static key
	DeviceKey *noise.KeyPair   // sealed mode: this device's static key
}

// Sealed reports whether the credentials use the Noise transport.
func (c Credentials) Sealed() bool { return c.HomeKey != nil && c.DeviceKey != nil }

// Options tune a Client.
type Options struct {
	// HTTPClient carries every request (default: a fresh http.Client with
	// no overall timeout; event streams are long-lived).
	HTTPClient *http.Client
	// RequestTimeout bounds one request/response exchange (default 20 s).
	RequestTimeout time.Duration
}

// Client talks to one gateway.
type Client struct {
	creds Credentials
	http  *http.Client
	rto   time.Duration

	mu   sync.Mutex // serialises handshakes; guards sess
	sess *XSession
}

// New returns a client for paired credentials.
func New(creds Credentials, opts Options) (*Client, error) {
	if creds.Root == "" {
		return nil, errors.New("phoneclient: no root URL")
	}
	if (creds.HomeKey == nil) != (creds.DeviceKey == nil) {
		return nil, errors.New("phoneclient: sealed mode needs both keys")
	}
	creds.Root = strings.TrimSuffix(creds.Root, "/")
	c := &Client{creds: creds, http: opts.HTTPClient, rto: opts.RequestTimeout}
	if c.http == nil {
		c.http = &http.Client{}
	}
	if c.rto <= 0 {
		c.rto = 20 * time.Second
	}
	return c, nil
}

// Credentials returns the client's credentials.
func (c *Client) Credentials() Credentials { return c.creds }

// Response is the (inner, in sealed mode) HTTP response.
type Response struct {
	Status int
	Header map[string]string // lowercase names
	Body   []byte
}

// JSON decodes the body into v.
func (r *Response) JSON(v any) error { return json.Unmarshal(r.Body, v) }

// RelayError is a non-200 answer of the edge itself (404, 413, 429, 503,
// 504): a transport error, never an authentication failure.
type RelayError struct {
	Status  int
	Offline bool // X-Relay: offline
}

func (e *RelayError) Error() string {
	if e.Offline {
		return fmt.Sprintf("phoneclient: relay %d, home offline", e.Status)
	}
	return fmt.Sprintf("phoneclient: relay answered %d", e.Status)
}

// Errors.
var (
	// ErrSessionUnknown: home did not know the session even after a fresh
	// handshake.
	ErrSessionUnknown = errors.New("phoneclient: session unknown after re-handshake")
	// ErrBadResponse: a response failed to authenticate or decode.
	ErrBadResponse = errors.New("phoneclient: response does not verify")
)

const maxBody = 32 << 20

// Pair pairs with the gateway named in link and returns a client for the
// new device. In sealed mode it generates the device key, handshakes on a
// dedicated "x" session and sends POST /v1/pair through it.
func Pair(ctx context.Context, link PairingLink, deviceName string, opts Options) (*Client, error) {
	body, _ := json.Marshal(map[string]string{"code": link.Code, "device_name": deviceName})
	creds := Credentials{Root: strings.TrimSuffix(link.Root, "/"), HomeKey: link.HomeKey}
	if link.HomeKey != nil {
		kp, err := noise.GenerateKeyPair()
		if err != nil {
			return nil, err
		}
		creds.DeviceKey = &kp
	}
	tmp, err := New(creds, opts)
	if err != nil {
		return nil, err
	}
	var resp *Response
	if creds.Sealed() {
		// A session of an unregistered key may only pair, so it is not
		// kept for later requests.
		s, err := tmp.Handshake(ctx)
		if err != nil {
			return nil, err
		}
		resp, err = tmp.exchange(ctx, s, "POST", "/v1/pair", body)
		if err != nil {
			return nil, err
		}
	} else if resp, err = tmp.plain(ctx, "POST", "/v1/pair", body); err != nil {
		return nil, err
	}
	if resp.Status != http.StatusOK {
		return nil, &StatusError{Response: resp}
	}
	var res struct {
		DeviceID string `json:"device_id"`
		Token    string `json:"token"`
		PushKey  string `json:"push_key"`
	}
	if err := resp.JSON(&res); err != nil || res.DeviceID == "" {
		return nil, fmt.Errorf("phoneclient: pairing response: %v", err)
	}
	creds.DeviceID, creds.Token, creds.PushKey = res.DeviceID, res.Token, res.PushKey
	return New(creds, opts)
}

// StatusError is a non-2xx inner response where one was required.
type StatusError struct{ Response *Response }

func (e *StatusError) Error() string {
	return fmt.Sprintf("phoneclient: HTTP %d: %s", e.Response.Status, bytes.TrimSpace(e.Response.Body))
}

// Do sends one API request: method, path (relative to the root, with any
// query) and an optional JSON body. Any HTTP status comes back as a
// Response; errors are transport failures.
func (c *Client) Do(ctx context.Context, method, path string, body []byte) (*Response, error) {
	if !c.creds.Sealed() {
		return c.plain(ctx, method, path, body)
	}
	for attempt := 0; attempt < 2; attempt++ {
		s, err := c.session(ctx)
		if err != nil {
			return nil, err
		}
		resp, err := c.exchange(ctx, s, method, path, body)
		if errors.Is(err, seal.ErrSessionUnknown) {
			c.invalidate(s)
			continue
		}
		return resp, err
	}
	return nil, ErrSessionUnknown
}

// plain is a plaintext-mode request with the bearer token.
func (c *Client) plain(ctx context.Context, method, path string, body []byte) (*Response, error) {
	ctx, cancel := context.WithTimeout(ctx, c.rto)
	defer cancel()
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.creds.Root+path, rd)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json; charset=utf-8")
	}
	if c.creds.Token != "" {
		req.Header.Set("Authorization", "Bearer "+c.creds.Token)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, maxBody))
	if err != nil {
		return nil, err
	}
	h := map[string]string{}
	for k, vs := range resp.Header {
		h[strings.ToLower(k)] = strings.Join(vs, ", ")
	}
	return &Response{Status: resp.StatusCode, Header: h, Body: b}, nil
}

// PostRelay POSTs an opaque body to {root}/<entry> and returns the
// response body of a 200; anything else is a *RelayError.
func (c *Client) PostRelay(ctx context.Context, entry string, body []byte) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, c.rto)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.creds.Root+"/"+entry, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("Accept", "application/octet-stream")
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<16))
		return nil, &RelayError{Status: resp.StatusCode, Offline: strings.EqualFold(resp.Header.Get("X-Relay"), "offline")}
	}
	return io.ReadAll(io.LimitReader(resp.Body, maxBody))
}
