package noise

import (
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"errors"
	"fmt"
	"math"
)

// MaxNonce is reserved by the Noise spec (it is used by Rekey) and must never
// be used to encrypt; the last usable nonce is MaxNonce-1.
const MaxNonce = math.MaxUint64

var (
	// ErrNonceExhausted is returned once a CipherState has used every nonce.
	ErrNonceExhausted = errors.New("noise: nonce space exhausted")
	// ErrDecrypt is returned when authentication of a ciphertext fails.
	ErrDecrypt = errors.New("noise: decryption failed")
	// ErrNoKey is returned by a CipherState that was never keyed.
	ErrNoKey = errors.New("noise: cipher state has no key")
)

// CipherState is a Noise CipherState for AESGCM: a 256-bit key and a 64-bit
// counter. The 96-bit GCM nonce is 4 zero bytes followed by the counter in
// big-endian order, as the Noise spec defines for AESGCM.
//
// Encrypt and Decrypt use and advance the implicit counter; they must be
// called from one goroutine per direction (the "e" and "c" channels are
// ordered streams). EncryptWithNonce and DecryptWithNonce neither read nor
// modify the counter and are safe for concurrent use, which the "x" channel
// needs because its requests arrive concurrently and out of order.
//
// Noise limits transport messages to 65535 bytes; this type does not,
// because docs/transport.md pads sealed frames to 64 KiB buckets and beyond.
// Framing limits belong to the callers.
type CipherState struct {
	aead cipher.AEAD
	n    uint64
}

// newCipherState builds a keyed CipherState with n = 0.
func newCipherState(key []byte) (*CipherState, error) {
	if len(key) != KeyLen {
		return nil, errBadKeyLength
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, fmt.Errorf("noise: %w", err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("noise: %w", err)
	}
	return &CipherState{aead: aead}, nil
}

// NewCipherState returns a CipherState for a raw 32-byte key with the
// counter at zero. Normal code gets its CipherStates from
// HandshakeState.Split; this exists for tests and cross-checks.
func NewCipherState(key []byte) (*CipherState, error) {
	return newCipherState(key)
}

// Nonce returns the next implicit counter value.
func (c *CipherState) Nonce() uint64 { return c.n }

func nonceBytes(n uint64) [12]byte {
	var b [12]byte
	binary.BigEndian.PutUint64(b[4:], n)
	return b
}

// Encrypt seals plaintext with the implicit counter, appends the ciphertext
// and tag to dst and advances the counter.
func (c *CipherState) Encrypt(dst, ad, plaintext []byte) ([]byte, error) {
	out, err := c.EncryptWithNonce(dst, c.n, ad, plaintext)
	if err != nil {
		return nil, err
	}
	c.n++
	return out, nil
}

// Decrypt opens ciphertext with the implicit counter and appends the
// plaintext to dst. The counter advances only on success, as the spec
// requires, so a forged message does not desynchronise the stream.
func (c *CipherState) Decrypt(dst, ad, ciphertext []byte) ([]byte, error) {
	out, err := c.DecryptWithNonce(dst, c.n, ad, ciphertext)
	if err != nil {
		return nil, err
	}
	c.n++
	return out, nil
}

// EncryptWithNonce seals plaintext under the explicit nonce n and appends the
// result to dst. The caller guarantees n is never reused with this key.
func (c *CipherState) EncryptWithNonce(dst []byte, n uint64, ad, plaintext []byte) ([]byte, error) {
	if c == nil || c.aead == nil {
		return nil, ErrNoKey
	}
	if n == MaxNonce {
		return nil, ErrNonceExhausted
	}
	nonce := nonceBytes(n)
	return c.aead.Seal(dst, nonce[:], plaintext, ad), nil
}

// DecryptWithNonce opens ciphertext under the explicit nonce n and appends
// the plaintext to dst. Replay protection is the caller's job (ReplayWindow).
func (c *CipherState) DecryptWithNonce(dst []byte, n uint64, ad, ciphertext []byte) ([]byte, error) {
	if c == nil || c.aead == nil {
		return nil, ErrNoKey
	}
	if n == MaxNonce {
		return nil, ErrNonceExhausted
	}
	if len(ciphertext) < TagLen {
		return nil, ErrDecrypt
	}
	nonce := nonceBytes(n)
	out, err := c.aead.Open(dst, nonce[:], ciphertext, ad)
	if err != nil {
		return nil, ErrDecrypt
	}
	return out, nil
}
