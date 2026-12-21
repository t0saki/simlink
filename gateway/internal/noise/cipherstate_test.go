package noise

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"errors"
	"sync"
	"testing"
)

func testCipher(t testing.TB) *CipherState {
	t.Helper()
	cs, err := NewCipherState(bytes.Repeat([]byte{0x42}, KeyLen))
	if err != nil {
		t.Fatal(err)
	}
	return cs
}

// TestNonceLayout checks the AESGCM nonce against a direct GCM computation:
// 4 zero bytes then the 64-bit counter in big-endian order.
func TestNonceLayout(t *testing.T) {
	key := bytes.Repeat([]byte{0x42}, KeyLen)
	block, _ := aes.NewCipher(key)
	gcm, _ := cipher.NewGCM(block)
	for _, n := range []uint64{0, 1, 0x0102030405060708, MaxNonce - 1} {
		nonce := []byte{0, 0, 0, 0, byte(n >> 56), byte(n >> 48), byte(n >> 40), byte(n >> 32), byte(n >> 24), byte(n >> 16), byte(n >> 8), byte(n)}
		want := gcm.Seal(nil, nonce, []byte("payload"), []byte("ad"))
		got, err := testCipher(t).EncryptWithNonce(nil, n, []byte("ad"), []byte("payload"))
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(got, want) {
			t.Fatalf("n=%#x: got %x want %x", n, got, want)
		}
	}
}

func TestImplicitCounter(t *testing.T) {
	send, recv := testCipher(t), testCipher(t)
	var cts [][]byte
	for i := range 4 {
		ct, err := send.Encrypt(nil, nil, []byte{byte(i)})
		if err != nil {
			t.Fatal(err)
		}
		cts = append(cts, ct)
		// Same as encrypting with the explicit nonce i.
		if exp, _ := testCipher(t).EncryptWithNonce(nil, uint64(i), nil, []byte{byte(i)}); !bytes.Equal(exp, ct) {
			t.Fatalf("message %d differs from explicit nonce", i)
		}
	}
	if send.Nonce() != 4 {
		t.Fatalf("send nonce = %d", send.Nonce())
	}
	// Out of order fails and does not advance the receiver.
	if _, err := recv.Decrypt(nil, nil, cts[1]); !errors.Is(err, ErrDecrypt) {
		t.Fatalf("out-of-order decrypt: %v", err)
	}
	if recv.Nonce() != 0 {
		t.Fatal("failed decrypt advanced the counter")
	}
	for i, ct := range cts {
		pt, err := recv.Decrypt(nil, nil, ct)
		if err != nil || len(pt) != 1 || pt[0] != byte(i) {
			t.Fatalf("decrypt %d: %v", i, err)
		}
	}
}

func TestCipherStateErrors(t *testing.T) {
	cs := testCipher(t)
	ct, _ := cs.EncryptWithNonce(nil, 7, []byte("ad"), []byte("secret"))
	tests := []struct {
		name    string
		run     func() error
		wantErr error
	}{
		{"wrong nonce", func() error { _, err := cs.DecryptWithNonce(nil, 8, []byte("ad"), ct); return err }, ErrDecrypt},
		{"wrong ad", func() error { _, err := cs.DecryptWithNonce(nil, 7, []byte("ax"), ct); return err }, ErrDecrypt},
		{"truncated", func() error { _, err := cs.DecryptWithNonce(nil, 7, []byte("ad"), ct[:TagLen-1]); return err }, ErrDecrypt},
		{"empty", func() error { _, err := cs.DecryptWithNonce(nil, 7, nil, nil); return err }, ErrDecrypt},
		{"reserved nonce encrypt", func() error { _, err := cs.EncryptWithNonce(nil, MaxNonce, nil, nil); return err }, ErrNonceExhausted},
		{"reserved nonce decrypt", func() error { _, err := cs.DecryptWithNonce(nil, MaxNonce, nil, ct); return err }, ErrNonceExhausted},
		{"zero value", func() error { var z CipherState; _, err := z.Encrypt(nil, nil, nil); return err }, ErrNoKey},
		{"nil", func() error { var z *CipherState; _, err := z.DecryptWithNonce(nil, 0, nil, ct); return err }, ErrNoKey},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if err := tc.run(); !errors.Is(err, tc.wantErr) {
				t.Fatalf("err = %v, want %v", err, tc.wantErr)
			}
		})
	}
	if _, err := NewCipherState(make([]byte, 16)); err == nil {
		t.Fatal("16-byte key accepted")
	}
}

func TestImplicitCounterExhaustion(t *testing.T) {
	cs := testCipher(t)
	cs.n = MaxNonce - 1
	if _, err := cs.Encrypt(nil, nil, nil); err != nil {
		t.Fatalf("last usable nonce: %v", err)
	}
	if _, err := cs.Encrypt(nil, nil, nil); !errors.Is(err, ErrNonceExhausted) {
		t.Fatalf("after exhaustion: %v", err)
	}
	if cs.Nonce() != MaxNonce {
		t.Fatal("counter moved past MaxNonce")
	}
}

func TestDecryptInPlace(t *testing.T) {
	cs := testCipher(t)
	ct, _ := cs.EncryptWithNonce(nil, 1, nil, []byte("in place"))
	pt, err := cs.DecryptWithNonce(ct[:0], 1, nil, ct)
	if err != nil || string(pt) != "in place" {
		t.Fatalf("in-place decrypt: %q %v", pt, err)
	}
}

// TestExplicitNonceConcurrent exercises the x-channel pattern under -race.
func TestExplicitNonceConcurrent(t *testing.T) {
	cs := testCipher(t)
	var wg sync.WaitGroup
	for g := range 8 {
		wg.Go(func() {
			for i := range 50 {
				n := uint64(g*1000 + i)
				ct, err := cs.EncryptWithNonce(nil, n, []byte{byte(g)}, []byte("req"))
				if err != nil {
					t.Error(err)
					return
				}
				if _, err := cs.DecryptWithNonce(nil, n, []byte{byte(g)}, ct); err != nil {
					t.Error(err)
					return
				}
			}
		})
	}
	wg.Wait()
}

func TestNoiseHKDF(t *testing.T) {
	// HKDF with an empty chaining key and IKM is still deterministic and the
	// two outputs must differ; the official vectors cover exact values.
	a1, a2 := hkdf(make([]byte, HashLen), nil)
	b1, b2 := hkdf(make([]byte, HashLen), nil)
	if a1 != b1 || a2 != b2 || a1 == a2 {
		t.Fatal("hkdf outputs inconsistent")
	}
}
