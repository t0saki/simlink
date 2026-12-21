// Package seal holds the pure wire codecs of docs/transport.md that sit on
// top of Noise: sealed-frame padding (4.3), the "x" request/response bodies
// and envelope (4.4), "e" stream chunks (5.2) and "c" channel messages (6.1).
//
// Nothing here owns sockets, sessions or clocks. Decoders treat every input
// as hostile: they return errors (wrapping the sentinels below) and never
// panic, and the returned slices alias the input unless documented otherwise.
package seal

import (
	"encoding/binary"
	"errors"
	"fmt"
)

// Sentinel errors; decoders wrap them with detail.
var (
	// ErrTruncated means the input ended before a declared length.
	ErrTruncated = errors.New("seal: truncated input")
	// ErrTooLarge means a length exceeds a protocol or sanity limit.
	ErrTooLarge = errors.New("seal: input too large")
	// ErrMalformed means the input is structurally invalid.
	ErrMalformed = errors.New("seal: malformed input")
	// ErrUnknownType means a leading type byte is not defined by v1.
	ErrUnknownType = errors.New("seal: unknown message type")
)

const (
	// FrameHeaderLen is the 4-byte big-endian content length in front of
	// the content of a sealed frame.
	FrameHeaderLen = 4
	// bucketStep is both the largest fixed bucket and the step above it.
	bucketStep = 65536
	// MaxPaddedLen caps a padded frame. The protocol allows any multiple of
	// 64 KiB; the cap keeps a buggy or hostile length from turning into a
	// huge allocation. The edge already limits request bodies to 1 MiB.
	MaxPaddedLen = 64 << 20
	// MaxContentLen is the largest content Pad accepts.
	MaxContentLen = MaxPaddedLen - FrameHeaderLen
)

// PaddedLen returns the padded plaintext size for content of contentLen
// bytes: the smallest bucket >= 4+contentLen, or the next multiple of 64 KiB
// beyond the largest bucket.
func PaddedLen(contentLen int) (int, error) {
	if contentLen < 0 || contentLen > MaxContentLen {
		return 0, fmt.Errorf("%w: content of %d bytes", ErrTooLarge, contentLen)
	}
	need := FrameHeaderLen + contentLen
	// The fixed padded sizes of docs/transport.md 4.3.
	for _, b := range [...]int{256, 1024, 4096, 16384, bucketStep} {
		if need <= b {
			return b, nil
		}
	}
	return (need + bucketStep - 1) / bucketStep * bucketStep, nil
}

// Pad returns len(4, BE) ‖ content ‖ zeros, sized by PaddedLen.
func Pad(content []byte) ([]byte, error) {
	return AppendPad(nil, content)
}

// AppendPad appends the padded frame for content to dst.
func AppendPad(dst, content []byte) ([]byte, error) {
	size, err := PaddedLen(len(content))
	if err != nil {
		return nil, err
	}
	start := len(dst)
	dst = append(dst, make([]byte, size)...)
	frame := dst[start:]
	binary.BigEndian.PutUint32(frame, uint32(len(content)))
	copy(frame[FrameHeaderLen:], content)
	return dst, nil
}

// Unpad returns the content of a padded frame (aliasing frame).
//
// It requires the declared length to fit and every padding byte to be zero.
// It does not insist on the exact bucket size: the frame has already been
// authenticated by AEAD, and accepting larger padding leaves room for a
// future sender that pads more aggressively.
func Unpad(frame []byte) ([]byte, error) {
	if len(frame) < FrameHeaderLen {
		return nil, fmt.Errorf("%w: frame of %d bytes has no length", ErrTruncated, len(frame))
	}
	n := binary.BigEndian.Uint32(frame)
	body := frame[FrameHeaderLen:]
	if uint64(n) > uint64(len(body)) {
		return nil, fmt.Errorf("%w: frame declares %d content bytes, has %d", ErrTruncated, n, len(body))
	}
	for _, b := range body[n:] {
		if b != 0 {
			return nil, fmt.Errorf("%w: non-zero padding", ErrMalformed)
		}
	}
	return body[:n:n], nil
}
