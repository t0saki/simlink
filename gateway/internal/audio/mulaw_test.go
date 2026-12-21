package audio

import (
	"bytes"
	"math"
	"testing"

	"simlink/gateway/internal/modem"
)

// Decoder output for selected codes, from the G.711 μ-law decoding table
// (ITU-T G.711 Table 2a; identical to G.191 ulaw_expand). The same pairs
// are asserted by the app's MuLawTests, so both ends agree on the codec.
func TestDecodeReferencePairs(t *testing.T) {
	tests := []struct {
		code byte
		want int16
	}{
		{0x00, -32124}, {0x01, -31100}, {0x02, -30076}, {0x0F, -16764},
		{0x10, -15996}, {0x11, -15484}, {0x1F, -8316},
		{0x20, -7932}, {0x30, -3900}, {0x40, -1884}, {0x50, -876}, {0x60, -372},
		{0x70, -120}, {0x71, -112}, {0x7D, -16}, {0x7E, -8}, {0x7F, 0},
		{0x80, 32124}, {0x81, 31100}, {0x8F, 16764}, {0x90, 15996},
		{0xA0, 7932}, {0xB0, 3900}, {0xC0, 1884}, {0xD0, 876}, {0xE0, 372},
		{0xF0, 120}, {0xFD, 16}, {0xFE, 8}, {0xFF, 0},
	}
	for _, tt := range tests {
		if got := Decode(tt.code); got != tt.want {
			t.Errorf("Decode(%#02x) = %d, want %d", tt.code, got, tt.want)
		}
	}
}

// Encoder output for selected samples (G.191 ulaw_compress), including the
// edges: clipping at full scale and the negative-zero rule for -1.
func TestEncodeReferencePairs(t *testing.T) {
	tests := []struct {
		sample int16
		want   byte
	}{
		{0, 0xFF}, {-1, 0x7F}, {1, 0xFF}, {3, 0xFF}, {4, 0xFE}, {8, 0xFE}, {-8, 0x7E},
		{100, 0xF2}, {-100, 0x73}, {1000, 0xCE}, {-1000, 0x4E},
		{32767, 0x80}, {-32768, 0x00}, {32124, 0x80}, {-32124, 0x00},
		{8031, 0xA0}, {-8032, 0x20},
	}
	for _, tt := range tests {
		if got := Encode(tt.sample); got != tt.want {
			t.Errorf("Encode(%d) = %#02x, want %#02x", tt.sample, got, tt.want)
		}
	}
}

// classicDecode is the widely used Sun Microsystems g711.c ulaw2linear, an
// implementation independent of G.191's; both must agree on every code.
func classicDecode(u byte) int16 {
	const bias = 0x84
	u = ^u
	t := (int32(u&0x0F) << 3) + bias
	t <<= (u & 0x70) >> 4
	if u&0x80 != 0 {
		return int16(bias - t)
	}
	return int16(t - bias)
}

func TestDecodeMatchesClassicImplementation(t *testing.T) {
	for c := 0; c < 256; c++ {
		if got, want := Decode(byte(c)), classicDecode(byte(c)); got != want {
			t.Errorf("Decode(%#02x) = %d, classic g711.c gives %d", c, got, want)
		}
	}
}

func TestEveryCodeRoundTrips(t *testing.T) {
	for c := 0; c < 256; c++ {
		want := byte(c)
		if want == 0x7F {
			want = 0xFF // negative zero decodes to 0, which encodes as 0xFF
		}
		if got := Encode(Decode(byte(c))); got != want {
			t.Errorf("Encode(Decode(%#02x)) = %#02x, want %#02x", c, got, want)
		}
	}
}

// Every 16-bit input must land within half a quantisation step of its
// decoded value (except where full scale clips), keep its sign, and the
// mapping must be monotonic.
func TestEncodeErrorBoundedAndMonotonic(t *testing.T) {
	prev := Decode(Encode(math.MinInt16))
	for x := math.MinInt16; x <= math.MaxInt16; x++ {
		y := Decode(Encode(int16(x)))
		if y < prev {
			t.Fatalf("not monotonic at %d: %d after %d", x, y, prev)
		}
		prev = y
		if abs(x) > 32124 {
			continue // clipped to the largest magnitude
		}
		code := Encode(int16(x))
		exp := int((^code >> 4) & 0x07)
		step := 8 << exp
		if err := abs(x - int(y)); err > step/2+1 {
			t.Fatalf("Encode(%d) → %#02x → %d: error %d exceeds half step %d", x, code, y, err, step/2)
		}
		if abs(x) >= 8 && (y < 0) != (x < 0) {
			t.Fatalf("sign lost: %d → %d", x, y)
		}
	}
}

func TestTablesMatchReference(t *testing.T) {
	for x := math.MinInt16; x <= math.MaxInt16; x++ {
		if Encode(int16(x)) != referenceEncode(int16(x)) {
			t.Fatalf("encode table differs at %d", x)
		}
	}
}

func TestFrames(t *testing.T) {
	var f modem.Frame
	for i := range f {
		f[i] = int16(8000 * math.Sin(2*math.Pi*440*float64(i)/8000))
	}
	payload := EncodeFrame([]byte{0xAA}, &f)
	if len(payload) != 1+FrameBytes || payload[0] != 0xAA {
		t.Fatalf("EncodeFrame must append 160 bytes, got %d", len(payload))
	}
	back, err := DecodeFrame(payload[1:])
	if err != nil {
		t.Fatal(err)
	}
	again := EncodeFrame(nil, &back)
	if !bytes.Equal(again, payload[1:]) {
		t.Error("decode then encode of a frame must reproduce the payload")
	}

	silence := bytes.Repeat([]byte{Silence}, FrameBytes)
	z, err := DecodeFrame(silence)
	if err != nil || z != (modem.Frame{}) {
		t.Errorf("silence must decode to zeros, got err %v", err)
	}

	for _, n := range []int{0, 159, 161, 320} {
		if _, err := DecodeFrame(make([]byte, n)); err == nil {
			t.Errorf("DecodeFrame accepted %d bytes", n)
		}
	}
}

func BenchmarkEncodeFrame(b *testing.B) {
	var f modem.Frame
	buf := make([]byte, 0, FrameBytes)
	for b.Loop() {
		buf = EncodeFrame(buf[:0], &f)
	}
}

func abs(x int) int {
	if x < 0 {
		return -x
	}
	return x
}
