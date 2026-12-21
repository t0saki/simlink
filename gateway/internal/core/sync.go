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

// Sync returns the changes after cursor since ("0" for the start, else
// "<epoch>:<seq>" from an earlier page). It is ErrCursorExpired when the
// cursor is malformed, from another epoch, ahead of the log, or older than
// pruned delete markers. A sync from "0" returns the compacted current
// state: delete markers are left out, and the last page's cursor jumps to
// the head so they are never replayed to a client that starts empty.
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
		snapshot := since == "0"
		if !snapshot {
			e, seqStr, ok := strings.Cut(since, ":")
			if !ok || e != epoch || seqStr == "" || strings.TrimLeft(seqStr, "0123456789") != "" {
				return ErrCursorExpired
			}
			start, err = strconv.ParseInt(seqStr, 10, 64)
			if err != nil || start > head {
				return ErrCursorExpired
			}
			floor, err := tx.FloorSeq(ctx)
			if err != nil {
				return err
			}
			if start < floor {
				return ErrCursorExpired
			}
		}
		events, more, err := tx.Changes(ctx, start, limit, snapshot)
		if err != nil {
			return err
		}
		next := start
		if len(events) > 0 {
			next = events[len(events)-1].Seq
		}
		if snapshot && !more {
			next = head
		}
		if events == nil {
			events = []store.Change{}
		}
		page = SyncPage{Events: events, Next: epoch + ":" + strconv.FormatInt(next, 10), HasMore: more}
		return nil
	})
	return page, err
}
