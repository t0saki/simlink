package noise_test

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
	"testing"

	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// TestVectorsConsume reads testdata/vectors.json the way another
// implementation would: it uses only the file's contents, runs the receive
// paths (the generator exercised the send paths) and checks every value.
func TestVectorsConsume(t *testing.T) {
	raw, err := os.ReadFile(goldenPath)
	if err != nil {
		t.Fatal(err)
	}
	var vf vectorFile
	if err := json.Unmarshal(raw, &vf); err != nil {
		t.Fatal(err)
	}
	if vf.Version != 1 || vf.ProtocolName != noise.ProtocolName {
		t.Fatalf("unexpected header %d %q", vf.Version, vf.ProtocolName)
	}
	key := func(name string) noise.KeyPair {
		kp, err := noise.NewKeyPair(mustDecode(t, vf.Keys[name].Private))
		if err != nil {
			t.Fatal(err)
		}
		if hx(kp.Public[:]) != vf.Keys[name].Public {
			t.Fatalf("%s public key mismatch", name)
		}
		return kp
	}
	phoneS, homeS, phoneE, homeE := key("phone_static"), key("home_static"), key("phone_ephemeral"), key("home_ephemeral")

	states := map[string]*session{}
	for _, h := range vf.Handshakes {
		t.Run("handshake "+h.Channel, func(t *testing.T) {
			if string(mustDecode(t, h.Prologue)) != "simlink/1/"+h.Channel {
				t.Fatalf("prologue %q", mustDecode(t, h.Prologue))
			}
			newHS := func() (*noise.HandshakeState, *noise.HandshakeState) {
				ini, err := noise.NewHandshake(noise.Initiator, noise.Config{Prologue: mustDecode(t, h.Prologue), Static: phoneS, RemoteStatic: homeS.Public, Random: bytes.NewReader(phoneE.Private[:])})
				if err != nil {
					t.Fatal(err)
				}
				resp, err := noise.NewHandshake(noise.Responder, noise.Config{Prologue: mustDecode(t, h.Prologue), Static: homeS, Random: bytes.NewReader(homeE.Private[:])})
				if err != nil {
					t.Fatal(err)
				}
				return ini, resp
			}
			ini, resp := newHS()
			// Responder side: read the recorded message 1.
			p1, err := resp.ReadMessage(mustDecode(t, h.Msg1))
			if err != nil || hx(p1) != h.Msg1Payload {
				t.Fatalf("read msg1: %v", err)
			}
			if peer, _ := resp.PeerStatic(); peer != phoneS.Public {
				t.Fatal("peer static")
			}
			m2, err := resp.WriteMessage(mustDecode(t, h.Msg2Payload))
			if err != nil || hx(m2) != h.Msg2 {
				t.Fatalf("msg2 mismatch: %v", err)
			}
			// Initiator side: write message 1, read the recorded message 2.
			m1, _ := ini.WriteMessage(nil)
			if hx(m1) != h.Msg1 {
				t.Fatal("msg1 mismatch")
			}
			p2, err := ini.ReadMessage(mustDecode(t, h.Msg2))
			if err != nil || hx(p2) != h.Msg2Payload {
				t.Fatalf("read msg2: %v", err)
			}
			if hx(ini.HandshakeHash()) != h.HandshakeHash || hx(resp.HandshakeHash()) != h.HandshakeHash {
				t.Fatal("handshake hash")
			}
			c2h, err := noise.NewCipherState(mustDecode(t, h.C2HKey))
			if err != nil {
				t.Fatal(err)
			}
			h2c, err := noise.NewCipherState(mustDecode(t, h.H2CKey))
			if err != nil {
				t.Fatal(err)
			}
			s := &session{vec: h, phoneC2H: c2h, homeH2C: h2c}
			s.homeC2H, s.phoneH2C, _ = resp.Split()
			for i, tr := range h.Transport {
				enc, dec := s.phoneC2H, s.homeC2H
				if tr.Direction == "h2c" {
					enc, dec = s.homeH2C, s.phoneH2C
				}
				if enc.Nonce() != tr.Counter || dec.Nonce() != tr.Counter {
					t.Fatalf("transport %d: counter %d/%d, want %d", i, enc.Nonce(), dec.Nonce(), tr.Counter)
				}
				ct, _ := enc.Encrypt(nil, mustDecode(t, tr.AD), mustDecode(t, tr.Plaintext))
				if hx(ct) != tr.Ciphertext {
					t.Fatalf("transport %d ciphertext", i)
				}
				pt, err := dec.Decrypt(nil, mustDecode(t, tr.AD), ct)
				if err != nil || hx(pt) != tr.Plaintext {
					t.Fatalf("transport %d decrypt: %v", i, err)
				}
			}
			states[h.Channel] = s
		})
	}
	if len(states) != 3 {
		t.Fatalf("handshakes for %d channels", len(states))
	}
	cs := func(channel, dir string) *noise.CipherState {
		// Fresh states from the split keys: counters at zero.
		k := states[channel].vec.C2HKey
		if dir == "h2c" {
			k = states[channel].vec.H2CKey
		}
		c, err := noise.NewCipherState(mustDecode(t, k))
		if err != nil {
			t.Fatal(err)
		}
		return c
	}

	t.Run("explicit nonce", func(t *testing.T) {
		for i, e := range vf.ExplicitNonce {
			n := binary.BigEndian.Uint64(mustDecode(t, e.Nonce))
			pt, err := cs(e.Channel, e.Direction).DecryptWithNonce(nil, n, mustDecode(t, e.AD), mustDecode(t, e.Ciphertext))
			if err != nil || hx(pt) != e.Plaintext {
				t.Fatalf("explicit %d: %v", i, err)
			}
		}
	})

	t.Run("x", func(t *testing.T) {
		hs, err := seal.ParseXRequest(mustDecode(t, vf.X.HandshakeRequest))
		if err != nil || hx(hs.Handshake) != states["x"].vec.Msg1 {
			t.Fatalf("handshake request: %v", err)
		}
		if vf.X.HandshakeResponse != states["x"].vec.Msg2 || vf.X.SessionInfoJSON != states["x"].vec.Msg2Payload {
			t.Fatal("handshake response")
		}
		info, err := seal.ParseSessionInfo(mustDecode(t, vf.X.SessionInfoJSON))
		if err != nil || info.TTL != 43200 {
			t.Fatalf("session info: %v", err)
		}
		if !seal.IsSessionUnknown(mustDecode(t, vf.X.SessionUnknown)) {
			t.Fatal("session unknown")
		}
		for i, ex := range vf.X.Exchanges {
			if ex.SID != info.SID.String() {
				t.Fatalf("exchange %d sid", i)
			}
			xb, err := seal.ParseXRequest(mustDecode(t, ex.Request))
			if err != nil || xb.SID != info.SID || be64(xb.N) != ex.N {
				t.Fatalf("exchange %d parse: %v", i, err)
			}
			if hx(seal.RequestAD(xb.SID)) != ex.RequestAD || hx(seal.ResponseAD(xb.SID)) != ex.ResponseAD {
				t.Fatalf("exchange %d AD", i)
			}
			env, err := seal.OpenRequest(cs("x", "c2h"), xb)
			if err != nil || hx(env) != ex.RequestEnvelope {
				t.Fatalf("exchange %d open request: %v", i, err)
			}
			if f, _ := seal.Pad(env); hx(f) != ex.RequestFrame {
				t.Fatalf("exchange %d request frame", i)
			}
			if want := hx(mustDecode(t, ex.RequestHeaderJSON)); hx(env[2:2+binary.BigEndian.Uint16(env)]) != want {
				t.Fatalf("exchange %d request header", i)
			}
			if _, body, err := seal.DecodeRequestEnvelope(env); err != nil || hx(body) != ex.RequestBody {
				t.Fatalf("exchange %d request body: %v", i, err)
			}
			renv, err := seal.OpenResponse(cs("x", "h2c"), xb.SID, xb.N, mustDecode(t, ex.Response))
			if err != nil || hx(renv) != ex.ResponseEnvelope {
				t.Fatalf("exchange %d open response: %v", i, err)
			}
			if f, _ := seal.Pad(renv); hx(f) != ex.ResponseFrame {
				t.Fatalf("exchange %d response frame", i)
			}
			if _, body, err := seal.DecodeResponseEnvelope(renv); err != nil || hx(body) != ex.ResponseBody {
				t.Fatalf("exchange %d response body: %v", i, err)
			}
		}
	})

	t.Run("padding", func(t *testing.T) {
		for _, p := range vf.Padding {
			content := bytes.Repeat(mustDecode(t, p.ContentRepeat), p.ContentLength)
			frame, err := seal.Pad(content)
			if err != nil || len(frame) != p.PaddedLength {
				t.Fatalf("pad %d: %v", p.ContentLength, err)
			}
			if sum := sha256.Sum256(frame); hx(sum[:]) != p.PaddedSHA256 {
				t.Fatalf("pad %d sha256", p.ContentLength)
			}
			if p.Padded != "" && hx(frame) != p.Padded {
				t.Fatalf("pad %d bytes", p.ContentLength)
			}
		}
	})

	t.Run("chunks", func(t *testing.T) {
		for _, c := range vf.Chunks {
			got, err := seal.NewChunkReader(bytes.NewReader(mustDecode(t, c.Chunk)), 0).ReadChunk()
			if err != nil || hx(got) != c.Payload {
				t.Fatalf("chunk: %v", err)
			}
		}
	})

	t.Run("e stream", func(t *testing.T) {
		r := seal.NewChunkReader(bytes.NewReader(mustDecode(t, vf.E.Stream)), 0)
		first, err := r.ReadChunk()
		if err != nil || hx(first) != states["e"].vec.Msg2 {
			t.Fatalf("first chunk is not message 2: %v", err)
		}
		h2c := cs("e", "h2c")
		for i, ev := range vf.E.Events {
			c, err := r.ReadChunk()
			if err != nil || hx(c) != ev.Ciphertext {
				t.Fatalf("event %d chunk: %v", i, err)
			}
			if ch, _ := seal.AppendChunk(nil, c); hx(ch) != ev.Chunk {
				t.Fatalf("event %d chunk framing", i)
			}
			got, err := seal.OpenEvent(h2c, c)
			if err != nil || hx(got) != ev.Content {
				t.Fatalf("event %d: %v", i, err)
			}
			if f, _ := seal.Pad(got); hx(f) != ev.Frame {
				t.Fatalf("event %d frame", i)
			}
		}
		if _, err := r.ReadChunk(); err != io.EOF {
			t.Fatalf("stream has trailing data: %v", err)
		}
	})

	t.Run("c", func(t *testing.T) {
		dec := map[string]*noise.CipherState{"c2h": cs("c", "c2h"), "h2c": cs("c", "h2c")}
		for i, m := range vf.C {
			d := dec[m.Direction]
			if d.Nonce() != m.Counter {
				t.Fatalf("message %d counter", i)
			}
			pt, err := d.Decrypt(nil, nil, mustDecode(t, m.Ciphertext))
			if err != nil || hx(pt) != m.Plaintext {
				t.Fatalf("message %d decrypt: %v", i, err)
			}
			msg, err := seal.DecodeCallMessage(pt)
			if err != nil {
				t.Fatalf("message %d decode: %v", i, err)
			}
			switch m.Type {
			case "control":
				if msg.Type != seal.CallControl || m.JSON == nil || hx(msg.Control) != *m.JSON {
					t.Fatalf("message %d control", i)
				}
			case "audio":
				if msg.Type != seal.CallAudio || m.Seq == nil || m.Audio == nil || msg.Seq != *m.Seq || hx(msg.Audio) != *m.Audio {
					t.Fatalf("message %d audio", i)
				}
			default:
				t.Fatalf("message %d type %q", i, m.Type)
			}
		}
	})
}
