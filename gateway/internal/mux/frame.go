// Package mux is the home <-> edge framing of docs/transport.md section 3:
// one WebSocket carries many streams, each WebSocket binary message being
// one frame type(1) ‖ stream_id(4, BE) ‖ payload.
//
// The edge opens streams (one per phone request, event stream or call
// channel) and allocates their ids; home accepts them. Both sides ping
// every 20 seconds and declare the connection dead after 45 seconds
// without any frame. The payload bytes are opaque here: they are Noise
// ciphertext produced and consumed by the two ends.
package mux

import (
	"encoding/binary"
	"errors"
	"fmt"
	"unicode/utf8"
)

// FrameType is the first byte of a frame.
type FrameType byte

// Frame types (docs/transport.md section 3).
const (
	FrameOpen  FrameType = 0x01 // edge -> home: kind(1) ‖ remote_ip
	FrameData  FrameType = 0x02 // both ways: opaque bytes
	FrameClose FrameType = 0x03 // both ways: code(2), optional
	FramePing  FrameType = 0x04 // both ways: 8 bytes
	FramePong  FrameType = 0x05 // both ways: the ping's 8 bytes
)

func (t FrameType) String() string {
	switch t {
	case FrameOpen:
		return "OPEN"
	case FrameData:
		return "DATA"
	case FrameClose:
		return "CLOSE"
	case FramePing:
		return "PING"
	case FramePong:
		return "PONG"
	default:
		return fmt.Sprintf("FrameType(%#02x)", byte(t))
	}
}

// Kind says which phone entry a stream belongs to (the OPEN kind byte).
type Kind byte

// Stream kinds.
const (
	KindUnary  Kind = 1 // {root}/x: one request body, one response body
	KindEvents Kind = 2 // {root}/e: handshake, then a stream of chunks
	KindCall   Kind = 3 // {root}/c: one DATA per WebSocket message
)

// String returns the entry name: "x", "e" or "c".
func (k Kind) String() string {
	switch k {
	case KindUnary:
		return "x"
	case KindEvents:
		return "e"
	case KindCall:
		return "c"
	default:
		return fmt.Sprintf("Kind(%d)", byte(k))
	}
}

// Valid reports whether k is one of the three defined kinds.
func (k Kind) Valid() bool { return k >= KindUnary && k <= KindCall }

const (
	// HeaderLen is type(1) ‖ stream_id(4).
	HeaderLen = 5
	// PingLen is the fixed PING/PONG payload size.
	PingLen = 8
	// MaxRemoteIPLen bounds the address text in OPEN. An IPv6 address with
	// a zone fits easily; anything longer is a protocol error.
	MaxRemoteIPLen = 255
)

// ErrProtocol marks a malformed frame. A peer that sends one is broken or
// hostile and the whole connection is dropped.
var ErrProtocol = errors.New("mux: protocol error")

// Frame is one decoded frame. Payload aliases the decoded message.
type Frame struct {
	Type    FrameType
	Stream  uint32
	Payload []byte
}

// AppendFrame appends the wire form of f to dst.
func AppendFrame(dst []byte, f Frame) []byte {
	dst = append(dst, byte(f.Type))
	dst = binary.BigEndian.AppendUint32(dst, f.Stream)
	return append(dst, f.Payload...)
}

// EncodeFrame returns the wire form of f in a new slice.
func EncodeFrame(f Frame) []byte {
	return AppendFrame(make([]byte, 0, HeaderLen+len(f.Payload)), f)
}

// ParseFrame decodes and validates one frame. Connection-level frames
// (PING, PONG) must use stream 0 and stream frames must not; payload sizes
// are checked per type, and an OPEN payload is checked with ParseOpen.
func ParseFrame(b []byte) (Frame, error) {
	if len(b) < HeaderLen {
		return Frame{}, fmt.Errorf("%w: frame of %d bytes", ErrProtocol, len(b))
	}
	f := Frame{Type: FrameType(b[0]), Stream: binary.BigEndian.Uint32(b[1:HeaderLen]), Payload: b[HeaderLen:]}
	switch f.Type {
	case FrameOpen:
		if f.Stream == 0 {
			return Frame{}, fmt.Errorf("%w: OPEN on stream 0", ErrProtocol)
		}
		if _, _, err := ParseOpen(f.Payload); err != nil {
			return Frame{}, err
		}
	case FrameData:
		if f.Stream == 0 {
			return Frame{}, fmt.Errorf("%w: DATA on stream 0", ErrProtocol)
		}
	case FrameClose:
		if f.Stream == 0 {
			return Frame{}, fmt.Errorf("%w: CLOSE on stream 0", ErrProtocol)
		}
		if _, err := ParseClose(f.Payload); err != nil {
			return Frame{}, err
		}
	case FramePing, FramePong:
		if f.Stream != 0 {
			return Frame{}, fmt.Errorf("%w: %v on stream %d", ErrProtocol, f.Type, f.Stream)
		}
		if len(f.Payload) != PingLen {
			return Frame{}, fmt.Errorf("%w: %v payload of %d bytes", ErrProtocol, f.Type, len(f.Payload))
		}
	default:
		return Frame{}, fmt.Errorf("%w: unknown frame type %#02x", ErrProtocol, b[0])
	}
	return f, nil
}

// EncodeOpen returns the OPEN payload kind(1) ‖ remote_ip.
func EncodeOpen(kind Kind, remoteIP string) []byte {
	out := make([]byte, 0, 1+len(remoteIP))
	out = append(out, byte(kind))
	return append(out, remoteIP...)
}

// ParseOpen decodes an OPEN payload. The address may be empty (the edge
// could not tell) but must be valid UTF-8 and short.
func ParseOpen(p []byte) (Kind, string, error) {
	if len(p) < 1 {
		return 0, "", fmt.Errorf("%w: empty OPEN payload", ErrProtocol)
	}
	k := Kind(p[0])
	if !k.Valid() {
		return 0, "", fmt.Errorf("%w: unknown stream kind %d", ErrProtocol, p[0])
	}
	ip := p[1:]
	if len(ip) > MaxRemoteIPLen || !utf8.Valid(ip) {
		return 0, "", fmt.Errorf("%w: bad remote address in OPEN", ErrProtocol)
	}
	return k, string(ip), nil
}

// EncodeClose returns the CLOSE payload: empty for code 0, else code(2, BE).
func EncodeClose(code uint16) []byte {
	if code == 0 {
		return nil
	}
	return binary.BigEndian.AppendUint16(nil, code)
}

// ParseClose decodes a CLOSE payload; an empty payload is code 0 ("none").
func ParseClose(p []byte) (uint16, error) {
	switch len(p) {
	case 0:
		return 0, nil
	case 2:
		return binary.BigEndian.Uint16(p), nil
	default:
		return 0, fmt.Errorf("%w: CLOSE payload of %d bytes", ErrProtocol, len(p))
	}
}
