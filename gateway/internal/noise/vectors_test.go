package noise_test

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"io/fs"
	"os"
	"path/filepath"
	"testing"

	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// The cross-language vector file. Regenerate with
//
//	go test ./internal/noise -run TestVectorsGolden -update
//
// which rewrites testdata/vectors.json and the identical copy the Swift
// tests read. See testdata/README.md for the schema.
var update = flag.Bool("update", false, "rewrite the golden vector files")

const (
	goldenPath = "testdata/vectors.json"
	// swiftCopyPath is the identical copy used by SimlinkCoreTests.
	swiftCopyPath = "../../../ios/Packages/SimlinkKit/Tests/SimlinkCoreTests/Fixtures/noise-vectors.json"
)

type vKeyPair struct {
	Private string `json:"private"`
	Public  string `json:"public"`
}

type vTransport struct {
	Direction  string `json:"direction"`
	Counter    uint64 `json:"counter"`
	AD         string `json:"ad"`
	Plaintext  string `json:"plaintext"`
	Ciphertext string `json:"ciphertext"`
}

type vHandshake struct {
	Channel       string       `json:"channel"`
	Prologue      string       `json:"prologue"`
	Msg1Payload   string       `json:"msg1_payload"`
	Msg1          string       `json:"msg1"`
	Msg2Payload   string       `json:"msg2_payload"`
	Msg2          string       `json:"msg2"`
	HandshakeHash string       `json:"handshake_hash"`
	C2HKey        string       `json:"c2h_key"`
	H2CKey        string       `json:"h2c_key"`
	Transport     []vTransport `json:"transport"`
}

type vExplicit struct {
	Channel    string `json:"channel"`
	Direction  string `json:"direction"`
	Nonce      string `json:"nonce"`
	AD         string `json:"ad"`
	Plaintext  string `json:"plaintext"`
	Ciphertext string `json:"ciphertext"`
}

type vExchange struct {
	SID                string `json:"sid"`
	N                  string `json:"n"`
	RequestHeaderJSON  string `json:"request_header_json"`
	RequestBody        string `json:"request_body"`
	RequestEnvelope    string `json:"request_envelope"`
	RequestFrame       string `json:"request_frame"`
	RequestAD          string `json:"request_ad"`
	Request            string `json:"request"`
	ResponseHeaderJSON string `json:"response_header_json"`
	ResponseBody       string `json:"response_body"`
	ResponseEnvelope   string `json:"response_envelope"`
	ResponseFrame      string `json:"response_frame"`
	ResponseAD         string `json:"response_ad"`
	Response           string `json:"response"`
}

type vX struct {
	HandshakeRequest  string      `json:"handshake_request"`
	HandshakeResponse string      `json:"handshake_response"`
	SessionInfoJSON   string      `json:"session_info_json"`
	SessionUnknown    string      `json:"session_unknown"`
	Exchanges         []vExchange `json:"exchanges"`
}

type vPadding struct {
	ContentRepeat string `json:"content_repeat"`
	ContentLength int    `json:"content_length"`
	PaddedLength  int    `json:"padded_length"`
	PaddedSHA256  string `json:"padded_sha256"`
	Padded        string `json:"padded,omitempty"`
}

type vChunk struct {
	Payload string `json:"payload"`
	Chunk   string `json:"chunk"`
}

type vEvent struct {
	Content    string `json:"content"`
	Frame      string `json:"frame"`
	Ciphertext string `json:"ciphertext"`
	Chunk      string `json:"chunk"`
}

type vE struct {
	Events []vEvent `json:"events"`
	Stream string   `json:"stream"`
}

type vCallMessage struct {
	Direction  string  `json:"direction"`
	Counter    uint64  `json:"counter"`
	Type       string  `json:"type"`
	JSON       *string `json:"json,omitempty"`
	Seq        *uint32 `json:"seq,omitempty"`
	Audio      *string `json:"audio,omitempty"`
	Plaintext  string  `json:"plaintext"`
	Ciphertext string  `json:"ciphertext"`
}

type vectorFile struct {
	Comment       string              `json:"_comment"`
	Version       int                 `json:"version"`
	ProtocolName  string              `json:"protocol_name"`
	Keys          map[string]vKeyPair `json:"keys"`
	Handshakes    []vHandshake        `json:"handshakes"`
	ExplicitNonce []vExplicit         `json:"explicit_nonce"`
	X             vX                  `json:"x"`
	Padding       []vPadding          `json:"padding"`
	Chunks        []vChunk            `json:"chunks"`
	E             vE                  `json:"e"`
	C             []vCallMessage      `json:"c"`
}

func hx(b []byte) string { return hex.EncodeToString(b) }

func be64(n uint64) string { return hx(binary.BigEndian.AppendUint64(nil, n)) }

// fixedKey derives a clearly synthetic, reproducible private key.
func fixedKey(t *testing.T, label string) noise.KeyPair {
	t.Helper()
	sum := sha256.Sum256([]byte("simlink test vector key: " + label))
	kp, err := noise.NewKeyPair(sum[:])
	if err != nil {
		t.Fatal(err)
	}
	return kp
}

type fixedKeys struct {
	phoneS, homeS, phoneE, homeE noise.KeyPair
}

func loadFixedKeys(t *testing.T) fixedKeys {
	return fixedKeys{
		phoneS: fixedKey(t, "phone static"),
		homeS:  fixedKey(t, "home static"),
		phoneE: fixedKey(t, "phone ephemeral"),
		homeE:  fixedKey(t, "home ephemeral"),
	}
}

// session is one completed handshake with both sides' transport states.
type session struct {
	vec                                  vHandshake
	phoneC2H, phoneH2C, homeC2H, homeH2C *noise.CipherState
}

func runHandshake(t *testing.T, k fixedKeys, channel string, msg2Payload []byte) *session {
	t.Helper()
	prologue := []byte("simlink/1/" + channel)
	ini, err := noise.NewHandshake(noise.Initiator, noise.Config{
		Prologue: prologue, Static: k.phoneS, RemoteStatic: k.homeS.Public,
		Random: bytes.NewReader(k.phoneE.Private[:]),
	})
	if err != nil {
		t.Fatal(err)
	}
	resp, err := noise.NewHandshake(noise.Responder, noise.Config{
		Prologue: prologue, Static: k.homeS,
		Random: bytes.NewReader(k.homeE.Private[:]),
	})
	if err != nil {
		t.Fatal(err)
	}
	m1, err := ini.WriteMessage(nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := resp.ReadMessage(m1); err != nil {
		t.Fatal(err)
	}
	m2, err := resp.WriteMessage(msg2Payload)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := ini.ReadMessage(m2); err != nil {
		t.Fatal(err)
	}
	c2hKey, h2cKey := noise.SplitKeys(ini)
	s := &session{vec: vHandshake{
		Channel:       channel,
		Prologue:      hx(prologue),
		Msg1Payload:   "",
		Msg1:          hx(m1),
		Msg2Payload:   hx(msg2Payload),
		Msg2:          hx(m2),
		HandshakeHash: hx(ini.HandshakeHash()),
		C2HKey:        hx(c2hKey[:]),
		H2CKey:        hx(h2cKey[:]),
	}}
	if s.phoneC2H, s.phoneH2C, err = ini.Split(); err != nil {
		t.Fatal(err)
	}
	if s.homeC2H, s.homeH2C, err = resp.Split(); err != nil {
		t.Fatal(err)
	}
	return s
}

// fresh re-runs the handshake to get transport states with counters at 0,
// so every section of the file starts from a just-split state.
func fresh(t *testing.T, k fixedKeys, s *session) *session {
	t.Helper()
	p, _ := hex.DecodeString(s.vec.Msg2Payload)
	return runHandshake(t, k, s.vec.Channel, p)
}

// send encrypts on the sending side, checks the receiving side decrypts it,
// and returns the counter used and the ciphertext.
func send(t *testing.T, s *session, dir string, ad, pt []byte) (uint64, []byte) {
	t.Helper()
	enc, dec := s.phoneC2H, s.homeC2H
	if dir == "h2c" {
		enc, dec = s.homeH2C, s.phoneH2C
	}
	n := enc.Nonce()
	ct, err := enc.Encrypt(nil, ad, pt)
	if err != nil {
		t.Fatal(err)
	}
	got, err := dec.Decrypt(nil, ad, ct)
	if err != nil || !bytes.Equal(got, pt) {
		t.Fatalf("%s round trip failed: %v", dir, err)
	}
	return n, ct
}

func buildVectors(t *testing.T) vectorFile {
	k := loadFixedKeys(t)
	kp := func(p noise.KeyPair) vKeyPair { return vKeyPair{hx(p.Private[:]), hx(p.Public[:])} }
	vf := vectorFile{
		Comment: "Simlink Noise/seal cross-language test vectors. Generated by gateway/internal/noise/vectors_test.go " +
			"(go test ./internal/noise -run TestVectorsGolden -update); do not edit. Schema: gateway/internal/noise/testdata/README.md. " +
			"All keys are synthetic test keys.",
		Version:      1,
		ProtocolName: noise.ProtocolName,
		Keys: map[string]vKeyPair{
			"phone_static":    kp(k.phoneS),
			"home_static":     kp(k.homeS),
			"phone_ephemeral": kp(k.phoneE),
			"home_ephemeral":  kp(k.homeE),
		},
	}

	sid, err := seal.ParseSID("5a1d0c0ffee15eed")
	if err != nil {
		t.Fatal(err)
	}
	info, err := seal.EncodeSessionInfo(seal.SessionInfo{SID: sid, TTL: 43200})
	if err != nil {
		t.Fatal(err)
	}
	sessions := map[string]*session{
		"x": runHandshake(t, k, "x", info),
		"e": runHandshake(t, k, "e", nil),
		"c": runHandshake(t, k, "c", nil),
	}

	// Generic implicit-counter traffic in both directions for each channel.
	generic := []struct {
		dir    string
		ad, pt []byte
	}{
		{"c2h", nil, []byte("phone to home 0")},
		{"h2c", nil, []byte("home to phone 0")},
		{"c2h", nil, nil},
		{"h2c", []byte("associated data"), []byte("home to phone 1")},
		{"c2h", nil, []byte("phone to home 2")},
		{"h2c", nil, bytes.Repeat([]byte{0x00}, 33)},
	}
	for _, ch := range []string{"x", "e", "c"} {
		s := sessions[ch]
		for _, g := range generic {
			n, ct := send(t, s, g.dir, g.ad, g.pt)
			s.vec.Transport = append(s.vec.Transport, vTransport{g.dir, n, hx(g.ad), hx(g.pt), hx(ct)})
		}
		vf.Handshakes = append(vf.Handshakes, s.vec)
	}

	// Explicit nonces with the x-channel keys.
	xs := fresh(t, k, sessions["x"])
	for _, e := range []struct {
		dir   string
		nonce uint64
		ad    []byte
		pt    []byte
	}{
		{"c2h", 0, nil, []byte("explicit nonce 0")},
		{"c2h", 1, []byte{0x01}, []byte("explicit nonce 1")},
		{"h2c", 1, []byte{0x01}, []byte("explicit nonce 1")},
		{"c2h", 255, nil, nil},
		{"h2c", 1 << 32, []byte("ad"), []byte("big nonce")},
		{"c2h", 0x0102030405060708, nil, []byte("byte order")},
		{"h2c", noise.MaxNonce - 1, nil, []byte("last usable nonce")},
	} {
		cs := xs.phoneC2H
		if e.dir == "h2c" {
			cs = xs.homeH2C
		}
		ct, err := cs.EncryptWithNonce(nil, e.nonce, e.ad, e.pt)
		if err != nil {
			t.Fatal(err)
		}
		vf.ExplicitNonce = append(vf.ExplicitNonce, vExplicit{"x", e.dir, be64(e.nonce), hx(e.ad), hx(e.pt), hx(ct)})
	}
	if xs.phoneC2H.Nonce() != 0 || xs.homeH2C.Nonce() != 0 {
		t.Fatal("explicit nonces moved the implicit counter")
	}

	// x channel: handshake request/response and sealed exchanges.
	vf.X = vX{
		HandshakeRequest:  hx(seal.EncodeHandshakeRequest(mustDecode(t, sessions["x"].vec.Msg1))),
		HandshakeResponse: sessions["x"].vec.Msg2,
		SessionInfoJSON:   hx(info),
		SessionUnknown:    hx(seal.SessionUnknownBody()),
	}
	for _, ex := range []struct {
		n          uint64
		reqHeader  string
		reqBody    string
		respHeader string
		respBody   string
	}{
		{
			0,
			`{"m":"POST","p":"/v1/messages","h":{"authorization":"Bearer test-token","content-type":"application/json"}}`,
			`{"to":"+8613800138000","body":"hello"}`,
			`{"s":201,"h":{"content-type":"application/json; charset=utf-8"}}`,
			`{"id":"m_0001","status":"sending"}`,
		},
		{
			1,
			`{"m":"GET","p":"/v1/messages?since=0&limit=50","h":{"authorization":"Bearer test-token"}}`,
			``,
			`{"s":401,"h":{"content-type":"application/json; charset=utf-8"}}`,
			`{"error":{"code":"unauthorized","message":"token revoked"}}`,
		},
		{
			0x0102030405060708,
			`{"m":"POST","p":"/v1/pair","h":{"content-type":"application/json"}}`,
			string(bytes.Repeat([]byte("p"), 1100)),
			`{"s":200}`,
			``,
		},
	} {
		reqEnv, err := seal.EncodeEnvelopeRaw([]byte(ex.reqHeader), []byte(ex.reqBody))
		if err != nil {
			t.Fatal(err)
		}
		if _, _, err := seal.DecodeRequestEnvelope(reqEnv); err != nil {
			t.Fatalf("vector request envelope invalid: %v", err)
		}
		respEnv, err := seal.EncodeEnvelopeRaw([]byte(ex.respHeader), []byte(ex.respBody))
		if err != nil {
			t.Fatal(err)
		}
		if _, _, err := seal.DecodeResponseEnvelope(respEnv); err != nil {
			t.Fatalf("vector response envelope invalid: %v", err)
		}
		req, err := seal.SealRequest(xs.phoneC2H, sid, ex.n, reqEnv)
		if err != nil {
			t.Fatal(err)
		}
		resp, err := seal.SealResponse(xs.homeH2C, sid, ex.n, respEnv)
		if err != nil {
			t.Fatal(err)
		}
		reqFrame, _ := seal.Pad(reqEnv)
		respFrame, _ := seal.Pad(respEnv)
		// Check the home and phone paths accept what was generated.
		xb, err := seal.ParseXRequest(req)
		if err != nil {
			t.Fatal(err)
		}
		if got, err := seal.OpenRequest(xs.homeC2H, xb); err != nil || !bytes.Equal(got, reqEnv) {
			t.Fatalf("open request: %v", err)
		}
		if got, err := seal.OpenResponse(xs.phoneH2C, sid, ex.n, resp); err != nil || !bytes.Equal(got, respEnv) {
			t.Fatalf("open response: %v", err)
		}
		vf.X.Exchanges = append(vf.X.Exchanges, vExchange{
			SID: sid.String(), N: be64(ex.n),
			RequestHeaderJSON: hx([]byte(ex.reqHeader)), RequestBody: hx([]byte(ex.reqBody)),
			RequestEnvelope: hx(reqEnv), RequestFrame: hx(reqFrame), RequestAD: hx(seal.RequestAD(sid)), Request: hx(req),
			ResponseHeaderJSON: hx([]byte(ex.respHeader)), ResponseBody: hx([]byte(ex.respBody)),
			ResponseEnvelope: hx(respEnv), ResponseFrame: hx(respFrame), ResponseAD: hx(seal.ResponseAD(sid)), Response: hx(resp),
		})
	}

	// Padding buckets.
	for _, n := range []int{0, 1, 251, 252, 253, 1020, 1021, 5000, 70000} {
		const fill = 0x61
		frame, err := seal.Pad(bytes.Repeat([]byte{fill}, n))
		if err != nil {
			t.Fatal(err)
		}
		sum := sha256.Sum256(frame)
		p := vPadding{ContentRepeat: hx([]byte{fill}), ContentLength: n, PaddedLength: len(frame), PaddedSHA256: hx(sum[:])}
		if len(frame) <= 1024 {
			p.Padded = hx(frame)
		}
		vf.Padding = append(vf.Padding, p)
	}

	// Plain chunk framing.
	for _, payload := range [][]byte{nil, {0x00}, []byte("chunk"), bytes.Repeat([]byte{0xee}, 300)} {
		c, err := seal.AppendChunk(nil, payload)
		if err != nil {
			t.Fatal(err)
		}
		vf.Chunks = append(vf.Chunks, vChunk{hx(payload), hx(c)})
	}

	// e channel: the whole response stream after POST {root}/e.
	es := fresh(t, k, sessions["e"])
	var stream bytes.Buffer
	cw := seal.NewChunkWriter(&stream)
	if err := cw.WriteChunk(mustDecode(t, es.vec.Msg2)); err != nil {
		t.Fatal(err)
	}
	for _, ev := range []string{
		"event: message\ndata: {\"id\":\"m_0001\",\"from\":\"+8613800138000\",\"body\":\"hi\"}",
		seal.KeepaliveEvent,
		"event: call\ndata: {\"id\":\"c_0001\",\"state\":\"ringing\"}",
	} {
		frame, _ := seal.Pad([]byte(ev))
		ct, err := seal.SealEvent(es.homeH2C, []byte(ev))
		if err != nil {
			t.Fatal(err)
		}
		chunk, _ := seal.AppendChunk(nil, ct)
		if err := cw.WriteChunk(ct); err != nil {
			t.Fatal(err)
		}
		if got, err := seal.OpenEvent(es.phoneH2C, ct); err != nil || string(got) != ev {
			t.Fatalf("open event: %v", err)
		}
		vf.E.Events = append(vf.E.Events, vEvent{hx([]byte(ev)), hx(frame), hx(ct), hx(chunk)})
	}
	vf.E.Stream = hx(stream.Bytes())

	// c channel: control and audio plaintexts through the c-channel keys.
	cs := fresh(t, k, sessions["c"])
	seq := func(v uint32) *uint32 { return &v }
	pcmSilence := bytes.Repeat([]byte{0xff}, 160)
	pcmRamp := make([]byte, 160)
	for i := range pcmRamp {
		pcmRamp[i] = byte(i)
	}
	for _, m := range []struct {
		dir   string
		json  string
		seq   *uint32
		audio []byte
	}{
		{dir: "c2h", json: `{"t":"attach","call_id":"7d0e2f1a-3b4c-4d5e-8f60-718293a4b5c6","codecs":["pcmu"]}`},
		{dir: "h2c", json: `{"t":"state","call_id":"7d0e2f1a-3b4c-4d5e-8f60-718293a4b5c6","state":"ringing","codec":"pcmu","ptime":20}`},
		{dir: "c2h", json: `{"t":"answer"}`},
		{dir: "h2c", seq: seq(0), audio: pcmRamp},
		{dir: "c2h", seq: seq(0), audio: pcmSilence},
		{dir: "c2h", seq: seq(1), audio: pcmSilence},
		{dir: "h2c", seq: seq(0xfffffffe), audio: nil},
		{dir: "c2h", json: `{"t":"hangup","reason":"normal"}`},
		{dir: "h2c", json: `{"t":"state","call_id":"7d0e2f1a-3b4c-4d5e-8f60-718293a4b5c6","state":"ended","result":"answered"}`},
	} {
		var pt []byte
		v := vCallMessage{Direction: m.dir}
		if m.seq == nil {
			if pt, err = seal.EncodeControl([]byte(m.json)); err != nil {
				t.Fatal(err)
			}
			j := hx([]byte(m.json))
			v.Type, v.JSON = "control", &j
		} else {
			pt = seal.EncodeAudio(*m.seq, m.audio)
			a := hx(m.audio)
			v.Type, v.Seq, v.Audio = "audio", m.seq, &a
		}
		n, ct := send(t, cs, m.dir, nil, pt)
		v.Counter, v.Plaintext, v.Ciphertext = n, hx(pt), hx(ct)
		vf.C = append(vf.C, v)
	}
	return vf
}

func mustDecode(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestVectorsGolden(t *testing.T) {
	vf := buildVectors(t)
	got, err := json.MarshalIndent(vf, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	got = append(got, '\n')

	// Generating twice must give identical bytes.
	again, _ := json.MarshalIndent(buildVectors(t), "", "  ")
	if !bytes.Equal(got[:len(got)-1], again) {
		t.Fatal("vector generation is not deterministic")
	}

	if *update {
		for _, p := range []string{goldenPath, swiftCopyPath} {
			if err := os.WriteFile(p, got, 0o644); err != nil {
				t.Fatal(err)
			}
		}
		return
	}
	want, err := os.ReadFile(goldenPath)
	if err != nil {
		t.Fatalf("%v (run with -update to create)", err)
	}
	if !bytes.Equal(got, want) {
		t.Fatal("testdata/vectors.json is stale; run: go test ./internal/noise -run TestVectorsGolden -update")
	}
	// The Swift copy lives outside the Go module; it may be absent when the
	// gateway is checked out alone, but if present it must not drift.
	swift, err := os.ReadFile(filepath.FromSlash(swiftCopyPath))
	switch {
	case errors.Is(err, fs.ErrNotExist):
		t.Logf("Swift copy %s not present; skipped", swiftCopyPath)
	case err != nil:
		t.Fatal(err)
	case !bytes.Equal(swift, want):
		t.Fatal("Swift copy of the vectors differs from testdata/vectors.json; run with -update")
	}
}
