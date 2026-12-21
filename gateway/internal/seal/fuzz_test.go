package seal

import (
	"bytes"
	"errors"
	"io"
	"testing"
)

// The fuzz targets assert the decoder contract: no panics, and anything
// accepted re-encodes to an equivalent value.

func FuzzUnpad(f *testing.F) {
	for _, s := range [][]byte{nil, {0, 0, 0, 0}, {0, 0, 0, 2, 'h', 'i', 0}, {0xff, 0xff, 0xff, 0xff, 1}} {
		f.Add(s)
	}
	f.Fuzz(func(t *testing.T, frame []byte) {
		content, err := Unpad(frame)
		if err != nil {
			return
		}
		if len(content)+FrameHeaderLen > len(frame) {
			t.Fatal("content longer than frame")
		}
		if len(content) <= MaxContentLen {
			padded, err := Pad(content)
			if err != nil {
				t.Fatal(err)
			}
			if again, err := Unpad(padded); err != nil || !bytes.Equal(again, content) {
				t.Fatal("re-pad round trip failed")
			}
		}
	})
}

func FuzzParseXRequest(f *testing.F) {
	sid, _ := ParseSID("0011223344556677")
	f.Add(EncodeHandshakeRequest(make([]byte, 96)))
	f.Add(append(AppendXRequestHeader(nil, sid, 9), make([]byte, minSealedLen)...))
	f.Add([]byte{0})
	f.Add([]byte{2, 1})
	f.Fuzz(func(t *testing.T, body []byte) {
		x, err := ParseXRequest(body)
		if err != nil {
			return
		}
		var re []byte
		switch x.Kind {
		case XHandshake:
			re = EncodeHandshakeRequest(x.Handshake)
		case XRequest:
			re = append(AppendXRequestHeader(nil, x.SID, x.N), x.Ciphertext...)
		default:
			t.Fatalf("accepted kind %d", x.Kind)
		}
		if !bytes.Equal(re, body) {
			t.Fatal("re-encoding differs")
		}
	})
}

func FuzzDecodeEnvelope(f *testing.F) {
	req, _ := EncodeRequestEnvelope(RequestHeader{Method: "POST", Path: "/v1/pair", Header: map[string]string{"a": "b"}}, []byte("body"))
	resp, _ := EncodeResponseEnvelope(ResponseHeader{Status: 200}, []byte("{}"))
	f.Add(req)
	f.Add(resp)
	f.Add([]byte{0, 2, '{', '}'})
	f.Add([]byte{0xff, 0xff})
	f.Fuzz(func(t *testing.T, b []byte) {
		if h, body, err := DecodeRequestEnvelope(b); err == nil {
			re, err := EncodeRequestEnvelope(h, body)
			if err != nil {
				// Re-encoding may only fail if the header grew past the
				// 2-byte limit (JSON escaping of odd input).
				if !errors.Is(err, ErrTooLarge) {
					t.Fatalf("re-encode request: %v", err)
				}
				return
			}
			h2, body2, err := DecodeRequestEnvelope(re)
			if err != nil || h2.Method != h.Method || h2.Path != h.Path || !bytes.Equal(body2, body) || len(h2.Header) != len(h.Header) {
				t.Fatalf("request round trip: %v", err)
			}
		}
		if h, body, err := DecodeResponseEnvelope(b); err == nil {
			re, err := EncodeResponseEnvelope(h, body)
			if err != nil {
				if !errors.Is(err, ErrTooLarge) {
					t.Fatalf("re-encode response: %v", err)
				}
				return
			}
			h2, body2, err := DecodeResponseEnvelope(re)
			if err != nil || h2.Status != h.Status || !bytes.Equal(body2, body) || len(h2.Header) != len(h.Header) {
				t.Fatalf("response round trip: %v", err)
			}
		}
	})
}

func FuzzDecodeCallMessage(f *testing.F) {
	ctl, _ := EncodeControl([]byte(`{"t":"answer"}`))
	f.Add(ctl)
	f.Add(EncodeAudio(5, []byte{0xff, 0xff}))
	f.Add([]byte{1, 0, 0, 0, 2, '{', '}'})
	f.Fuzz(func(t *testing.T, b []byte) {
		m, err := DecodeCallMessage(b)
		if err != nil {
			return
		}
		switch m.Type {
		case CallControl:
			if _, err := EncodeControl(m.Control); err != nil {
				t.Fatalf("accepted control does not re-encode: %v", err)
			}
		case CallAudio:
			if !bytes.Equal(EncodeAudio(m.Seq, m.Audio), b) {
				t.Fatal("audio round trip")
			}
		default:
			t.Fatalf("accepted type %d", m.Type)
		}
	})
}

func FuzzChunkReader(f *testing.F) {
	f.Add([]byte{0, 0, 0, 1, 'a', 0, 0, 0, 0})
	f.Add([]byte{0, 0, 0, 9, 1})
	f.Add([]byte{0x7f, 0xff, 0xff, 0xff})
	f.Fuzz(func(t *testing.T, stream []byte) {
		r := NewChunkReader(bytes.NewReader(stream), 1024)
		var out []byte
		for {
			c, err := r.ReadChunk()
			if err != nil {
				if err == io.EOF && len(out) != len(stream) {
					t.Fatal("clean EOF before the end of the stream")
				}
				return
			}
			if len(c) > 1024 {
				t.Fatal("chunk over limit")
			}
			out, _ = AppendChunk(out, c)
			if !bytes.Equal(out, stream[:len(out)]) {
				t.Fatal("chunks do not reassemble the stream")
			}
		}
	})
}
