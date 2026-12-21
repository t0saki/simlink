// Package sealed is home's end of the Noise layer (docs/transport.md
// sections 4 to 6.1). It sits between the streams internal/link accepts
// from the edge and the application:
//
//   - "x": a table of request sessions (handshake, then requests with
//     explicit nonces and a replay window); each decrypted request runs
//     through the ordinary /v1 http.Handler with the device's static key
//     in its context (core.WithSealedPeer).
//   - "e": a handshake, then GET /v1/stream of the same handler, every SSE
//     event becoming one sealed chunk.
//   - "c": a handshake, then the stream is a callconn.Conn whose messages
//     are plaintext call messages.
//
// Server implements link.UnaryHandler, link.EventsHandler and
// link.CallHandler.
package sealed

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"sync"
	"time"

	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// DeviceLookup finds the paired device of a Noise static key.
// *core.Service implements it.
type DeviceLookup interface {
	DeviceIDByStaticKey(ctx context.Context, key []byte) (id string, ok bool, err error)
}

// Config configures a Server. Zero values mean the defaults.
type Config struct {
	// Static is home's Noise static key pair (its public half is the k of
	// the pairing link).
	Static noise.KeyPair
	// Handler serves /v1/* (the httpapi handler).
	Handler http.Handler
	// Devices maps static keys to paired devices.
	Devices DeviceLookup
	// Calls runs call channels; nil refuses them.
	Calls callconn.Handler

	// SessionTTL is the lifetime of an "x" session of a paired device
	// (default 12 h, announced to the app as ttl).
	SessionTTL time.Duration
	// PairingTTL is the lifetime of a session whose key belongs to no
	// device; such a session can only call POST /v1/pair (default 10 min).
	PairingTTL time.Duration
	// MaxSessionsPerDevice (default 8, least recently used evicted),
	// MaxPairingSessions (default 64, all unknown keys together) and
	// MaxPairingSessionsPerSource (default 4, per phone address; IPv6 by
	// /64).
	MaxSessionsPerDevice        int
	MaxPairingSessions          int
	MaxPairingSessionsPerSource int
	// MaxResponse caps a sealed response body (default 15 MiB, below the
	// mux frame limit).
	MaxResponse int
	// HandshakeTimeout bounds waiting for message 1 on "e" and "c"
	// (default 15 s).
	HandshakeTimeout time.Duration
	// CallSendQueue bounds the messages a call channel buffers towards the
	// phone (default 50, one second of audio); CallWriteTimeout bounds one
	// write (default 5 s). Overflowing either kills the channel.
	CallSendQueue    int
	CallWriteTimeout time.Duration

	Logger *slog.Logger
	Now    func() time.Time
	// Random replaces crypto/rand for ephemeral keys and session ids. Only
	// tests that reproduce the shared vectors set it.
	Random io.Reader
}

func (c Config) withDefaults() Config {
	if c.SessionTTL <= 0 {
		c.SessionTTL = 12 * time.Hour
	}
	if c.PairingTTL <= 0 {
		c.PairingTTL = 10 * time.Minute
	}
	if c.MaxSessionsPerDevice <= 0 {
		c.MaxSessionsPerDevice = 8
	}
	if c.MaxPairingSessions <= 0 {
		c.MaxPairingSessions = 64
	}
	if c.MaxPairingSessionsPerSource <= 0 {
		c.MaxPairingSessionsPerSource = 4
	}
	if c.MaxResponse <= 0 {
		c.MaxResponse = 15 << 20
	}
	if c.HandshakeTimeout <= 0 {
		c.HandshakeTimeout = 15 * time.Second
	}
	if c.CallSendQueue <= 0 {
		c.CallSendQueue = 50
	}
	if c.CallWriteTimeout <= 0 {
		c.CallWriteTimeout = 5 * time.Second
	}
	if c.Logger == nil {
		c.Logger = slog.New(slog.DiscardHandler)
	}
	if c.Now == nil {
		c.Now = time.Now
	}
	return c
}

// Server is the sealed layer.
type Server struct {
	cfg      Config
	log      *slog.Logger
	sessions *sessionTable

	mu     sync.Mutex
	active map[noise.PublicKey]map[*activeStream]struct{}
}

// activeStream is an "e" or "c" stream that must end when its device is
// unpaired.
type activeStream struct{ stop func() }

// New returns a Server.
func New(cfg Config) (*Server, error) {
	cfg = cfg.withDefaults()
	if cfg.Handler == nil || cfg.Devices == nil {
		return nil, errors.New("sealed: Handler and Devices are required")
	}
	if check, err := noise.NewKeyPair(cfg.Static.Private[:]); err != nil || check.Public != cfg.Static.Public {
		return nil, errors.New("sealed: invalid static key pair")
	}
	return &Server{
		cfg:      cfg,
		log:      cfg.Logger,
		sessions: newSessionTable(cfg.MaxSessionsPerDevice, cfg.MaxPairingSessions, cfg.MaxPairingSessionsPerSource, cfg.Now),
		active:   map[noise.PublicKey]map[*activeStream]struct{}{},
	}, nil
}

// Sessions returns the number of live "x" sessions.
func (s *Server) Sessions() int { return s.sessions.len() }

// DropKey forgets every session of a static key and ends its event
// streams and call channels at once. Wire it to core.SetUnpairHook through
// UnpairHook.
func (s *Server) DropKey(staticKey []byte) {
	key, err := noise.ParsePublicKey(staticKey)
	if err != nil {
		return
	}
	n := s.sessions.dropKey(key)
	s.mu.Lock()
	streams := s.active[key]
	delete(s.active, key)
	s.mu.Unlock()
	for a := range streams {
		a.stop()
	}
	if n > 0 || len(streams) > 0 {
		s.log.Info("sealed: device keys revoked", "sessions", n, "streams", len(streams))
	}
}

// UnpairHook returns a function for core.Service.SetUnpairHook.
func (s *Server) UnpairHook() func(deviceID string, staticKey []byte) {
	return func(_ string, staticKey []byte) {
		if len(staticKey) > 0 {
			s.DropKey(staticKey)
		}
	}
}

func (s *Server) track(key noise.PublicKey, stop func()) func() {
	a := &activeStream{stop: stop}
	s.mu.Lock()
	m := s.active[key]
	if m == nil {
		m = map[*activeStream]struct{}{}
		s.active[key] = m
	}
	m[a] = struct{}{}
	s.mu.Unlock()
	return func() {
		s.mu.Lock()
		if m := s.active[key]; m != nil {
			delete(m, a)
			if len(m) == 0 {
				delete(s.active, key)
			}
		}
		s.mu.Unlock()
	}
}

// newSID returns a random session id.
func (s *Server) newSID() (seal.SID, error) {
	if s.cfg.Random == nil {
		return seal.NewSID()
	}
	var sid seal.SID
	_, err := io.ReadFull(s.cfg.Random, sid[:])
	return sid, err
}

// prologue binds a handshake to its channel (docs/transport.md 4.1).
func prologue(channel string) []byte { return []byte("simlink/1/" + channel) }

// respond runs the responder side of a handshake on msg1 and reports the
// authenticated initiator key. The message 1 payload must be empty: it
// has no forward secrecy, so the protocol never uses it.
func (s *Server) respond(channel string, msg1 []byte) (*noise.HandshakeState, noise.PublicKey, error) {
	hs, err := noise.NewHandshake(noise.Responder, noise.Config{Prologue: prologue(channel), Static: s.cfg.Static, Random: s.cfg.Random})
	if err != nil {
		return nil, noise.PublicKey{}, err
	}
	payload, err := hs.ReadMessage(msg1)
	if err != nil {
		return nil, noise.PublicKey{}, err
	}
	if len(payload) != 0 {
		return nil, noise.PublicKey{}, errors.New("sealed: message 1 payload must be empty")
	}
	key, _ := hs.PeerStatic()
	return hs, key, nil
}
