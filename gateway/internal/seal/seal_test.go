package seal

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"strings"
	"testing"

	"simlink/gateway/internal/noise"
)

func TestPaddedLen(t *testing.T) {
	tests := []struct {
		content, want int
	}{
		{0, 256}, {1, 256}, {251, 256}, {252, 256}, {253, 1024},
		{1020, 1024}, {1021, 4096}, {4092, 4096}, {4093, 16384},
		{16380, 16384}, {16381, 65536}, {65532, 65536}, {65533, 131072},
		{70000, 131072}, {131068, 131072}, {131069, 196608},
		{MaxContentLen, MaxPaddedLen},
	}
	for _, tc := range tests {
		got, err := PaddedLen(tc.content)
		if err != nil || got != tc.want {
			t.Errorf("PaddedLen(%d) = %d, %v; want %d", tc.content, got, err, tc.want)
		}
	}
	for _, bad := range []int{-1, MaxContentLen + 1} {
		if _, err := PaddedLen(bad); !errors.Is(err, ErrTooLarge) {
			t.Errorf("PaddedLen(%d) err = %v", bad, err)
		}
	}
}

func TestPadRoundTrip(t *testing.T) {
	for _, n := range []int{0, 1, 251, 252, 253, 1020, 1021, 5000, 70000} {
		content := bytes.Repeat([]byte{0xab}, n)
		frame, err := Pad(content)
		if err != nil {
			t.Fatal(err)
		}
		want, _ := PaddedLen(n)
		if len(frame) != want {
			t.Fatalf("len(Pad(%d)) = %d, want %d", n, len(frame), want)
		}
		if binary.BigEndian.Uint32(frame) != uint32(n) {
			t.Fatalf("length prefix wrong for %d", n)
		}
		if !bytes.Equal(frame[4+n:], make([]byte, want-4-n)) {
			t.Fatalf("padding not zero for %d", n)
		}
		got, err := Unpad(frame)
		if err != nil || !bytes.Equal(got, content) {
			t.Fatalf("Unpad(Pad(%d)): %v", n, err)
		}
		// The result must not let appends overwrite the padding.
		if cap(got) != len(got) {
			t.Fatal("Unpad result has spare capacity")
		}
	}
	// AppendPad keeps the prefix.
	out, err := AppendPad([]byte{9}, []byte("x"))
	if err != nil || out[0] != 9 || len(out) != 257 {
		t.Fatalf("AppendPad: %v len %d", err, len(out))
	}
}

func TestUnpadErrors(t *testing.T) {
	good, _ := Pad([]byte("hello"))
	nonZero := bytes.Clone(good)
	nonZero[len(nonZero)-1] = 1
	tooLong := bytes.Clone(good)
	binary.BigEndian.PutUint32(tooLong, 253)
	huge := bytes.Clone(good)
	binary.BigEndian.PutUint32(huge, 0xFFFFFFFF)
	tests := []struct {
		name  string
		frame []byte
		want  error
	}{
		{"empty", nil, ErrTruncated},
		{"3 bytes", []byte{0, 0, 0}, ErrTruncated},
		{"length beyond frame", tooLong, ErrTruncated},
		{"max length", huge, ErrTruncated},
		{"non-zero padding", nonZero, ErrMalformed},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := Unpad(tc.frame); !errors.Is(err, tc.want) {
				t.Fatalf("err = %v, want %v", err, tc.want)
			}
		})
	}
	// Exactly-full frames without padding are accepted (lenient sizing).
	if got, err := Unpad([]byte{0, 0, 0, 2, 'h', 'i'}); err != nil || string(got) != "hi" {
		t.Fatalf("unpadded frame: %q %v", got, err)
	}
}

func TestSID(t *testing.T) {
	sid, err := ParseSID("0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	if sid.String() != "0123456789abcdef" {
		t.Fatal(sid.String())
	}
	if up, err := ParseSID("0123456789ABCDEF"); err != nil || up != sid {
		t.Fatal("uppercase sid not accepted")
	}
	for _, bad := range []string{"", "0123", "0123456789abcdeg", "0123456789abcdef00"} {
		if _, err := ParseSID(bad); !errors.Is(err, ErrMalformed) {
			t.Errorf("ParseSID(%q) err = %v", bad, err)
		}
	}
	a, _ := NewSID()
	b, _ := NewSID()
	if a == b {
		t.Fatal("NewSID repeated")
	}
}

func TestSessionInfo(t *testing.T) {
	sid, _ := ParseSID("0123456789abcdef")
	b, err := EncodeSessionInfo(SessionInfo{SID: sid, TTL: 43200})
	if err != nil {
		t.Fatal(err)
	}
	if string(b) != `{"sid":"0123456789abcdef","ttl":43200}` {
		t.Fatalf("encoded %s", b)
	}
	got, err := ParseSessionInfo(b)
	if err != nil || got.SID != sid || got.TTL != 43200 {
		t.Fatalf("parse: %+v %v", got, err)
	}
	if _, err := EncodeSessionInfo(SessionInfo{SID: sid}); err == nil {
		t.Fatal("zero ttl encoded")
	}
	for _, bad := range []string{``, `null`, `{}`, `{"sid":"0123456789abcdef"}`, `{"sid":"xyz","ttl":1}`, `{"ttl":5}`, `{"sid":"0123456789abcdef","ttl":-1}`, `[]`} {
		if _, err := ParseSessionInfo([]byte(bad)); !errors.Is(err, ErrMalformed) {
			t.Errorf("ParseSessionInfo(%q) err = %v", bad, err)
		}
	}
}

func TestParseXRequest(t *testing.T) {
	sid, _ := ParseSID("0011223344556677")
	ct := bytes.Repeat([]byte{0xcc}, minSealedLen)
	req := append(AppendXRequestHeader(nil, sid, 0x0102030405060708), ct...)

	x, err := ParseXRequest(req)
	if err != nil {
		t.Fatal(err)
	}
	if x.Kind != XRequest || x.SID != sid || x.N != 0x0102030405060708 || !bytes.Equal(x.Ciphertext, ct) {
		t.Fatalf("parsed %+v", x)
	}
	if hex := req[:XRequestHeaderLen]; !bytes.Equal(hex, []byte{2, 0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 1, 2, 3, 4, 5, 6, 7, 8}) {
		t.Fatalf("header bytes %x", hex)
	}

	hs, err := ParseXRequest(EncodeHandshakeRequest([]byte("msg1")))
	if err != nil || hs.Kind != XHandshake || string(hs.Handshake) != "msg1" {
		t.Fatalf("handshake: %+v %v", hs, err)
	}

	tests := []struct {
		name string
		body []byte
		want error
	}{
		{"empty", nil, ErrTruncated},
		{"handshake without message", []byte{XHandshake}, ErrTruncated},
		{"handshake too large", append([]byte{XHandshake}, make([]byte, noise.MaxHandshakeLen+1)...), ErrTooLarge},
		{"request header only", req[:XRequestHeaderLen], ErrTruncated},
		{"request one short", req[:len(req)-1], ErrTruncated},
		{"session-unknown byte as request", []byte{0x00}, ErrUnknownType},
		{"unknown type", []byte{0x03, 1, 2}, ErrUnknownType},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := ParseXRequest(tc.body); !errors.Is(err, tc.want) {
				t.Fatalf("err = %v, want %v", err, tc.want)
			}
		})
	}
}

// handshake runs a real IK handshake and returns (c2h, h2c) for both sides.
func handshake(t testing.TB, channel string) (phoneC2H, phoneH2C, homeC2H, homeH2C *noise.CipherState) {
	t.Helper()
	home, _ := noise.GenerateKeyPair()
	phone, _ := noise.GenerateKeyPair()
	prologue := []byte("simlink/1/" + channel)
	ini, err := noise.NewHandshake(noise.Initiator, noise.Config{Prologue: prologue, Static: phone, RemoteStatic: home.Public})
	if err != nil {
		t.Fatal(err)
	}
	resp, err := noise.NewHandshake(noise.Responder, noise.Config{Prologue: prologue, Static: home})
	if err != nil {
		t.Fatal(err)
	}
	m1, _ := ini.WriteMessage(nil)
	if _, err := resp.ReadMessage(m1); err != nil {
		t.Fatal(err)
	}
	m2, _ := resp.WriteMessage(nil)
	if _, err := ini.ReadMessage(m2); err != nil {
		t.Fatal(err)
	}
	phoneC2H, phoneH2C, _ = ini.Split()
	homeC2H, homeH2C, _ = resp.Split()
	return
}

func TestXSealedExchange(t *testing.T) {
	pc2h, ph2c, hc2h, hh2c := handshake(t, "x")
	sid, _ := NewSID()

	env, err := EncodeRequestEnvelope(RequestHeader{Method: "POST", Path: "/v1/messages?x=1&y=<2>", Header: map[string]string{"content-type": "application/json"}}, []byte(`{"to":"+8613800138000"}`))
	if err != nil {
		t.Fatal(err)
	}
	body, err := SealRequest(pc2h, sid, 41, env)
	if err != nil {
		t.Fatal(err)
	}
	if len(body) != XRequestHeaderLen+256+noise.TagLen {
		t.Fatalf("request body is %d bytes", len(body))
	}

	// Home side.
	x, err := ParseXRequest(body)
	if err != nil {
		t.Fatal(err)
	}
	var win noise.ReplayWindow
	if !win.Check(x.N) {
		t.Fatal("fresh nonce rejected")
	}
	gotEnv, err := OpenRequest(hc2h, x)
	if err != nil {
		t.Fatal(err)
	}
	win.Accept(x.N)
	h, reqBody, err := DecodeRequestEnvelope(gotEnv)
	if err != nil || h.Method != "POST" || h.Path != "/v1/messages?x=1&y=<2>" || string(reqBody) != `{"to":"+8613800138000"}` {
		t.Fatalf("envelope: %+v %q %v", h, reqBody, err)
	}
	if win.Check(x.N) {
		t.Fatal("replayed nonce passes the window")
	}

	respEnv, _ := EncodeResponseEnvelope(ResponseHeader{Status: 201, Header: map[string]string{"content-type": "application/json; charset=utf-8"}}, []byte(`{"id":"m1"}`))
	resp, err := SealResponse(hh2c, sid, x.N, respEnv)
	if err != nil {
		t.Fatal(err)
	}

	// Phone side.
	gotResp, err := OpenResponse(ph2c, sid, 41, resp)
	if err != nil {
		t.Fatal(err)
	}
	rh, rbody, err := DecodeResponseEnvelope(gotResp)
	if err != nil || rh.Status != 201 || string(rbody) != `{"id":"m1"}` {
		t.Fatalf("response: %+v %q %v", rh, rbody, err)
	}

	// Binding checks: the edge cannot swap responses, reuse a request as a
	// response, or move a request to another session.
	if _, err := OpenResponse(ph2c, sid, 42, resp); !errors.Is(err, noise.ErrDecrypt) {
		t.Fatalf("response for another n: %v", err)
	}
	var otherSID SID
	otherSID[0] = sid[0] ^ 1
	if _, err := OpenResponse(ph2c, otherSID, 41, resp); !errors.Is(err, noise.ErrDecrypt) {
		t.Fatalf("response for another sid: %v", err)
	}
	if _, err := OpenResponse(pc2h, sid, 41, body[XRequestHeaderLen:]); !errors.Is(err, noise.ErrDecrypt) {
		t.Fatalf("request reflected as response: %v", err)
	}
	moved := bytes.Clone(body)
	moved[1] ^= 1
	xm, _ := ParseXRequest(moved)
	if _, err := OpenRequest(hc2h, xm); !errors.Is(err, noise.ErrDecrypt) {
		t.Fatalf("request with altered sid: %v", err)
	}
	if _, err := OpenRequest(hc2h, XBody{Kind: XHandshake}); !errors.Is(err, ErrMalformed) {
		t.Fatalf("OpenRequest on handshake: %v", err)
	}

	// Session unknown.
	if !IsSessionUnknown(SessionUnknownBody()) || IsSessionUnknown([]byte{0, 0}) || IsSessionUnknown(nil) {
		t.Fatal("IsSessionUnknown")
	}
	if _, err := OpenResponse(ph2c, sid, 41, SessionUnknownBody()); !errors.Is(err, ErrSessionUnknown) {
		t.Fatalf("session unknown: %v", err)
	}
	if _, err := OpenResponse(ph2c, sid, 41, []byte{1, 2, 3}); !errors.Is(err, ErrTruncated) {
		t.Fatalf("short response: %v", err)
	}
}

func TestEnvelope(t *testing.T) {
	req := RequestHeader{Method: "GET", Path: "/v1/messages?since=5&a=<b>", Header: map[string]string{"authorization": "Bearer t", "accept": "application/json"}}
	b, err := EncodeRequestEnvelope(req, nil)
	if err != nil {
		t.Fatal(err)
	}
	n := binary.BigEndian.Uint16(b)
	if want := `{"m":"GET","p":"/v1/messages?since=5&a=<b>","h":{"accept":"application/json","authorization":"Bearer t"}}`; string(b[2:2+n]) != want {
		t.Fatalf("header JSON %s", b[2:2+n])
	}
	if len(b) != int(2+n) {
		t.Fatal("unexpected body bytes")
	}
	got, body, err := DecodeRequestEnvelope(b)
	if err != nil || got.Path != req.Path || got.Header["authorization"] != "Bearer t" || len(body) != 0 {
		t.Fatalf("decode: %+v %v", got, err)
	}

	// Mixed-case header names from a peer are normalised.
	raw, _ := EncodeEnvelopeRaw([]byte(`{"s":200,"h":{"Content-Type":"text/plain"}}`), []byte("ok"))
	rh, rbody, err := DecodeResponseEnvelope(raw)
	if err != nil || rh.Header["content-type"] != "text/plain" || string(rbody) != "ok" {
		t.Fatalf("response decode: %+v %v", rh, err)
	}
	// Binary body is preserved byte for byte.
	bin := []byte{0, 1, 2, 0xff, '{'}
	rb, _ := EncodeResponseEnvelope(ResponseHeader{Status: 204}, bin)
	if _, got, err := DecodeResponseEnvelope(rb); err != nil || !bytes.Equal(got, bin) {
		t.Fatalf("binary body: %x %v", got, err)
	}

	encErrs := []struct {
		name string
		run  func() error
	}{
		{"empty method", func() error { _, err := EncodeRequestEnvelope(RequestHeader{Path: "/"}, nil); return err }},
		{"method with space", func() error {
			_, err := EncodeRequestEnvelope(RequestHeader{Method: "GET /", Path: "/"}, nil)
			return err
		}},
		{"relative path", func() error {
			_, err := EncodeRequestEnvelope(RequestHeader{Method: "GET", Path: "v1"}, nil)
			return err
		}},
		{"status 0", func() error { _, err := EncodeResponseEnvelope(ResponseHeader{}, nil); return err }},
		{"status 600", func() error { _, err := EncodeResponseEnvelope(ResponseHeader{Status: 600}, nil); return err }},
		{"huge header", func() error {
			_, err := EncodeRequestEnvelope(RequestHeader{Method: "GET", Path: "/" + strings.Repeat("a", 70000)}, nil)
			return err
		}},
	}
	for _, tc := range encErrs {
		if err := tc.run(); err == nil {
			t.Errorf("%s: expected error", tc.name)
		}
	}

	decErrs := []struct {
		name string
		b    []byte
		want error
	}{
		{"empty", nil, ErrTruncated},
		{"one byte", []byte{0}, ErrTruncated},
		{"header beyond input", []byte{0, 10, '{', '}'}, ErrTruncated},
		{"empty header", []byte{0, 0}, ErrMalformed},
		{"null header", append([]byte{0, 4}, "null"...), ErrMalformed},
		{"array header", append([]byte{0, 2}, "[]"...), ErrMalformed},
		{"bad json", append([]byte{0, 2}, "{x"...), ErrMalformed},
		{"wrong type", append([]byte{0, 9}, `{"m":123}`...), ErrMalformed},
		{"missing path", append([]byte{0, 10}, `{"m":"GE"}`...), ErrMalformed},
		{"duplicate header", rawEnvelope(`{"m":"GET","p":"/","h":{"A":"1","a":"2"}}`), ErrMalformed},
	}
	for _, tc := range decErrs {
		if _, _, err := DecodeRequestEnvelope(tc.b); !errors.Is(err, tc.want) {
			t.Errorf("%s: err = %v, want %v", tc.name, err, tc.want)
		}
	}
	if _, _, err := DecodeResponseEnvelope(rawEnvelope(`{"h":{}}`)); !errors.Is(err, ErrMalformed) {
		t.Errorf("response without status: %v", err)
	}
}

func rawEnvelope(header string) []byte {
	b, err := EncodeEnvelopeRaw([]byte(header), nil)
	if err != nil {
		panic(err)
	}
	return b
}

func TestChunks(t *testing.T) {
	var buf bytes.Buffer
	w := NewChunkWriter(&buf)
	chunks := [][]byte{{}, []byte("a"), bytes.Repeat([]byte{7}, 70000)}
	for _, c := range chunks {
		if err := w.WriteChunk(c); err != nil {
			t.Fatal(err)
		}
	}
	if !bytes.Equal(buf.Bytes()[:9], []byte{0, 0, 0, 0, 0, 0, 0, 1, 'a'}) {
		t.Fatalf("wire %x", buf.Bytes()[:9])
	}
	r := NewChunkReader(bytes.NewReader(buf.Bytes()), 0)
	for i, want := range chunks {
		got, err := r.ReadChunk()
		if err != nil || !bytes.Equal(got, want) {
			t.Fatalf("chunk %d: %v", i, err)
		}
	}
	if _, err := r.ReadChunk(); err != io.EOF {
		t.Fatalf("end: %v", err)
	}

	tests := []struct {
		name   string
		stream []byte
		max    int
		want   error
	}{
		{"header cut", []byte{0, 0}, 0, io.ErrUnexpectedEOF},
		{"body cut", []byte{0, 0, 0, 5, 1, 2}, 0, io.ErrUnexpectedEOF},
		{"body missing", []byte{0, 0, 0, 5}, 0, io.ErrUnexpectedEOF},
		{"over limit", []byte{0, 0, 0, 11}, 10, ErrTooLarge},
		{"over default limit", []byte{0xff, 0xff, 0xff, 0xff}, 0, ErrTooLarge},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			_, err := NewChunkReader(bytes.NewReader(tc.stream), tc.max).ReadChunk()
			if !errors.Is(err, tc.want) {
				t.Fatalf("err = %v, want %v", err, tc.want)
			}
		})
	}
}

type failWriter struct{}

func (failWriter) Write([]byte) (int, error) { return 0, errors.New("broken pipe") }

func TestChunkWriterError(t *testing.T) {
	if err := NewChunkWriter(failWriter{}).WriteChunk([]byte("x")); err == nil {
		t.Fatal("write error swallowed")
	}
}

func TestEventStream(t *testing.T) {
	_, ph2c, _, hh2c := handshake(t, "e")
	var stream bytes.Buffer
	w := NewChunkWriter(&stream)
	events := []string{"event: message\ndata: {\"id\":1}", KeepaliveEvent, "event: call\ndata: {}"}
	for _, e := range events {
		ct, err := SealEvent(hh2c, []byte(e))
		if err != nil {
			t.Fatal(err)
		}
		if err := w.WriteChunk(ct); err != nil {
			t.Fatal(err)
		}
	}
	r := NewChunkReader(&stream, 0)
	var cts [][]byte
	for range events {
		c, err := r.ReadChunk()
		if err != nil {
			t.Fatal(err)
		}
		cts = append(cts, c)
	}
	// Out of order breaks the stream.
	if _, err := OpenEvent(ph2c, cts[1]); !errors.Is(err, noise.ErrDecrypt) {
		t.Fatalf("out of order: %v", err)
	}
	for i, c := range cts {
		got, err := OpenEvent(ph2c, c)
		if err != nil || string(got) != events[i] {
			t.Fatalf("event %d: %q %v", i, got, err)
		}
	}
}

func TestCallMessages(t *testing.T) {
	ctl, err := MarshalControl(map[string]any{"t": "ping", "n": 17})
	if err != nil {
		t.Fatal(err)
	}
	if len(ctl) != 257 || ctl[0] != CallControl {
		t.Fatalf("control message is %d bytes", len(ctl))
	}
	m, err := DecodeCallMessage(ctl)
	if err != nil || m.Type != CallControl || string(m.Control) != `{"n":17,"t":"ping"}` {
		t.Fatalf("decode control: %+v %v", m, err)
	}

	pcm := bytes.Repeat([]byte{0xff}, 160)
	audio := EncodeAudio(0xdeadbeef, pcm)
	if len(audio) != 165 || !bytes.Equal(audio[:5], []byte{2, 0xde, 0xad, 0xbe, 0xef}) {
		t.Fatalf("audio %x", audio[:5])
	}
	m, err = DecodeCallMessage(audio)
	if err != nil || m.Type != CallAudio || m.Seq != 0xdeadbeef || !bytes.Equal(m.Audio, pcm) {
		t.Fatalf("decode audio: %+v %v", m, err)
	}
	if m, err := DecodeCallMessage([]byte{CallAudio, 0, 0, 0, 1}); err != nil || len(m.Audio) != 0 || m.Seq != 1 {
		t.Fatalf("empty audio: %v", err)
	}

	for _, bad := range []string{``, `[]`, `"x"`, `{`, `{} {}`} {
		if _, err := EncodeControl([]byte(bad)); !errors.Is(err, ErrMalformed) {
			t.Errorf("EncodeControl(%q) err = %v", bad, err)
		}
	}
	if _, err := MarshalControl(make(chan int)); err == nil {
		t.Error("MarshalControl accepted a channel")
	}

	notObject, _ := AppendPad([]byte{CallControl}, []byte(`[1]`))
	tests := []struct {
		name string
		b    []byte
		want error
	}{
		{"empty", nil, ErrTruncated},
		{"control without frame", []byte{CallControl}, ErrTruncated},
		{"control not object", notObject, ErrMalformed},
		{"audio short", []byte{CallAudio, 0, 0, 0}, ErrTruncated},
		{"unknown", []byte{0x03}, ErrUnknownType},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := DecodeCallMessage(tc.b); !errors.Is(err, tc.want) {
				t.Fatalf("err = %v, want %v", err, tc.want)
			}
		})
	}

	// Through the Noise channel in both directions.
	pc2h, ph2c, hc2h, hh2c := handshake(t, "c")
	ct, _ := pc2h.Encrypt(nil, nil, ctl)
	pt, err := hc2h.Decrypt(nil, nil, ct)
	if err != nil {
		t.Fatal(err)
	}
	if m, err := DecodeCallMessage(pt); err != nil || m.Type != CallControl {
		t.Fatalf("control over noise: %v", err)
	}
	ct, _ = hh2c.Encrypt(nil, nil, audio)
	pt, err = ph2c.Decrypt(nil, nil, ct)
	if err != nil {
		t.Fatal(err)
	}
	if m, err := DecodeCallMessage(pt); err != nil || m.Seq != 0xdeadbeef {
		t.Fatalf("audio over noise: %v", err)
	}
}
