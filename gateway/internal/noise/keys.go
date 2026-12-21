// Package noise implements the single Noise protocol Simlink uses between
// the phone and the home gateway: Noise_IK_25519_AESGCM_SHA256 as defined by
// the Noise Protocol Framework, revision 34 (https://noiseprotocol.org/noise.html).
//
// Only the Go standard library is used. The package deliberately supports one
// handshake pattern and one cipher suite: a smaller surface is easier to audit
// and to keep byte-for-byte compatible with the Swift implementation, which is
// checked against the shared testdata/vectors.json.
//
// Beyond the specification, CipherState also offers explicit-nonce
// encryption (for the out-of-order "x" channel, docs/transport.md 4.4) and the
// package provides a ReplayWindow for those nonces.
package noise

import (
	"crypto/ecdh"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
)

// Sizes fixed by the cipher suite.
const (
	// DHLen is the size of an X25519 public key and of a DH output.
	DHLen = 32
	// KeyLen is the size of an X25519 private key and of an AES-256 key.
	KeyLen = 32
	// HashLen is the SHA-256 output size.
	HashLen = 32
	// TagLen is the AES-GCM authentication tag size.
	TagLen = 16
)

// PublicKey is an X25519 public key.
type PublicKey [DHLen]byte

// KeyPair is an X25519 static or ephemeral key pair.
type KeyPair struct {
	Private [KeyLen]byte
	Public  PublicKey
}

var errBadKeyLength = errors.New("noise: key must be 32 bytes")

// GenerateKeyPair returns a fresh key pair drawn from crypto/rand.
func GenerateKeyPair() (KeyPair, error) {
	return generateKeyPair(rand.Reader)
}

// generateKeyPair reads the 32-byte private scalar from r. The handshake uses
// it with an injectable reader so that test vectors can pin ephemeral keys;
// X25519 clamps the scalar itself, so any 32 bytes are a valid private key.
func generateKeyPair(r io.Reader) (KeyPair, error) {
	var priv [KeyLen]byte
	if _, err := io.ReadFull(r, priv[:]); err != nil {
		return KeyPair{}, fmt.Errorf("noise: reading random key: %w", err)
	}
	return NewKeyPair(priv[:])
}

// NewKeyPair derives the key pair for a stored 32-byte private key.
func NewKeyPair(private []byte) (KeyPair, error) {
	if len(private) != KeyLen {
		return KeyPair{}, errBadKeyLength
	}
	k, err := ecdh.X25519().NewPrivateKey(private)
	if err != nil {
		return KeyPair{}, fmt.Errorf("noise: invalid private key: %w", err)
	}
	var kp KeyPair
	copy(kp.Private[:], private)
	copy(kp.Public[:], k.PublicKey().Bytes())
	return kp, nil
}

// ParsePublicKey validates the length of a peer's public key. Whether the
// point is usable is only known once DH is attempted: low-order points make DH
// fail (see dh), which aborts the handshake.
func ParsePublicKey(b []byte) (PublicKey, error) {
	var pk PublicKey
	if len(b) != DHLen {
		return pk, errBadKeyLength
	}
	copy(pk[:], b)
	return pk, nil
}

// dh performs X25519. crypto/ecdh rejects an all-zero shared secret, which
// is what a low-order peer point produces; the Noise spec allows rejecting
// such keys and doing so prevents a peer from forcing a known key.
func dh(kp KeyPair, peer PublicKey) ([]byte, error) {
	curve := ecdh.X25519()
	priv, err := curve.NewPrivateKey(kp.Private[:])
	if err != nil {
		return nil, fmt.Errorf("noise: invalid private key: %w", err)
	}
	pub, err := curve.NewPublicKey(peer[:])
	if err != nil {
		return nil, fmt.Errorf("noise: invalid public key: %w", err)
	}
	out, err := priv.ECDH(pub)
	if err != nil {
		return nil, fmt.Errorf("noise: DH failed: %w", err)
	}
	return out, nil
}
