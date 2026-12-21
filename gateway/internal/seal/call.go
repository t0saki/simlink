package seal

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
)

// "c" channel plaintext types (docs/transport.md 6.1). The same bytes are
// sent unencrypted in plaintext mode (6.6).
const (
	// CallControl is followed by a padded sealed frame whose content is one
	// JSON object.
	CallControl byte = 0x01
	// CallAudio is followed by seq(4, BE) and one unpadded encoded frame.
	CallAudio byte = 0x02
)

// AudioHeaderLen is type(1) ‖ seq(4).
const AudioHeaderLen = 1 + 4

// CallMessage is one decoded "c" channel plaintext.
type CallMessage struct {
	Type byte // CallControl or CallAudio

	// Control is the JSON object of a control message (aliases the input).
	Control []byte

	// Seq and Audio are set for audio messages; Audio aliases the input.
	Seq   uint32
	Audio []byte
}

// EncodeControl returns 0x01 ‖ Pad(json). The type byte sits outside the
// padded frame, so a control plaintext is one byte longer than its bucket
// (e.g. 257 bytes for a short message).
func EncodeControl(jsonObject []byte) ([]byte, error) {
	if !isJSONObject(jsonObject) {
		return nil, fmt.Errorf("%w: control content must be a JSON object", ErrMalformed)
	}
	return AppendPad([]byte{CallControl}, jsonObject)
}

// MarshalControl JSON-encodes v and wraps it with EncodeControl.
func MarshalControl(v any) ([]byte, error) {
	b, err := json.Marshal(v)
	if err != nil {
		return nil, fmt.Errorf("seal: encoding control message: %w", err)
	}
	return EncodeControl(b)
}

// EncodeAudio returns 0x02 ‖ seq ‖ payload (no padding, see 6.3).
func EncodeAudio(seq uint32, payload []byte) []byte {
	out := make([]byte, AudioHeaderLen, AudioHeaderLen+len(payload))
	out[0] = CallAudio
	binary.BigEndian.PutUint32(out[1:], seq)
	return append(out, payload...)
}

// DecodeCallMessage parses one "c" plaintext. Slices alias b.
func DecodeCallMessage(b []byte) (CallMessage, error) {
	if len(b) == 0 {
		return CallMessage{}, fmt.Errorf("%w: empty call message", ErrTruncated)
	}
	switch b[0] {
	case CallControl:
		content, err := Unpad(b[1:])
		if err != nil {
			return CallMessage{}, err
		}
		if !isJSONObject(content) {
			return CallMessage{}, fmt.Errorf("%w: control content is not a JSON object", ErrMalformed)
		}
		return CallMessage{Type: CallControl, Control: content}, nil
	case CallAudio:
		if len(b) < AudioHeaderLen {
			return CallMessage{}, fmt.Errorf("%w: audio message of %d bytes", ErrTruncated, len(b))
		}
		return CallMessage{
			Type:  CallAudio,
			Seq:   binary.BigEndian.Uint32(b[1:]),
			Audio: b[AudioHeaderLen:],
		}, nil
	default:
		return CallMessage{}, fmt.Errorf("%w: call message type %#02x", ErrUnknownType, b[0])
	}
}

func isJSONObject(b []byte) bool {
	t := bytes.TrimSpace(b)
	return len(t) > 0 && t[0] == '{' && json.Valid(t)
}
