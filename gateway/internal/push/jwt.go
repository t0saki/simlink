package push

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"sync"
	"time"
)

// APNs accepts a provider token for at most an hour and answers
// TooManyProviderTokenUpdates when it changes more often than every 20
// minutes (docs/api.md 5.0). Re-signing every 50 minutes stays inside both.
const (
	tokenReuse  = 50 * time.Minute
	tokenMinAge = 20 * time.Minute
)

// ParseP8Key parses the APNs auth key downloaded from the developer account
// (AuthKey_<KEYID>.p8): a PEM "PRIVATE KEY" (PKCS#8) holding a P-256 key.
// A SEC1 "EC PRIVATE KEY" is accepted too, for keys converted by hand.
func ParseP8Key(data []byte) (*ecdsa.PrivateKey, error) {
	block, _ := pem.Decode(data)
	if block == nil {
		return nil, errors.New("push: auth key is not PEM (expected the .p8 file from the developer account)")
	}
	var (
		parsed any
		err    error
	)
	switch block.Type {
	case "PRIVATE KEY":
		parsed, err = x509.ParsePKCS8PrivateKey(block.Bytes)
	case "EC PRIVATE KEY":
		parsed, err = x509.ParseECPrivateKey(block.Bytes)
	default:
		return nil, fmt.Errorf("push: auth key has PEM type %q, expected PRIVATE KEY", block.Type)
	}
	if err != nil {
		// The parser's message describes structure, never key material.
		return nil, fmt.Errorf("push: auth key: %w", err)
	}
	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok || key.Curve != elliptic.P256() {
		return nil, errors.New("push: auth key is not a P-256 EC key")
	}
	return key, nil
}

// signProviderToken builds the APNs provider token: an ES256 JWS with header
// {"alg":"ES256","kid":keyID} and claims {"iss":teamID,"iat":<unix s>}. JWS
// wants the raw 64-byte r‖s signature, not the DER that most tools emit, and
// all three segments are unpadded base64url.
func signProviderToken(key *ecdsa.PrivateKey, keyID, teamID string, iat time.Time) (string, error) {
	header, err := json.Marshal(struct {
		Alg string `json:"alg"`
		Kid string `json:"kid"`
	}{"ES256", keyID})
	if err != nil {
		return "", err
	}
	claims, err := json.Marshal(struct {
		Iss string `json:"iss"`
		Iat int64  `json:"iat"`
	}{teamID, iat.Unix()})
	if err != nil {
		return "", err
	}
	b64 := base64.RawURLEncoding
	signingInput := b64.EncodeToString(header) + "." + b64.EncodeToString(claims)
	digest := sha256.Sum256([]byte(signingInput))
	r, s, err := ecdsa.Sign(rand.Reader, key, digest[:])
	if err != nil {
		return "", fmt.Errorf("push: sign provider token: %w", err)
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return signingInput + "." + b64.EncodeToString(sig), nil
}

// providerToken caches the signed JWT so every push reuses it for
// tokenReuse, and re-signs early only when APNs calls it expired and it is
// old enough that a new one will not be rejected as too frequent.
type providerToken struct {
	key    *ecdsa.PrivateKey
	keyID  string
	teamID string
	clock  func() time.Time

	mu     sync.Mutex
	jwt    string
	issued time.Time
	signed int // how many tokens were signed; lets tests observe reuse
}

// get returns the current token, signing a new one when there is none, it
// has been in use for tokenReuse, or the clock went backwards past its iat
// (APNs would then judge it by a time we can no longer reason about).
func (p *providerToken) get() (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	now := p.clock()
	if p.jwt != "" {
		age := now.Sub(p.issued)
		if age >= 0 && age < tokenReuse {
			return p.jwt, nil
		}
	}
	jwt, err := signProviderToken(p.key, p.keyID, p.teamID, now)
	if err != nil {
		return "", err
	}
	p.jwt, p.issued = jwt, now
	p.signed++
	return jwt, nil
}

// expired handles 403 ExpiredProviderToken for the token that was used. It
// reports whether the next get will return a different token, i.e. whether
// an immediate retry can succeed. A token younger than tokenMinAge is kept:
// replacing it would earn TooManyProviderTokenUpdates, and APNs calling a
// fresh token expired almost always means the host clock is wrong.
func (p *providerToken) expired(used string) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.jwt != used {
		// Another request already caused a refresh.
		return true
	}
	age := p.clock().Sub(p.issued)
	if age >= tokenMinAge || age < 0 {
		p.jwt = ""
		return true
	}
	return false
}

func (p *providerToken) signedCount() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.signed
}
