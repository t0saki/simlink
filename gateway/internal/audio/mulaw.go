// Package audio converts between the module's audio and the call channel's
// codec: G.711 μ-law (pcmu, 8 kHz mono, 20 ms = 160 bytes per frame, see
// docs/transport.md 6.3) on one side, modem.Frame (160 signed 16-bit linear
// samples) on the other.
//
// The algorithm is the ITU-T G.191 software tool library's ulaw_compress /
// ulaw_expand, bit for bit, which is also what the app's SimlinkMedia MuLaw
// uses. Following G.191, the encoder looks only at the top 14 bits and
// complements negative samples, so -1 encodes as 0x7F ("negative zero") and
// 0 as 0xFF; both decode to 0.
package audio

import (
	"fmt"

	"simlink/gateway/internal/modem"
)

const (
	// FrameBytes is one 20 ms pcmu frame.
	FrameBytes = len(modem.Frame{})
	// Silence is the μ-law code for zero; the app sends it while muted.
	Silence byte = 0xFF
)

// The tables are computed once from the reference functions below and never
// written afterwards: 64 KiB for encoding (one byte per 16-bit input), 512
// bytes for decoding. A lookup per sample keeps the per-frame cost trivial
// on the small machines the gateway runs on.
var (
	encodeTable = func() *[1 << 16]byte {
		var t [1 << 16]byte
		for i := range t {
			t[i] = referenceEncode(int16(uint16(i)))
		}
		return &t
	}()
	decodeTable = func() *[256]int16 {
		var t [256]int16
		for i := range t {
			t[i] = referenceDecode(byte(i))
		}
		return &t
	}()
)

// Encode compresses one linear sample.
func Encode(sample int16) byte { return encodeTable[uint16(sample)] }

// Decode expands one μ-law code.
func Decode(code byte) int16 { return decodeTable[code] }

// EncodeFrame appends the 160-byte pcmu payload of f to dst.
func EncodeFrame(dst []byte, f *modem.Frame) []byte {
	for _, s := range f {
		dst = append(dst, encodeTable[uint16(s)])
	}
	return dst
}

// DecodeFrame expands a pcmu payload into a frame. The channel carries
// exactly one 20 ms frame per message, so any other length is an error.
func DecodeFrame(payload []byte) (modem.Frame, error) {
	var f modem.Frame
	if len(payload) != FrameBytes {
		return f, fmt.Errorf("audio: pcmu frame of %d bytes, want %d", len(payload), FrameBytes)
	}
	for i, c := range payload {
		f[i] = decodeTable[c]
	}
	return f, nil
}

// referenceEncode is G.191 ulaw_compress.
func referenceEncode(sample int16) byte {
	x := int32(sample)
	// One's complement for negatives: -1 and 0 land in the same
	// quantisation interval and differ only in the sign bit.
	var mag int32
	if x < 0 {
		mag = (^x) >> 2
	} else {
		mag = x >> 2
	}
	mag += 33 // the μ-law bias, in 14-bit units
	if mag > 0x1FFF {
		mag = 0x1FFF
	}
	seg := int32(1)
	for i := mag >> 6; i != 0; i >>= 1 {
		seg++
	}
	high := 0x08 - seg
	low := 0x0F - ((mag >> seg) & 0x0F)
	out := high<<4 | low
	if x >= 0 {
		out |= 0x80
	}
	return byte(out)
}

// referenceDecode is G.191 ulaw_expand.
func referenceDecode(code byte) int16 {
	sign := int32(1)
	if code < 0x80 {
		sign = -1
	}
	inv := ^int32(code)
	exp := (inv >> 4) & 0x07
	mant := inv & 0x0F
	step := int32(4) << (exp + 1)
	mag := (int32(0x80) << exp) + step*mant + step/2 - 4*33
	return int16(sign * mag)
}
