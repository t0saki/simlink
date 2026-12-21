package noise

import "sync"

// ReplayWindowSize is the number of most recent nonces a ReplayWindow
// remembers (docs/transport.md 4.4: a 4096-wide bitmap).
const ReplayWindowSize = 4096

const (
	replayBlockBits = 64
	// One spare block so the full window never aliases with the block that
	// is being cleared when the window slides (RFC 6479 layout, as WireGuard).
	replayRingBlocks = ReplayWindowSize/replayBlockBits + 1
)

// ReplayWindow rejects explicit nonces that were already accepted or that
// fall behind the window. With the highest accepted nonce top, the window
// is [top-4095, top]: anything newer is accepted, anything older rejected.
//
// Usage on the receive path: Check before decrypting (cheap early reject),
// then Accept only after the AEAD has authenticated the message. Marking
// before authentication would let a forger slide the window forward and
// starve real requests. Accept re-checks atomically, so two concurrent
// requests carrying the same nonce cannot both be accepted.
//
// The zero value is an empty window ready for use; it is safe for
// concurrent use.
type ReplayWindow struct {
	mu   sync.Mutex
	any  bool   // whether any nonce has been accepted yet
	top  uint64 // highest accepted nonce, valid when any
	ring [replayRingBlocks]uint64
}

// Check reports whether n would currently be accepted, without recording it.
func (w *ReplayWindow) Check(n uint64) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.check(n)
}

// Accept records n and reports true if it was not seen before and is not
// behind the window; it reports false (and records nothing) otherwise.
func (w *ReplayWindow) Accept(n uint64) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	if !w.check(n) {
		return false
	}
	block := n / replayBlockBits
	if !w.any || n > w.top {
		if w.any {
			// Clear the blocks the window slides over; they still hold bits
			// from nonces a full ring ago.
			cur := w.top / replayBlockBits
			steps := block - cur
			if steps > replayRingBlocks {
				steps = replayRingBlocks
			}
			for i := uint64(1); i <= steps; i++ {
				w.ring[(cur+i)%replayRingBlocks] = 0
			}
		}
		w.top, w.any = n, true
	}
	w.ring[block%replayRingBlocks] |= 1 << (n % replayBlockBits)
	return true
}

func (w *ReplayWindow) check(n uint64) bool {
	if n == MaxNonce { // reserved by Noise, never a valid message nonce
		return false
	}
	if !w.any || n > w.top {
		return true
	}
	if w.top-n >= ReplayWindowSize {
		return false
	}
	bit := uint64(1) << (n % replayBlockBits)
	return w.ring[(n/replayBlockBits)%replayRingBlocks]&bit == 0
}
