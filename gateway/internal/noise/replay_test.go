package noise

import (
	"sync"
	"sync/atomic"
	"testing"
)

func TestReplayWindowSequence(t *testing.T) {
	type op struct {
		n    uint64
		want bool
	}
	const W = ReplayWindowSize
	tests := []struct {
		name string
		ops  []op
	}{
		{"zero first then duplicate", []op{{0, true}, {0, false}, {1, true}, {1, false}}},
		{"first nonce large", []op{{1 << 40, true}, {1<<40 - 1, true}, {1<<40 - W, false}, {1<<40 - W + 1, true}}},
		{"out of order within window", []op{{10, true}, {5, true}, {7, true}, {5, false}, {6, true}, {10, false}, {11, true}}},
		{"oldest edge of window", []op{{W, true}, {1, true}, {0, false}, {1, false}}},
		{"exactly window-1 behind", []op{{W - 1, true}, {0, true}, {0, false}}},
		{"just behind window after slide", []op{{0, true}, {W, true}, {0, false}, {1, true}}},
		{"jump exactly one window clears", []op{{100, true}, {100 + W, true}, {100, false}, {101, true}, {101, false}, {100 + W, false}}},
		{"huge jump clears whole ring", []op{{5, true}, {6, true}, {1 << 50, true}, {1<<50 - 1, true}, {1<<50 - 64, true}, {5, false}}},
		{"block boundaries", []op{{63, true}, {64, true}, {127, true}, {128, true}, {63, false}, {64, false}, {65, true}}},
		{"slide reuses ring blocks", []op{
			// Mark nonce 70 (block 1), then slide so block 1's ring slot is
			// reused by block 66; 70+65*64 must not be considered seen.
			{70, true}, {70 + 65*64, true}, {70 + 65*64 - 1, true}, {70 + 64*64, true}, {70, false},
		}},
		{"reserved max nonce", []op{{MaxNonce, false}, {MaxNonce - 1, true}, {MaxNonce - 1, false}, {MaxNonce - W, true}, {MaxNonce - W - 1, false}}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			var w ReplayWindow
			for i, o := range tc.ops {
				if got := w.Check(o.n); got != o.want {
					t.Fatalf("op %d: Check(%d) = %v, want %v", i, o.n, got, o.want)
				}
				if got := w.Accept(o.n); got != o.want {
					t.Fatalf("op %d: Accept(%d) = %v, want %v", i, o.n, got, o.want)
				}
			}
		})
	}
}

// TestReplayWindowCheckDoesNotRecord matters because the gateway checks
// before decrypting and records only after authentication.
func TestReplayWindowCheckDoesNotRecord(t *testing.T) {
	var w ReplayWindow
	if !w.Check(1000) || !w.Check(1000) {
		t.Fatal("Check rejected a fresh nonce")
	}
	if !w.Accept(0) {
		t.Fatal("Check(1000) moved the window")
	}
}

// TestReplayWindowExhaustive compares against a set-based model for a
// randomised but deterministic walk within and around the window.
func TestReplayWindowExhaustive(t *testing.T) {
	var w ReplayWindow
	seen := map[uint64]bool{}
	var top uint64
	var any bool
	x := uint64(12345)
	for i := range 200000 {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
		var n uint64
		switch {
		case i%50 == 0:
			n = top + x%6000 // occasional jumps forward
		case top > 5000:
			n = top - x%5000 // mostly near or behind the edge
		default:
			n = x % 5000
		}
		want := !seen[n] && (!any || n > top || top-n < ReplayWindowSize)
		if got := w.Accept(n); got != want {
			t.Fatalf("step %d: Accept(%d) = %v, want %v (top %d)", i, n, got, want, top)
		}
		if want {
			seen[n] = true
			if !any || n > top {
				top, any = n, true
			}
		}
	}
}

func TestReplayWindowConcurrent(t *testing.T) {
	var w ReplayWindow
	var accepted atomic.Int64
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			for n := range uint64(2000) {
				if w.Accept(n) {
					accepted.Add(1)
				}
			}
		})
	}
	wg.Wait()
	// All nonces stay inside the window, so each is accepted exactly once
	// no matter how the goroutines interleave.
	if got := accepted.Load(); got != 2000 {
		t.Fatalf("accepted %d of 2000", got)
	}
}
