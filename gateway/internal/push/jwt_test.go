package push

import (
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"math/big"
	"strings"
	"testing"
	"time"
)

// verifyJWT checks an ES256 provider token against pub and returns its
// decoded header and claims.
func verifyJWT(t *testing.T, jwt string, pub *ecdsa.PublicKey) (header, claims map[string]any) {
	t.Helper()
	parts := strings.Split(jwt, ".")
	if len(parts) != 3 {
		t.Fatalf("JWT has %d segments", len(parts))
	}
	for _, p := range parts {
		if strings.ContainsAny(p, "=+/") {
			t.Fatalf("segment %q is not unpadded base64url", p)
		}
	}
	dec := func(s string) []byte {
		b, err := base64.RawURLEncoding.DecodeString(s)
		if err != nil {
			t.Fatalf("segment not base64url: %v", err)
		}
		return b
	}
	if err := json.Unmarshal(dec(parts[0]), &header); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(dec(parts[1]), &claims); err != nil {
		t.Fatal(err)
	}
	sig := dec(parts[2])
	if len(sig) != 64 {
		t.Fatalf("signature is %d bytes, want raw r||s of 64", len(sig))
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	r, s := new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])
	if !ecdsa.Verify(pub, digest[:], r, s) {
		t.Fatal("JWT signature does not verify")
	}
	return header, claims
}

func TestSignProviderToken(t *testing.T) {
	key, _ := testKey(t)
	iat := time.Unix(1797741300, 0)
	jwt, err := signProviderToken(key, "KEYID12345", "TEAMID6789", iat)
	if err != nil {
		t.Fatal(err)
	}
	header, claims := verifyJWT(t, jwt, &key.PublicKey)
	if len(header) != 2 || header["alg"] != "ES256" || header["kid"] != "KEYID12345" {
		t.Errorf("header = %v", header)
	}
	if len(claims) != 2 || claims["iss"] != "TEAMID6789" || claims["iat"] != float64(1797741300) {
		t.Errorf("claims = %v", claims)
	}
}

func TestParseP8Key(t *testing.T) {
	_, pkcs8 := testKey(t)

	ecKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	sec1DER, _ := x509.MarshalECPrivateKey(ecKey)
	sec1 := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: sec1DER})

	p384, _ := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	p384DER, _ := x509.MarshalPKCS8PrivateKey(p384)
	p384PEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: p384DER})

	_, edKey, _ := ed25519.GenerateKey(rand.Reader)
	edDER, _ := x509.MarshalPKCS8PrivateKey(edKey)
	edPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: edDER})

	x25519, _ := ecdh.X25519().GenerateKey(rand.Reader)
	xDER, _ := x509.MarshalPKCS8PrivateKey(x25519)
	xPEM := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: xDER})

	tests := []struct {
		name string
		in   []byte
		ok   bool
	}{
		{"pkcs8 p256", pkcs8, true},
		{"pkcs8 without trailing newline", []byte(strings.TrimSpace(string(pkcs8))), true},
		{"sec1 p256", sec1, true},
		{"p384", p384PEM, false},
		{"ed25519", edPEM, false},
		{"x25519", xPEM, false},
		{"not pem", []byte("hello"), false},
		{"empty", nil, false},
		{"wrong pem type", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte{1}}), false},
		{"garbage der", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: []byte{1, 2, 3}}), false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := ParseP8Key(tt.in)
			if (err == nil) != tt.ok {
				t.Fatalf("err = %v, want ok=%v", err, tt.ok)
			}
		})
	}
}

func TestProviderTokenReuse(t *testing.T) {
	key, _ := testKey(t)
	clock := newFakeClock()
	p := &providerToken{key: key, keyID: "K", teamID: "T", clock: clock.Now}

	first, err := p.get()
	if err != nil {
		t.Fatal(err)
	}
	t0 := clock.Now()
	steps := []struct {
		at      time.Duration // since the first token
		newOne  bool
		comment string
	}{
		{time.Minute, false, "reused"},
		{49*time.Minute + 59*time.Second, false, "still inside 50 minutes"},
		{50 * time.Minute, true, "re-signed at 50 minutes"},
		{60 * time.Minute, false, "second token reused"},
	}
	prev := first
	for _, s := range steps {
		clock.mu.Lock()
		clock.now = t0.Add(s.at)
		clock.mu.Unlock()
		got, err := p.get()
		if err != nil {
			t.Fatal(err)
		}
		if (got != prev) != s.newOne {
			t.Fatalf("at +%v: new token = %v, want %v (%s)", s.at, got != prev, s.newOne, s.comment)
		}
		if s.newOne {
			_, claims := verifyJWT(t, got, &key.PublicKey)
			if claims["iat"] != float64(t0.Add(s.at).Unix()) {
				t.Fatalf("iat = %v", claims["iat"])
			}
		}
		prev = got
	}
	if p.signedCount() != 2 {
		t.Fatalf("signed %d tokens, want 2", p.signedCount())
	}
}

func TestProviderTokenExpired(t *testing.T) {
	key, _ := testKey(t)
	tests := []struct {
		name    string
		age     time.Duration
		refresh bool
	}{
		{"young token kept (clock problem, not age)", 5 * time.Minute, false},
		{"just under 20 minutes kept", 20*time.Minute - time.Second, false},
		{"20 minutes refreshed", 20 * time.Minute, true},
		{"45 minutes refreshed", 45 * time.Minute, true},
		{"clock went backwards refreshed", -10 * time.Minute, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			clock := newFakeClock()
			p := &providerToken{key: key, keyID: "K", teamID: "T", clock: clock.Now}
			used, err := p.get()
			if err != nil {
				t.Fatal(err)
			}
			clock.Advance(tt.age)
			if got := p.expired(used); got != tt.refresh {
				t.Fatalf("expired() = %v, want %v", got, tt.refresh)
			}
			next, err := p.get()
			if err != nil {
				t.Fatal(err)
			}
			if (next != used) != tt.refresh {
				t.Fatalf("token changed = %v, want %v", next != used, tt.refresh)
			}
			// A second report about the stale token must not cause another
			// signature: the refresh already happened.
			if tt.refresh {
				if !p.expired(used) {
					t.Fatal("stale token report after refresh should allow a retry")
				}
				again, _ := p.get()
				if again != next || p.signedCount() != 2 {
					t.Fatalf("refreshed twice (signed %d)", p.signedCount())
				}
			}
		})
	}
}
