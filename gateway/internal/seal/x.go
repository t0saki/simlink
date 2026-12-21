package seal

import (
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"

	"simlink/gateway/internal/noise"
)

// Leading bytes of "x" channel bodies (docs/transport.md 4.4).
const (
	// XSessionUnknown is the whole response body when home does not know
	// the session or the replay check failed.
	XSessionUnknown byte = 0x00
	// XHandshake prefixes a request body carrying Noise message 1.
	XHandshake byte = 0x01
	// XRequest prefixes a sealed request.
	XRequest byte = 0x02
)

const (
	// SIDLen is the size of a session id on the wire.
	SIDLen = 8
	// XRequestHeaderLen is 0x02 ‖ sid(8) ‖ n(8).
	XRequestHeaderLen = 1 + SIDLen + 8
	// minSealedLen is the smallest possible AEAD output of a sealed frame.
	minSealedLen = FrameHeaderLen + noise.TagLen
	// adRequest and adResponse end the associated data so a request can
	// never be replayed as a response or vice versa.
	adRequest  byte = 0x71 // 'q'
	adResponse byte = 0x72 // 'r'
)

// ErrSessionUnknown is returned by OpenResponse for the single-byte 0x00
// body: the app should drop the session, handshake again and retry once.
var ErrSessionUnknown = errors.New("seal: session unknown to home")

// SID is an "x" channel session id. It travels as 8 raw bytes in request
// bodies and as 16 lowercase hex characters in the handshake reply JSON.
type SID [SIDLen]byte

// NewSID returns a random session id from crypto/rand.
func NewSID() (SID, error) {
	var s SID
	if _, err := rand.Read(s[:]); err != nil {
		return SID{}, fmt.Errorf("seal: generating sid: %w", err)
	}
	return s, nil
}

// ParseSID parses the 16-hex-character text form.
func ParseSID(text string) (SID, error) {
	var s SID
	if len(text) != 2*SIDLen {
		return s, fmt.Errorf("%w: sid must be %d hex characters", ErrMalformed, 2*SIDLen)
	}
	if _, err := hex.Decode(s[:], []byte(text)); err != nil {
		return SID{}, fmt.Errorf("%w: sid is not hex", ErrMalformed)
	}
	return s, nil
}

// String returns the lowercase hex form.
func (s SID) String() string { return hex.EncodeToString(s[:]) }

// MarshalText implements encoding.TextMarshaler (used by JSON).
func (s SID) MarshalText() ([]byte, error) { return []byte(s.String()), nil }

// UnmarshalText implements encoding.TextUnmarshaler (used by JSON).
func (s *SID) UnmarshalText(text []byte) error {
	v, err := ParseSID(string(text))
	if err != nil {
		return err
	}
	*s = v
	return nil
}

// SessionInfo is the payload of Noise message 2 on the "x" channel:
// {"sid": "<16 hex>", "ttl": <seconds>}.
type SessionInfo struct {
	SID SID `json:"sid"`
	TTL int `json:"ttl"`
}

// EncodeSessionInfo encodes the handshake reply payload.
func EncodeSessionInfo(info SessionInfo) ([]byte, error) {
	if info.TTL <= 0 {
		return nil, fmt.Errorf("%w: ttl must be positive", ErrMalformed)
	}
	return json.Marshal(info)
}

// ParseSessionInfo decodes the handshake reply payload. A missing sid or a
// non-positive ttl is an error: the app could not use such a session.
func ParseSessionInfo(b []byte) (SessionInfo, error) {
	var raw struct {
		SID *SID `json:"sid"`
		TTL int  `json:"ttl"`
	}
	if err := json.Unmarshal(b, &raw); err != nil {
		return SessionInfo{}, fmt.Errorf("%w: session info: %v", ErrMalformed, err)
	}
	if raw.SID == nil || raw.TTL <= 0 {
		return SessionInfo{}, fmt.Errorf("%w: session info needs sid and a positive ttl", ErrMalformed)
	}
	return SessionInfo{SID: *raw.SID, TTL: raw.TTL}, nil
}

// XBody is a decoded "x" request body. Exactly one group of fields is set,
// selected by Kind.
type XBody struct {
	Kind byte // XHandshake or XRequest

	// Handshake is Noise message 1 (Kind == XHandshake).
	Handshake []byte

	// SID, N and Ciphertext describe a sealed request (Kind == XRequest).
	SID        SID
	N          uint64
	Ciphertext []byte
}

// ParseXRequest splits an "x" request body. Slices alias body. It checks
// only framing; the Noise layer authenticates the rest.
func ParseXRequest(body []byte) (XBody, error) {
	if len(body) == 0 {
		return XBody{}, fmt.Errorf("%w: empty x body", ErrTruncated)
	}
	switch body[0] {
	case XHandshake:
		if len(body) == 1 {
			return XBody{}, fmt.Errorf("%w: handshake without message", ErrTruncated)
		}
		if len(body)-1 > noise.MaxHandshakeLen {
			return XBody{}, fmt.Errorf("%w: handshake message of %d bytes", ErrTooLarge, len(body)-1)
		}
		return XBody{Kind: XHandshake, Handshake: body[1:]}, nil
	case XRequest:
		if len(body) < XRequestHeaderLen+minSealedLen {
			return XBody{}, fmt.Errorf("%w: sealed request of %d bytes", ErrTruncated, len(body))
		}
		x := XBody{Kind: XRequest, Ciphertext: body[XRequestHeaderLen:]}
		copy(x.SID[:], body[1:1+SIDLen])
		x.N = binary.BigEndian.Uint64(body[1+SIDLen:])
		return x, nil
	default:
		return XBody{}, fmt.Errorf("%w: x body type %#02x", ErrUnknownType, body[0])
	}
}

// EncodeHandshakeRequest returns 0x01 ‖ msg1.
func EncodeHandshakeRequest(msg1 []byte) []byte {
	out := make([]byte, 0, 1+len(msg1))
	out = append(out, XHandshake)
	return append(out, msg1...)
}

// AppendXRequestHeader appends 0x02 ‖ sid ‖ n(8, BE) to dst.
func AppendXRequestHeader(dst []byte, sid SID, n uint64) []byte {
	dst = append(dst, XRequest)
	dst = append(dst, sid[:]...)
	return binary.BigEndian.AppendUint64(dst, n)
}

// RequestAD is the associated data of a sealed request: sid ‖ 0x71.
func RequestAD(sid SID) []byte { return append(sid[:], adRequest) }

// ResponseAD is the associated data of a sealed response: sid ‖ 0x72.
func ResponseAD(sid SID) []byte { return append(sid[:], adResponse) }

// SealRequest pads content (an encoded request envelope) and returns the
// complete request body 0x02 ‖ sid ‖ n ‖ AEAD(c2h, n, sid‖0x71, frame).
func SealRequest(c2h *noise.CipherState, sid SID, n uint64, content []byte) ([]byte, error) {
	frame, err := Pad(content)
	if err != nil {
		return nil, err
	}
	out := make([]byte, 0, XRequestHeaderLen+len(frame)+noise.TagLen)
	out = AppendXRequestHeader(out, sid, n)
	return c2h.EncryptWithNonce(out, n, RequestAD(sid), frame)
}

// OpenRequest authenticates and unpads a parsed sealed request, returning
// the envelope bytes. The caller runs the replay window around it
// (Check before, Accept after success).
func OpenRequest(c2h *noise.CipherState, x XBody) ([]byte, error) {
	if x.Kind != XRequest {
		return nil, fmt.Errorf("%w: not a sealed request", ErrMalformed)
	}
	frame, err := c2h.DecryptWithNonce(nil, x.N, RequestAD(x.SID), x.Ciphertext)
	if err != nil {
		return nil, err
	}
	return Unpad(frame)
}

// SealResponse returns the response body AEAD(h2c, n, sid‖0x72, frame) for
// the request that carried n.
func SealResponse(h2c *noise.CipherState, sid SID, n uint64, content []byte) ([]byte, error) {
	frame, err := Pad(content)
	if err != nil {
		return nil, err
	}
	return h2c.EncryptWithNonce(make([]byte, 0, len(frame)+noise.TagLen), n, ResponseAD(sid), frame)
}

// OpenResponse decrypts a response body for the request (sid, n). It
// returns ErrSessionUnknown for the 0x00 body.
func OpenResponse(h2c *noise.CipherState, sid SID, n uint64, body []byte) ([]byte, error) {
	if IsSessionUnknown(body) {
		return nil, ErrSessionUnknown
	}
	if len(body) < minSealedLen {
		return nil, fmt.Errorf("%w: sealed response of %d bytes", ErrTruncated, len(body))
	}
	frame, err := h2c.DecryptWithNonce(nil, n, ResponseAD(sid), body)
	if err != nil {
		return nil, err
	}
	return Unpad(frame)
}

// SessionUnknownBody returns the one-byte "session unknown" response body.
func SessionUnknownBody() []byte { return []byte{XSessionUnknown} }

// IsSessionUnknown reports whether body is the "session unknown" reply.
// No sealed response or handshake reply can be one byte long.
func IsSessionUnknown(body []byte) bool {
	return len(body) == 1 && body[0] == XSessionUnknown
}
