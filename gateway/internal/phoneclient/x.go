package phoneclient

import (
	"context"
	"errors"
	"fmt"
	"sync/atomic"
	"time"

	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// XSession is one "x" channel session (docs/transport.md 4.4). Requests
// take nonces from Next; they may be in flight concurrently.
type XSession struct {
	SID     seal.SID
	TTL     time.Duration
	expires time.Time
	c2h     *noise.CipherState
	h2c     *noise.CipherState
	next    atomic.Uint64
}

// Next returns a fresh nonce.
func (s *XSession) Next() uint64 { return s.next.Add(1) - 1 }

// prologue binds a handshake to its channel.
func prologue(channel string) []byte { return []byte("simlink/1/" + channel) }

func (c *Client) initiator(channel string) (*noise.HandshakeState, error) {
	if !c.creds.Sealed() {
		return nil, errors.New("phoneclient: not in sealed mode")
	}
	return noise.NewHandshake(noise.Initiator, noise.Config{
		Prologue:     prologue(channel),
		Static:       *c.creds.DeviceKey,
		RemoteStatic: *c.creds.HomeKey,
	})
}

// Handshake establishes a new "x" session (not cached; Do manages its own).
func (c *Client) Handshake(ctx context.Context) (*XSession, error) {
	hs, err := c.initiator("x")
	if err != nil {
		return nil, err
	}
	msg1, err := hs.WriteMessage(nil)
	if err != nil {
		return nil, err
	}
	msg2, err := c.PostRelay(ctx, "x", seal.EncodeHandshakeRequest(msg1))
	if err != nil {
		return nil, err
	}
	payload, err := hs.ReadMessage(msg2)
	if err != nil {
		return nil, fmt.Errorf("%w: handshake reply: %v", ErrBadResponse, err)
	}
	info, err := seal.ParseSessionInfo(payload)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrBadResponse, err)
	}
	c2h, h2c, err := hs.Split()
	if err != nil {
		return nil, err
	}
	ttl := time.Duration(info.TTL) * time.Second
	margin := min(time.Minute, ttl/10)
	return &XSession{SID: info.SID, TTL: ttl, expires: time.Now().Add(ttl - margin), c2h: c2h, h2c: h2c}, nil
}

// session returns the cached session or makes one; concurrent callers
// share one handshake.
func (c *Client) session(ctx context.Context) (*XSession, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.sess != nil && time.Now().Before(c.sess.expires) {
		return c.sess, nil
	}
	s, err := c.Handshake(ctx)
	if err != nil {
		return nil, err
	}
	c.sess = s
	return s, nil
}

// invalidate drops s if it is still the cached session.
func (c *Client) invalidate(s *XSession) {
	c.mu.Lock()
	if c.sess == s {
		c.sess = nil
	}
	c.mu.Unlock()
}

// SealRequest builds the body of one sealed request with nonce n: the
// envelope of transport.md 4.4 with the usual headers.
func (c *Client) SealRequest(s *XSession, n uint64, method, path string, body []byte) ([]byte, error) {
	h := map[string]string{"accept": "application/json"}
	if c.creds.Token != "" {
		h["authorization"] = "Bearer " + c.creds.Token
	}
	if body != nil {
		h["content-type"] = "application/json; charset=utf-8"
	}
	env, err := seal.EncodeRequestEnvelope(seal.RequestHeader{Method: method, Path: path, Header: h}, body)
	if err != nil {
		return nil, err
	}
	return seal.SealRequest(s.c2h, s.SID, n, env)
}

// OpenResponse decrypts the answer to the request with nonce n. It
// returns seal.ErrSessionUnknown for the 0x00 answer.
func (c *Client) OpenResponse(s *XSession, n uint64, body []byte) (*Response, error) {
	content, err := seal.OpenResponse(s.h2c, s.SID, n, body)
	if err != nil {
		if errors.Is(err, seal.ErrSessionUnknown) {
			return nil, err
		}
		return nil, fmt.Errorf("%w: %v", ErrBadResponse, err)
	}
	hdr, b, err := seal.DecodeResponseEnvelope(content)
	if err != nil {
		return nil, fmt.Errorf("%w: envelope: %v", ErrBadResponse, err)
	}
	if hdr.Header == nil {
		hdr.Header = map[string]string{}
	}
	return &Response{Status: hdr.Status, Header: hdr.Header, Body: b}, nil
}

// exchange sends one request on session s.
func (c *Client) exchange(ctx context.Context, s *XSession, method, path string, body []byte) (*Response, error) {
	n := s.Next()
	req, err := c.SealRequest(s, n, method, path, body)
	if err != nil {
		return nil, err
	}
	raw, err := c.PostRelay(ctx, "x", req)
	if err != nil {
		return nil, err
	}
	return c.OpenResponse(s, n, raw)
}
