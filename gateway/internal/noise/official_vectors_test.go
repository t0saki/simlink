package noise

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"os"
	"testing"
)

// officialVector is the cacophony/snow vector format, reduced to the fields
// an IK handshake without PSKs uses.
type officialVector struct {
	Source           string `json:"source"`
	ProtocolName     string `json:"protocol_name"`
	InitPrologue     string `json:"init_prologue"`
	InitStatic       string `json:"init_static"`
	InitEphemeral    string `json:"init_ephemeral"`
	InitRemoteStatic string `json:"init_remote_static"`
	RespPrologue     string `json:"resp_prologue"`
	RespStatic       string `json:"resp_static"`
	RespEphemeral    string `json:"resp_ephemeral"`
	HandshakeHash    string `json:"handshake_hash"`
	Messages         []struct {
		Payload    string `json:"payload"`
		Ciphertext string `json:"ciphertext"`
	} `json:"messages"`
}

func mustHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatalf("bad hex %q: %v", s, err)
	}
	return b
}

func mustKeyPair(t *testing.T, privHex string) KeyPair {
	t.Helper()
	kp, err := NewKeyPair(mustHex(t, privHex))
	if err != nil {
		t.Fatal(err)
	}
	return kp
}

// TestOfficialVectors drives both roles with the vectors' fixed ephemeral
// keys and compares every handshake message and transport ciphertext.
func TestOfficialVectors(t *testing.T) {
	raw, err := os.ReadFile("testdata/official-vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Vectors []officialVector `json:"vectors"`
	}
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	if len(file.Vectors) < 2 {
		t.Fatalf("expected the cacophony and snow vectors, got %d", len(file.Vectors))
	}
	for _, v := range file.Vectors {
		t.Run(v.Source, func(t *testing.T) {
			if v.ProtocolName != ProtocolName {
				t.Fatalf("vector is for %q", v.ProtocolName)
			}
			respStatic := mustKeyPair(t, v.RespStatic)
			remote, err := ParsePublicKey(mustHex(t, v.InitRemoteStatic))
			if err != nil {
				t.Fatal(err)
			}
			if remote != respStatic.Public {
				t.Fatal("init_remote_static does not match resp_static")
			}
			ini, err := NewHandshake(Initiator, Config{
				Prologue:     mustHex(t, v.InitPrologue),
				Static:       mustKeyPair(t, v.InitStatic),
				RemoteStatic: remote,
				Random:       bytes.NewReader(mustHex(t, v.InitEphemeral)),
			})
			if err != nil {
				t.Fatal(err)
			}
			resp, err := NewHandshake(Responder, Config{
				Prologue: mustHex(t, v.RespPrologue),
				Static:   respStatic,
				Random:   bytes.NewReader(mustHex(t, v.RespEphemeral)),
			})
			if err != nil {
				t.Fatal(err)
			}
			if len(v.Messages) < 4 {
				t.Fatalf("vector has only %d messages", len(v.Messages))
			}

			// Message 1: initiator -> responder.
			exchange := func(name string, w, r *HandshakeState, payloadHex, ctHex string) {
				t.Helper()
				payload := mustHex(t, payloadHex)
				msg, err := w.WriteMessage(payload)
				if err != nil {
					t.Fatalf("%s write: %v", name, err)
				}
				if want := mustHex(t, ctHex); !bytes.Equal(msg, want) {
					t.Fatalf("%s ciphertext\n got %x\nwant %x", name, msg, want)
				}
				got, err := r.ReadMessage(msg)
				if err != nil {
					t.Fatalf("%s read: %v", name, err)
				}
				if !bytes.Equal(got, payload) {
					t.Fatalf("%s payload mismatch", name)
				}
			}
			exchange("message 1", ini, resp, v.Messages[0].Payload, v.Messages[0].Ciphertext)
			if peer, ok := resp.PeerStatic(); !ok || peer != mustKeyPair(t, v.InitStatic).Public {
				t.Fatal("responder did not learn the initiator's static key")
			}
			exchange("message 2", resp, ini, v.Messages[1].Payload, v.Messages[1].Ciphertext)

			if !ini.Complete() || !resp.Complete() {
				t.Fatal("handshake not complete after two messages")
			}
			if !bytes.Equal(ini.HandshakeHash(), resp.HandshakeHash()) {
				t.Fatal("handshake hashes differ between roles")
			}
			if v.HandshakeHash != "" && !bytes.Equal(ini.HandshakeHash(), mustHex(t, v.HandshakeHash)) {
				t.Fatalf("handshake hash\n got %x\nwant %s", ini.HandshakeHash(), v.HandshakeHash)
			}

			iC2H, iH2C, err := ini.Split()
			if err != nil {
				t.Fatal(err)
			}
			rC2H, rH2C, err := resp.Split()
			if err != nil {
				t.Fatal(err)
			}
			// Transport messages alternate, starting with the initiator.
			for i, m := range v.Messages[2:] {
				send, recv := iC2H, rC2H
				if i%2 == 1 {
					send, recv = rH2C, iH2C
				}
				payload := mustHex(t, m.Payload)
				ct, err := send.Encrypt(nil, nil, payload)
				if err != nil {
					t.Fatal(err)
				}
				if want := mustHex(t, m.Ciphertext); !bytes.Equal(ct, want) {
					t.Fatalf("transport %d\n got %x\nwant %x", i, ct, want)
				}
				pt, err := recv.Decrypt(nil, nil, ct)
				if err != nil {
					t.Fatalf("transport %d decrypt: %v", i, err)
				}
				if !bytes.Equal(pt, payload) {
					t.Fatalf("transport %d payload mismatch", i)
				}
			}
		})
	}
}
