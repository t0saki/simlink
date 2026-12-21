package core_test

import (
	"encoding/json"
	"math"
	"strconv"
	"strings"
	"testing"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/store"
)

// syncClient is the app's side of /v1/sync reduced to messages: it applies
// pages the way the app does (docs/api.md 3.3) and keeps its cursor.
type syncClient struct {
	t      *testing.T
	e      *env
	cursor string
	msgs   map[string]store.Message
}

func newSyncClient(e *env) *syncClient {
	return &syncClient{t: e.t, e: e, cursor: "0", msgs: map[string]store.Message{}}
}

func (c *syncClient) apply(events []store.Change) {
	c.t.Helper()
	for _, ch := range events {
		switch ch.Type {
		case store.ChangeMessageUpsert:
			var m store.Message
			if err := json.Unmarshal(ch.Data, &m); err != nil {
				c.t.Fatal(err)
			}
			c.msgs[m.ID] = m
		case store.ChangeMessageDelete:
			var d struct{ ID string }
			json.Unmarshal(ch.Data, &d)
			delete(c.msgs, d.ID)
		case store.ChangeThreadDelete:
			var d struct {
				Peer string
				UpTo int64 `json:"up_to_ts"`
			}
			json.Unmarshal(ch.Data, &d)
			for id, m := range c.msgs {
				if m.Peer == d.Peer && m.TS <= d.UpTo {
					delete(c.msgs, id)
				}
			}
		}
	}
}

// page pulls one page and applies it; it fails the test on any error.
func (c *syncClient) page(limit int) core.SyncPage {
	c.t.Helper()
	p, err := c.e.svc.Sync(c.e.ctx, c.cursor, limit)
	if err != nil {
		c.t.Fatalf("since=%q limit=%d: %v", c.cursor, limit, err)
	}
	c.apply(p.Events)
	c.cursor = p.Next
	return p
}

// drain pulls until has_more is false, like SyncEngine.pullAll.
func (c *syncClient) drain(limit int) {
	c.t.Helper()
	for i := 0; ; i++ {
		if i > 1000 {
			c.t.Fatal("sync does not end")
		}
		if !c.page(limit).HasMore {
			return
		}
	}
}

// gatewayState is what a client gets from one unpaged snapshot.
func (e *env) gatewayState() map[string]store.Message {
	e.t.Helper()
	p, err := e.svc.Sync(e.ctx, "0", core.MaxSyncLimit)
	if err != nil || p.HasMore {
		e.t.Fatalf("state: %v more=%v", err, p.HasMore)
	}
	return messagesIn(e.t, p.Events)
}

func assertSameMessages(t *testing.T, got, want map[string]store.Message) {
	t.Helper()
	if len(got) != len(want) {
		t.Errorf("client has %d messages, gateway %d", len(got), len(want))
	}
	for id, w := range want {
		if g, ok := got[id]; !ok || g != w {
			t.Errorf("message %s: client %+v, gateway %+v", id, g, w)
		}
	}
}

func newSyncEnv(t *testing.T) *env {
	return newEnv(t, withConfig(core.Config{SendPerMinute: 1000}))
}

func (e *env) send(peer string, n int) []store.Message {
	e.t.Helper()
	var out []store.Message
	for i := 0; i < n; i++ {
		m, _, err := e.svc.SendMessage(e.ctx, "d", peer, "m"+strconv.Itoa(i), "")
		if err != nil {
			e.t.Fatal(err)
		}
		out = append(out, m)
	}
	return out
}

// edit changes a message the way a status update does: a new upsert that
// supersedes the old entry.
func (e *env) edit(id string) {
	e.t.Helper()
	err := e.st.Update(e.ctx, func(tx *store.Tx) error {
		m, err := tx.GetMessage(e.ctx, id)
		if err != nil {
			return err
		}
		m.Status = store.StatusSent
		if err := tx.UpdateMessage(e.ctx, m); err != nil {
			return err
		}
		_, err = tx.AppendChange(e.ctx, store.ChangeMessageUpsert, store.MessageKey(id), 0, m)
		return err
	})
	if err != nil {
		e.t.Fatal(err)
	}
}

// pruneAll prunes every delete marker, as housekeeping does once they are
// older than the retention.
func (e *env) pruneAll() (floor, head int64) {
	e.t.Helper()
	err := e.st.Update(e.ctx, func(tx *store.Tx) error {
		if _, err := tx.PruneTombstones(e.ctx, math.MaxInt64); err != nil {
			return err
		}
		floor, _ = tx.FloorSeq(e.ctx)
		head, _ = tx.HeadSeq(e.ctx)
		return nil
	})
	if err != nil {
		e.t.Fatal(err)
	}
	return floor, head
}

// A snapshot of several pages completes when a pruned delete marker put
// the floor above the end of page 1, whatever the page sizes.
func TestSnapshotPagesPastPrunedFloor(t *testing.T) {
	e := newSyncEnv(t)
	e.send("10086", 5) // 1..5
	x := e.send("10086", 1)[0]
	if err := e.svc.DeleteMessage(e.ctx, x.ID); err != nil { // 7
		t.Fatal(err)
	}
	e.send("10086", 3) // 8..10
	floor, head := e.pruneAll()
	if floor != 7 || head != 10 {
		t.Fatalf("floor %d head %d", floor, head)
	}
	epoch := e.st.Epoch()

	c := newSyncClient(e)
	p := c.page(3)
	if !p.HasMore || p.Next != epoch+":3:10" {
		t.Errorf("page 1: next %q more=%v", p.Next, p.HasMore)
	}
	for _, limit := range []int{1, 2, 500} {
		if !c.page(limit).HasMore {
			break
		}
	}
	if c.cursor != epoch+":10" {
		t.Errorf("final cursor %q, want the incremental one for the head", c.cursor)
	}
	if len(c.msgs) != 8 {
		t.Errorf("client has %d messages, want 8", len(c.msgs))
	}
	assertSameMessages(t, c.msgs, e.gatewayState())

	// Ordinary cursors below the floor still expire; at or above it they work.
	for _, since := range []string{epoch + ":3", epoch + ":6", epoch + ":0"} {
		if _, err := e.svc.Sync(e.ctx, since, 10); !isErr(err, core.ErrCursorExpired) {
			t.Errorf("since=%q: %v, want 410", since, err)
		}
	}
	if _, err := e.svc.Sync(e.ctx, epoch+":7", 10); err != nil {
		t.Errorf("cursor at the floor: %v", err)
	}
}

// Deletes, a thread delete and new messages while a client is half way
// through a snapshot reach it by the incremental sync that follows.
func TestSnapshotConvergesWithDeletesDuringPaging(t *testing.T) {
	e := newSyncEnv(t)
	a := e.send("10086", 8)          // 1..8
	b := e.send("+8613800138000", 2) // 9..10
	epoch := e.st.Epoch()

	c := newSyncClient(e)
	if p := c.page(4); p.Next != epoch+":4:10" {
		t.Fatalf("page 1: %+v", p)
	}
	// a[1] is on the client already, a[6] is not yet.
	for _, id := range []string{a[1].ID, a[6].ID} {
		if err := e.svc.DeleteMessage(e.ctx, id); err != nil {
			t.Fatal(err)
		}
	}
	if err := e.svc.DeleteThread(e.ctx, b[0].Peer, b[1].TS); err != nil {
		t.Fatal(err)
	}
	e.send("10086", 1)

	// Snapshot pages stay at or below its head (10) and leave out delete
	// markers; the last one hands out the incremental cursor for 10 and,
	// since more was written, has_more.
	for {
		p := c.page(4)
		for _, ch := range p.Events {
			if ch.Seq > 10 || ch.Type == store.ChangeMessageDelete {
				t.Errorf("snapshot page carries %d %s", ch.Seq, ch.Type)
			}
		}
		if !strings.HasSuffix(p.Next, ":10") || p.Next == epoch+":10" {
			if p.Next != epoch+":10" || !p.HasMore {
				t.Errorf("last snapshot page: %+v", p)
			}
			break
		}
	}
	c.drain(4)
	if _, ok := c.msgs[a[1].ID]; ok {
		t.Error("message deleted after delivery is still on the client")
	}
	if len(c.msgs) != 7 {
		t.Errorf("client has %d messages, want 7", len(c.msgs))
	}
	assertSameMessages(t, c.msgs, e.gatewayState())
}

// Edits while a client is half way through a snapshot move entries above
// the snapshot's head; the incremental sync after it delivers them.
func TestSnapshotConvergesWithEditsDuringPaging(t *testing.T) {
	e := newSyncEnv(t)
	a := e.send("10086", 6)
	c := newSyncClient(e)
	c.page(2)
	e.edit(a[0].ID) // delivered with the old status
	e.edit(a[4].ID) // not delivered yet; its old entry is gone
	c.drain(2)
	if c.msgs[a[0].ID].Status != store.StatusSent || c.msgs[a[4].ID].Status != store.StatusSent {
		t.Errorf("edits missing: %+v %+v", c.msgs[a[0].ID], c.msgs[a[4].ID])
	}
	if len(c.msgs) != 6 {
		t.Errorf("client has %d messages, want 6", len(c.msgs))
	}
	assertSameMessages(t, c.msgs, e.gatewayState())
}

// A snapshot cursor fails like any other on a new epoch, and when delete
// markers newer than the snapshot were pruned (its final cursor would be
// below the floor); a restart from "0" then succeeds.
func TestSnapshotCursorExpiry(t *testing.T) {
	e := newSyncEnv(t)
	e.send("10086", 4)
	c := newSyncClient(e)
	c.page(2)
	mid := c.cursor
	if err := e.st.Reset(e.ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.Sync(e.ctx, mid, 2); !isErr(err, core.ErrCursorExpired) {
		t.Errorf("snapshot cursor of an old epoch: %v", err)
	}

	f := newSyncEnv(t)
	f.send("10086", 4)
	c = newSyncClient(f)
	c.page(2)
	mid = c.cursor
	x := f.send("10086", 1)[0]
	f.svc.DeleteMessage(f.ctx, x.ID) // 6, after the snapshot's head 4
	if floor, _ := f.pruneAll(); floor != 6 {
		t.Fatalf("floor %d", floor)
	}
	if _, err := f.svc.Sync(f.ctx, mid, 2); !isErr(err, core.ErrCursorExpired) {
		t.Errorf("snapshot past its floor: %v", err)
	}
	c = newSyncClient(f)
	c.drain(2)
	assertSameMessages(t, c.msgs, f.gatewayState())

	epoch := f.st.Epoch()
	for _, bad := range []string{epoch + ":5:3", epoch + ":1:999", epoch + ":1:2:3", epoch + ":1:", epoch + "::3", epoch + ":1:x", "beef0000:1:2"} {
		if _, err := f.svc.Sync(f.ctx, bad, 10); !isErr(err, core.ErrCursorExpired) {
			t.Errorf("since=%q: %v, want 410", bad, err)
		}
	}
}
