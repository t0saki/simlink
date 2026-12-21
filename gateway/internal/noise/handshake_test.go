package noise

import (
	"bytes"
	"encoding/hex"
	"errors"
	"testing"
)

func genKP(t testing.TB) KeyPair {
	t.Helper()
	kp, err := GenerateKeyPair()
	if err != nil {
		t.Fatal(err)
	}
	return kp
}

type pair struct {
	ini, resp *HandshakeState
}

func newPair(t testing.TB, iniStatic, respStatic KeyPair, iniPrologue, respPrologue string) pair {
	t.Helper()
	ini, err := NewHandshake(Initiator, Config{Prologue: []byte(iniPrologue), Static: iniStatic, RemoteStatic: respStatic.Public})
	if err != nil {
		t.Fatal(err)
	}
	resp, err := NewHandshake(Responder, Config{Prologue: []byte(respPrologue), Static: respStatic})
	if err != nil {
		t.Fatal(err)
	}
	return pair{ini, resp}
}

func TestHandshakeRoundTrip(t *testing.T) {
	iniS, respS := genKP(t), genKP(t)
	p := newPair(t, iniS, respS, "simlink/1/x", "simlink/1/x")

	msg1, err := p.ini.WriteMessage(nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(msg1) != msg1MinLen {
		t.Fatalf("empty-payload message 1 is %d bytes, want %d", len(msg1), msg1MinLen)
	}
	if _, ok := p.resp.PeerStatic(); ok {
		t.Fatal("responder knows a peer before reading message 1")
	}
	payload, err := p.resp.ReadMessage(msg1)
	if err != nil {
		t.Fatal(err)
	}
	if len(payload) != 0 {
		t.Fatalf("payload = %x", payload)
	}
	peer, ok := p.resp.PeerStatic()
	if !ok || peer != iniS.Public {
		t.Fatal("responder did not learn the initiator's key")
	}
	if _, _, err := p.resp.Split(); !errors.Is(err, ErrHandshakeIncomplete) {
		t.Fatalf("Split mid-handshake: %v", err)
	}

	reply := []byte(`{"sid":"0011223344556677","ttl":43200}`)
	msg2, err := p.resp.WriteMessage(reply)
	if err != nil {
		t.Fatal(err)
	}
	got, err := p.ini.ReadMessage(msg2)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, reply) {
		t.Fatalf("reply = %q", got)
	}
	if !p.ini.Complete() || !p.resp.Complete() {
		t.Fatal("not complete")
	}
	if !bytes.Equal(p.ini.HandshakeHash(), p.resp.HandshakeHash()) {
		t.Fatal("hash mismatch")
	}

	ic2h, ih2c, err := p.ini.Split()
	if err != nil {
		t.Fatal(err)
	}
	rc2h, rh2c, err := p.resp.Split()
	if err != nil {
		t.Fatal(err)
	}
	for i := range 3 {
		ct, _ := ic2h.Encrypt(nil, nil, []byte{byte(i)})
		if pt, err := rc2h.Decrypt(nil, nil, ct); err != nil || pt[0] != byte(i) {
			t.Fatalf("c2h %d: %v", i, err)
		}
		ct, _ = rh2c.Encrypt(nil, []byte("ad"), []byte{byte(i)})
		if pt, err := ih2c.Decrypt(nil, []byte("ad"), ct); err != nil || pt[0] != byte(i) {
			t.Fatalf("h2c %d: %v", i, err)
		}
	}
	// The two directions use different keys.
	a, _ := ic2h.EncryptWithNonce(nil, 100, nil, []byte("x"))
	b, _ := rh2c.EncryptWithNonce(nil, 100, nil, []byte("x"))
	if bytes.Equal(a, b) {
		t.Fatal("c2h and h2c share a key")
	}
}

// TestResponderRejectsUnknownDevice shows the device-lookup flow: the
// responder reads message 1, inspects the key and drops the state.
func TestResponderRejectsUnknownDevice(t *testing.T) {
	known := genKP(t)
	stranger := genKP(t)
	respS := genKP(t)
	allowed := map[PublicKey]bool{known.Public: true}

	for _, tc := range []struct {
		name   string
		dev    KeyPair
		accept bool
	}{
		{"known", known, true},
		{"unknown", stranger, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := newPair(t, tc.dev, respS, "simlink/1/e", "simlink/1/e")
			msg1, err := p.ini.WriteMessage(nil)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := p.resp.ReadMessage(msg1); err != nil {
				t.Fatal(err)
			}
			peer, _ := p.resp.PeerStatic()
			if allowed[peer] != tc.accept {
				t.Fatalf("lookup for %s = %v", tc.name, allowed[peer])
			}
			if !tc.accept {
				// Nothing was sent back; the initiator is still waiting and
				// cannot derive transport keys.
				if _, _, err := p.ini.Split(); !errors.Is(err, ErrHandshakeIncomplete) {
					t.Fatalf("initiator split: %v", err)
				}
				return
			}
			msg2, err := p.resp.WriteMessage(nil)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := p.ini.ReadMessage(msg2); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestHandshakeFailures(t *testing.T) {
	respS := genKP(t)
	tests := []struct {
		name    string
		run     func(t *testing.T) error
		wantErr error
	}{
		{
			name: "prologue mismatch (channel confusion)",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "simlink/1/x", "simlink/1/e")
				msg1, _ := p.ini.WriteMessage(nil)
				_, err := p.resp.ReadMessage(msg1)
				return err
			},
			wantErr: ErrDecrypt,
		},
		{
			name: "initiator targets another responder",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), genKP(t), "p", "p")
				other, _ := NewHandshake(Responder, Config{Prologue: []byte("p"), Static: respS})
				msg1, _ := p.ini.WriteMessage(nil)
				_, err := other.ReadMessage(msg1)
				return err
			},
			wantErr: ErrDecrypt,
		},
		{
			name: "tampered message 1 static key",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				msg1, _ := p.ini.WriteMessage([]byte("hello"))
				msg1[DHLen+3] ^= 1
				_, err := p.resp.ReadMessage(msg1)
				return err
			},
			wantErr: ErrDecrypt,
		},
		{
			name: "tampered message 1 payload",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				msg1, _ := p.ini.WriteMessage([]byte("hello"))
				msg1[len(msg1)-1] ^= 1
				_, err := p.resp.ReadMessage(msg1)
				if _, ok := p.resp.PeerStatic(); ok {
					t.Error("unauthenticated key exposed via PeerStatic")
				}
				return err
			},
			wantErr: ErrDecrypt,
		},
		{
			name: "tampered message 2",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				msg1, _ := p.ini.WriteMessage(nil)
				if _, err := p.resp.ReadMessage(msg1); err != nil {
					return err
				}
				msg2, _ := p.resp.WriteMessage(nil)
				msg2[5] ^= 0x80
				_, err := p.ini.ReadMessage(msg2)
				return err
			},
			wantErr: ErrDecrypt,
		},
		{
			name: "short message 1",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				_, err := p.resp.ReadMessage(make([]byte, msg1MinLen-1))
				return err
			},
			wantErr: ErrShortMessage,
		},
		{
			name: "short message 2",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				if _, err := p.ini.WriteMessage(nil); err != nil {
					return err
				}
				_, err := p.ini.ReadMessage(make([]byte, msg2MinLen-1))
				return err
			},
			wantErr: ErrShortMessage,
		},
		{
			name: "oversized message",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				_, err := p.resp.ReadMessage(make([]byte, MaxHandshakeLen+1))
				return err
			},
			wantErr: ErrMessageTooLong,
		},
		{
			name: "oversized payload",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				_, err := p.ini.WriteMessage(make([]byte, MaxMsg1PayloadLen+1))
				return err
			},
			wantErr: ErrMessageTooLong,
		},
		{
			name: "low-order ephemeral (all zero point)",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				_, err := p.resp.ReadMessage(make([]byte, msg1MinLen))
				return err
			},
			wantErr: nil, // any error; checked below
		},
		{
			name: "responder writes first",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				_, err := p.resp.WriteMessage(nil)
				return err
			},
			wantErr: ErrWrongTurn,
		},
		{
			name: "initiator reads first",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				_, err := p.ini.ReadMessage(make([]byte, 200))
				return err
			},
			wantErr: ErrWrongTurn,
		},
		{
			name: "write after completion",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				msg1, _ := p.ini.WriteMessage(nil)
				if _, err := p.resp.ReadMessage(msg1); err != nil {
					return err
				}
				msg2, _ := p.resp.WriteMessage(nil)
				if _, err := p.ini.ReadMessage(msg2); err != nil {
					return err
				}
				_, err := p.ini.WriteMessage(nil)
				return err
			},
			wantErr: ErrWrongTurn,
		},
		{
			name: "use after failure",
			run: func(t *testing.T) error {
				p := newPair(t, genKP(t), respS, "p", "p")
				msg1, _ := p.ini.WriteMessage(nil)
				bad := bytes.Clone(msg1)
				bad[len(bad)-1] ^= 1
				if _, err := p.resp.ReadMessage(bad); err == nil {
					t.Fatal("tampered message accepted")
				}
				_, err := p.resp.ReadMessage(msg1)
				return err
			},
			wantErr: ErrHandshakeFailed,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			err := tc.run(t)
			if err == nil {
				t.Fatal("expected an error")
			}
			if tc.wantErr != nil && !errors.Is(err, tc.wantErr) {
				t.Fatalf("err = %v, want %v", err, tc.wantErr)
			}
		})
	}
}

func TestNewHandshakeValidation(t *testing.T) {
	kp := genKP(t)
	bad := kp
	bad.Public[0] ^= 1
	tests := []struct {
		name string
		role Role
		cfg  Config
	}{
		{"bad role", Role(9), Config{Static: kp, RemoteStatic: kp.Public}},
		{"initiator without remote", Initiator, Config{Static: kp}},
		{"inconsistent static", Responder, Config{Static: bad}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := NewHandshake(tc.role, tc.cfg); err == nil {
				t.Fatal("expected an error")
			}
		})
	}
}

func TestEphemeralSourceFailure(t *testing.T) {
	kp := genKP(t)
	hs, err := NewHandshake(Initiator, Config{Static: kp, RemoteStatic: genKP(t).Public, Random: bytes.NewReader(make([]byte, 10))})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := hs.WriteMessage(nil); err == nil {
		t.Fatal("short random source accepted")
	}
	if _, err := hs.WriteMessage(nil); !errors.Is(err, ErrHandshakeFailed) {
		t.Fatalf("second write: %v", err)
	}
}

func TestKeys(t *testing.T) {
	kp := genKP(t)
	again, err := NewKeyPair(kp.Private[:])
	if err != nil || again != kp {
		t.Fatalf("NewKeyPair round trip: %v", err)
	}
	if _, err := NewKeyPair(make([]byte, 31)); err == nil {
		t.Fatal("31-byte private key accepted")
	}
	if _, err := ParsePublicKey(make([]byte, 33)); err == nil {
		t.Fatal("33-byte public key accepted")
	}
	pk, err := ParsePublicKey(kp.Public[:])
	if err != nil || pk != kp.Public {
		t.Fatal("ParsePublicKey round trip")
	}
	if a, b := genKP(t), genKP(t); a.Private == b.Private {
		t.Fatal("GenerateKeyPair repeated a key")
	}
	// RFC 7748 6.1 test vector (Alice's key pair).
	alice := mustKeyPair(t, "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a")
	if want := "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"; hex.EncodeToString(alice.Public[:]) != want {
		t.Fatalf("public = %x", alice.Public)
	}
}

func FuzzResponderReadMessage(f *testing.F) {
	respS, err := NewKeyPair(bytes.Repeat([]byte{7}, 32))
	if err != nil {
		f.Fatal(err)
	}
	iniS, _ := NewKeyPair(bytes.Repeat([]byte{9}, 32))
	ini, _ := NewHandshake(Initiator, Config{Prologue: []byte("f"), Static: iniS, RemoteStatic: respS.Public})
	msg1, _ := ini.WriteMessage([]byte("seed"))
	f.Add(msg1)
	f.Add([]byte{})
	f.Add(make([]byte, msg1MinLen))
	f.Fuzz(func(t *testing.T, msg []byte) {
		hs, err := NewHandshake(Responder, Config{Prologue: []byte("f"), Static: respS})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := hs.ReadMessage(msg); err != nil {
			if _, ok := hs.PeerStatic(); ok {
				t.Fatal("peer key exposed after a failed read")
			}
		}
	})
}
