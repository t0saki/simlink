package noise

// SplitKeys exposes the raw transport keys of a completed handshake to the
// vector generator (package noise_test) so other implementations can debug
// key derivation separately from encryption. It is compiled only in tests.
func SplitKeys(hs *HandshakeState) (c2h, h2c [KeyLen]byte) {
	return hkdf(hs.ss.ck[:], nil)
}
