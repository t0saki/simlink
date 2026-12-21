package core

import (
	"context"
	"strconv"
	"strings"

	"simlink/gateway/internal/store"
)

// SyncPage is the body of GET /v1/sync (docs/api.md 3.2).
type SyncPage struct {
	Events  []store.Change `json:"events"`
	Next    string         `json:"next"`
	HasMore bool           `json:"has_more"`
}

// Sync limits.
const (
	DefaultSyncLimit = 200
	MaxSyncLimit     = 500
)

// Sync returns the changes after cursor since. Cursors (docs/api.md 3.2):
//
//   - "0" starts a snapshot: the compacted current state, delete markers
//     left out, as of the head at that moment (h0);
//   - "<epoch>:<seq>:<h0>" continues that snapshot after seq. It stays
//     below h0, so it is finite however much is written meanwhile, and the
//     floor does not apply to it: it skips delete markers anyway;
//   - "<epoch>:<seq>" is incremental: everything after seq, delete markers
//     included.
//
// The last snapshot page hands out the incremental cursor for h0, so
// whatever changed while the client was paging (edits, new entries,
// deletes of entries it already has) arrives by ordinary incremental sync;
// its has_more is set when there is such a change.
//
// It is ErrCursorExpired when the cursor is malformed, from another epoch,
// ahead of the log, or older than pruned delete markers (for a snapshot:
// when markers after h0 were pruned, so its final cursor would be).
func (s *Service) Sync(ctx context.Context, since string, limit int) (SyncPage, error) {
	limit = min(max(limit, 1), MaxSyncLimit)
	epoch := s.st.Epoch()
	var page SyncPage
	err := s.st.View(ctx, func(tx *store.Tx) error {
		head, err := tx.HeadSeq(ctx)
		if err != nil {
			return err
		}
		var start int64
		snapshot, upTo := since == "0", head
		if !snapshot {
			seq, h0, cont, ok := parseCursor(since, epoch)
			if !ok || seq > head || (cont && (h0 > head || seq > h0)) {
				return ErrCursorExpired
			}
			floor, err := tx.FloorSeq(ctx)
			if err != nil {
				return err
			}
			if cont {
				if floor > h0 {
					return ErrCursorExpired
				}
				snapshot, upTo = true, h0
			} else if seq < floor {
				return ErrCursorExpired
			}
			start = seq
		}
		events, more, err := tx.Changes(ctx, start, upTo, limit, snapshot)
		if err != nil {
			return err
		}
		next := start
		if len(events) > 0 {
			next = events[len(events)-1].Seq
		}
		cursor := epoch + ":" + strconv.FormatInt(next, 10)
		if snapshot {
			if more {
				cursor += ":" + strconv.FormatInt(upTo, 10)
			} else {
				// Anything written since the snapshot began is
				// incremental now; has_more makes the client fetch it
				// right away instead of at the next hint.
				cursor = epoch + ":" + strconv.FormatInt(upTo, 10)
				more = upTo < head
			}
		}
		if events == nil {
			events = []store.Change{}
		}
		page = SyncPage{Events: events, Next: cursor, HasMore: more}
		return nil
	})
	return page, err
}

// parseCursor splits "<epoch>:<seq>" or "<epoch>:<seq>:<h0>"; cont reports
// the second form. ok is false unless the epoch is the current one and the
// numbers are plain decimal.
func parseCursor(since, epoch string) (seq, h0 int64, cont, ok bool) {
	parts := strings.Split(since, ":")
	if (len(parts) != 2 && len(parts) != 3) || parts[0] != epoch {
		return 0, 0, false, false
	}
	nums := make([]int64, 0, 2)
	for _, p := range parts[1:] {
		if p == "" || strings.TrimLeft(p, "0123456789") != "" {
			return 0, 0, false, false
		}
		n, err := strconv.ParseInt(p, 10, 64)
		if err != nil {
			return 0, 0, false, false
		}
		nums = append(nums, n)
	}
	if len(nums) == 2 {
		return nums[0], nums[1], true, true
	}
	return nums[0], 0, false, true
}
