package noise

import (
	"crypto/hmac"
	"crypto/sha256"
)

// ProtocolName is the full Noise protocol name; it seeds the handshake hash,
// so both ends must agree on it byte for byte.
const ProtocolName = "Noise_IK_25519_AESGCM_SHA256"

// symmetricState is the Noise SymmetricState: chaining key, handshake hash
// and the (possibly not yet keyed) handshake cipher.
type symmetricState struct {
	ck [HashLen]byte
	h  [HashLen]byte
	cs *CipherState // nil until the first MixKey
}

func newSymmetricState() *symmetricState {
	var s symmetricState
	// The name is shorter than HASHLEN, so it is zero-padded rather than
	// hashed (spec 5.2, InitializeSymmetric).
	if len(ProtocolName) <= HashLen {
		copy(s.h[:], ProtocolName)
	} else {
		s.h = sha256.Sum256([]byte(ProtocolName))
	}
	s.ck = s.h
	return &s
}

// hkdf is the Noise HKDF (spec 4.3): HMAC-SHA256 based, no salt/info split,
// returning two HASHLEN outputs. It is not RFC 5869's API shape, which is
// why crypto/hkdf is not used.
func hkdf(chainingKey, ikm []byte) (out1, out2 [HashLen]byte) {
	mac := hmac.New(sha256.New, chainingKey)
	mac.Write(ikm)
	temp := mac.Sum(nil)

	mac = hmac.New(sha256.New, temp)
	mac.Write([]byte{0x01})
	copy(out1[:], mac.Sum(nil))

	mac = hmac.New(sha256.New, temp)
	mac.Write(out1[:])
	mac.Write([]byte{0x02})
	copy(out2[:], mac.Sum(nil))
	return out1, out2
}

func (s *symmetricState) mixKey(ikm []byte) error {
	ck, tempK := hkdf(s.ck[:], ikm)
	s.ck = ck
	cs, err := newCipherState(tempK[:])
	if err != nil {
		return err
	}
	s.cs = cs
	return nil
}

func (s *symmetricState) mixHash(data []byte) {
	h := sha256.New()
	h.Write(s.h[:])
	h.Write(data)
	h.Sum(s.h[:0])
}

// encryptAndHash appends the encryption of plaintext to dst. Before the
// first MixKey there is no key and the plaintext is sent as is (spec 5.1).
func (s *symmetricState) encryptAndHash(dst, plaintext []byte) ([]byte, error) {
	start := len(dst)
	var err error
	if s.cs == nil {
		dst = append(dst, plaintext...)
	} else {
		dst, err = s.cs.Encrypt(dst, s.h[:], plaintext)
		if err != nil {
			return nil, err
		}
	}
	s.mixHash(dst[start:])
	return dst, nil
}

func (s *symmetricState) decryptAndHash(ciphertext []byte) ([]byte, error) {
	var plaintext []byte
	if s.cs == nil {
		plaintext = append([]byte(nil), ciphertext...)
	} else {
		var err error
		plaintext, err = s.cs.Decrypt(nil, s.h[:], ciphertext)
		if err != nil {
			return nil, err
		}
	}
	s.mixHash(ciphertext)
	return plaintext, nil
}

func (s *symmetricState) split() (*CipherState, *CipherState, error) {
	k1, k2 := hkdf(s.ck[:], nil)
	c1, err := newCipherState(k1[:])
	if err != nil {
		return nil, nil, err
	}
	c2, err := newCipherState(k2[:])
	if err != nil {
		return nil, nil, err
	}
	return c1, c2, nil
}
