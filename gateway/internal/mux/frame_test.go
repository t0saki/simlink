package mux

import (
	"bytes"
	"errors"
	"testing"
)

func TestFrameRoundTrip(t *testing.T) {
	frames := []Frame{
		{Type: FrameOpen, Stream: 1, Payload: EncodeOpen(KindUnary, "192.0.2.1")},
		{Type: FrameOpen, Stream: 0xFFFFFFFF, Payload: EncodeOpen(KindCall, "2001:db8::1")},
		{Type: FrameOpen, Stream: 7, Payload: EncodeOpen(KindEvents, "")},
		{Type: FrameData, Stream: 2, Payload: []byte("opaque")},
		{Type: FrameData, Stream: 2, Payload: nil},
		{Type: FrameClose, Stream: 3, Payload: EncodeClose(1000)},
		{Type: FrameClose, Stream: 3, Payload: EncodeClose(0)},
		{Type: FramePing, Payload: []byte{1, 2, 3, 4, 5, 6, 7, 8}},
		{Type: FramePong, Payload: []byte{8, 7, 6, 5, 4, 3, 2, 1}},
	}
	for _, f := range frames {
		wire := EncodeFrame(f)
		if len(wire) != HeaderLen+len(f.Payload) {
			t.Fatalf("%v: wire length %d", f.Type, len(wire))
		}
		got, err := ParseFrame(wire)
		if err != nil {
			t.Fatalf("%v: %v", f.Type, err)
		}
		if got.Type != f.Type || got.Stream != f.Stream || !bytes.Equal(got.Payload, f.Payload) {
			t.Errorf("round trip %+v -> %+v", f, got)
		}
	}
}

func TestFrameWireLayout(t *testing.T) {
	// type(1) ‖ stream_id(4, big-endian) ‖ payload, exactly.
	got := EncodeFrame(Frame{Type: FrameOpen, Stream: 0x01020304, Payload: EncodeOpen(KindCall, "198.51.100.7")})
	want := append([]byte{0x01, 0x01, 0x02, 0x03, 0x04, 0x03}, "198.51.100.7"...)
	if !bytes.Equal(got, want) {
		t.Fatalf("got % x\nwant % x", got, want)
	}
	if got := EncodeClose(4503); !bytes.Equal(got, []byte{0x11, 0x97}) {
		t.Errorf("close payload % x", got)
	}
}

func TestParseFrameRejects(t *testing.T) {
	cases := []struct {
		name string
		b    []byte
	}{
		{"short", []byte{0x02, 0, 0, 0}},
		{"unknown type", []byte{0x06, 0, 0, 0, 1}},
		{"type zero", []byte{0x00, 0, 0, 0, 1}},
		{"open on stream 0", []byte{0x01, 0, 0, 0, 0, 1}},
		{"open without kind", []byte{0x01, 0, 0, 0, 1}},
		{"open bad kind", []byte{0x01, 0, 0, 0, 1, 4}},
		{"open kind 0", []byte{0x01, 0, 0, 0, 1, 0}},
		{"open bad utf8", []byte{0x01, 0, 0, 0, 1, 1, 0xff, 0xfe}},
		{"open long ip", append([]byte{0x01, 0, 0, 0, 1, 1}, bytes.Repeat([]byte("a"), MaxRemoteIPLen+1)...)},
		{"data on stream 0", []byte{0x02, 0, 0, 0, 0, 'x'}},
		{"close on stream 0", []byte{0x03, 0, 0, 0, 0}},
		{"close 1 byte", []byte{0x03, 0, 0, 0, 1, 1}},
		{"close 3 bytes", []byte{0x03, 0, 0, 0, 1, 1, 2, 3}},
		{"ping on stream", append([]byte{0x04, 0, 0, 0, 1}, make([]byte, 8)...)},
		{"ping short", append([]byte{0x04, 0, 0, 0, 0}, make([]byte, 7)...)},
		{"pong long", append([]byte{0x05, 0, 0, 0, 0}, make([]byte, 9)...)},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if _, err := ParseFrame(c.b); !errors.Is(err, ErrProtocol) {
				t.Fatalf("got %v, want ErrProtocol", err)
			}
		})
	}
}

func TestKindNames(t *testing.T) {
	for k, want := range map[Kind]string{KindUnary: "x", KindEvents: "e", KindCall: "c"} {
		if k.String() != want || !k.Valid() {
			t.Errorf("%d: %q", k, k.String())
		}
	}
	if Kind(4).Valid() || Kind(0).Valid() {
		t.Error("invalid kinds accepted")
	}
}

func FuzzParseFrame(f *testing.F) {
	f.Add(EncodeFrame(Frame{Type: FrameOpen, Stream: 1, Payload: EncodeOpen(KindUnary, "192.0.2.1")}))
	f.Add(EncodeFrame(Frame{Type: FramePing, Payload: make([]byte, 8)}))
	f.Add([]byte{0x03, 0, 0, 0, 1, 0x03, 0xe8})
	f.Fuzz(func(t *testing.T, b []byte) {
		fr, err := ParseFrame(b)
		if err != nil {
			return
		}
		if !bytes.Equal(EncodeFrame(fr), b) {
			t.Fatalf("re-encoding differs")
		}
	})
}
