package store

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

func open(t *testing.T, path string) *Store {
	t.Helper()
	s, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.Close() })
	return s
}

// both runs a test against an in-memory and an on-disk database.
func both(t *testing.T, fn func(t *testing.T, s *Store)) {
	t.Run("memory", func(t *testing.T) { fn(t, open(t, ":memory:")) })
	t.Run("file", func(t *testing.T) { fn(t, open(t, filepath.Join(t.TempDir(), "gw db.sqlite"))) })
}

func update(t *testing.T, s *Store, fn func(tx *Tx) error) {
	t.Helper()
	if err := s.Update(context.Background(), fn); err != nil {
		t.Fatal(err)
	}
}

func TestReopenKeepsSchemaEpochAndData(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "gw.sqlite")
	s, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	epoch := s.Epoch()
	if len(epoch) != 8 {
		t.Fatalf("epoch %q", epoch)
	}
	update(t, s, func(tx *Tx) error {
		if _, err := tx.ClaimVoIPPush(ctx, "c1", "d1", 1); err != nil {
			return err
		}
		_, err := tx.AppendChange(ctx, ChangeMessageUpsert, MessageKey("m1"), 0, Message{ID: "m1"})
		return err
	})
	var mode string
	if err := s.db.QueryRowContext(ctx, `PRAGMA journal_mode`).Scan(&mode); err != nil || mode != "wal" {
		t.Errorf("journal_mode = %q, %v", mode, err)
	}
	s.Close()

	s2 := open(t, path)
	if s2.Epoch() != epoch {
		t.Errorf("epoch changed across restart: %q → %q", epoch, s2.Epoch())
	}
	update(t, s2, func(tx *Tx) error {
		ok, err := tx.ClaimVoIPPush(ctx, "c1", "d1", 2)
		if ok {
			t.Error("VoIP push claimed twice across restart")
		}
		head, _ := tx.HeadSeq(ctx)
		if head != 1 {
			t.Errorf("head = %d", head)
		}
		return err
	})
	var v int
	s2.db.QueryRowContext(ctx, `PRAGMA user_version`).Scan(&v)
	if v != len(migrations) {
		t.Errorf("user_version = %d", v)
	}
}

// TestCommitsAreDurable guards the "store, then delete from the module"
// rule: with WAL, only synchronous=FULL (2) or EXTRA (3) fsyncs each commit.
func TestCommitsAreDurable(t *testing.T) {
	s := open(t, filepath.Join(t.TempDir(), "gw.sqlite"))
	var sync int
	if err := s.db.QueryRowContext(context.Background(), `PRAGMA synchronous`).Scan(&sync); err != nil {
		t.Fatal(err)
	}
	if sync < 2 {
		t.Errorf("synchronous = %d: a commit could be lost on power loss", sync)
	}
}

func TestChangeCompactionAndPaging(t *testing.T) {
	both(t, func(t *testing.T, s *Store) {
		ctx := context.Background()
		update(t, s, func(tx *Tx) error {
			app := func(typ, key string, upTo int64, data any) {
				if _, err := tx.AppendChange(ctx, typ, key, upTo, data); err != nil {
					t.Fatal(err)
				}
			}
			app(ChangeMessageUpsert, MessageKey("a"), 0, Message{ID: "a", Status: "queued"}) // 1, superseded by 3
			app(ChangeMessageUpsert, MessageKey("b"), 0, Message{ID: "b"})                   // 2, superseded by 5
			app(ChangeMessageUpsert, MessageKey("a"), 0, Message{ID: "a", Status: "sent"})   // 3
			app(ChangeThreadRead, ThreadReadKey("p"), 10, map[string]any{"peer": "p"})       // 4, superseded by 6
			app(ChangeMessageDelete, MessageKey("b"), 0, map[string]string{"id": "b"})       // 5
			app(ChangeThreadRead, ThreadReadKey("p"), 20, map[string]any{"peer": "p"})       // 6
			app(ChangeThreadRead, ThreadReadKey("p"), 15, map[string]any{"peer": "p"})       // 7: smaller bound, 6 stays
			app(ChangeCallUpsert, CallKey("c"), 0, Call{ID: "c"})                            // 8
			app(ChangeThreadDelete, ThreadDelKey("p"), 20, map[string]any{"peer": "p"})      // 9
			return nil
		})
		var seqs []int64
		s.View(ctx, func(tx *Tx) error {
			all, more, err := tx.Changes(ctx, 0, 100, 100, false)
			if err != nil || more {
				t.Fatal(err, more)
			}
			for _, c := range all {
				seqs = append(seqs, c.Seq)
			}
			if want := []int64{3, 5, 6, 7, 8, 9}; !equal(seqs, want) {
				t.Errorf("retained %v, want %v", seqs, want)
			}
			snap, _, _ := tx.Changes(ctx, 0, 100, 100, true)
			var ss []int64
			for _, c := range snap {
				ss = append(ss, c.Seq)
			}
			if want := []int64{3, 6, 7, 8}; !equal(ss, want) {
				t.Errorf("snapshot %v, want %v", ss, want)
			}
			// The upper bound cuts the page and has_more stops at it.
			capped, more, _ := tx.Changes(ctx, 0, 6, 1, true)
			if len(capped) != 1 || capped[0].Seq != 3 || !more {
				t.Errorf("capped page 1: %v more=%v", capped, more)
			}
			capped, more, _ = tx.Changes(ctx, 3, 6, 1, true)
			if len(capped) != 1 || capped[0].Seq != 6 || more {
				t.Errorf("capped page 2: %v more=%v", capped, more)
			}
			p1, more, _ := tx.Changes(ctx, 0, 100, 2, false)
			if len(p1) != 2 || !more || p1[1].Seq != 5 {
				t.Errorf("page 1: %v more=%v", p1, more)
			}
			p2, more, _ := tx.Changes(ctx, 5, 100, 4, false)
			if len(p2) != 4 || more {
				t.Errorf("page 2: %d more=%v", len(p2), more)
			}
			var m Message
			if err := json.Unmarshal(all[0].Data, &m); err != nil || m.Status != "sent" {
				t.Errorf("compacted entry carries %+v", m)
			}
			head, _ := tx.HeadSeq(ctx)
			if head != 9 {
				t.Errorf("head = %d", head)
			}
			return nil
		})
	})
}

func equal(a, b []int64) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func TestPruneTombstonesRaisesFloor(t *testing.T) {
	ctx := context.Background()
	s := open(t, ":memory:")
	now := time.UnixMilli(1_000_000)
	s.SetClock(func() time.Time { return now })
	update(t, s, func(tx *Tx) error {
		tx.AppendChange(ctx, ChangeMessageDelete, MessageKey("x"), 0, map[string]string{"id": "x"}) // 1
		tx.AppendChange(ctx, ChangeMessageUpsert, MessageKey("y"), 0, Message{ID: "y"})             // 2
		now = now.Add(time.Hour)
		tx.AppendChange(ctx, ChangeThreadDelete, ThreadDelKey("p"), 5, map[string]any{}) // 3
		n, err := tx.PruneTombstones(ctx, now.Add(-time.Minute).UnixMilli())
		if err != nil || n != 1 {
			t.Fatalf("pruned %d, %v", n, err)
		}
		floor, _ := tx.FloorSeq(ctx)
		if floor != 1 {
			t.Errorf("floor = %d", floor)
		}
		return nil
	})
}

func TestMessagesAndClientIDs(t *testing.T) {
	both(t, func(t *testing.T, s *Store) {
		ctx := context.Background()
		m := Message{ID: "m_1", Peer: "10086", Direction: DirOut, Body: "CXYE", TS: 100, Status: StatusQueued, Read: true, ClientID: "c-1"}
		update(t, s, func(tx *Tx) error {
			if err := tx.InsertMessage(ctx, m); err != nil {
				return err
			}
			if err := tx.PutClientID(ctx, "c-1", m, 100); err != nil {
				return err
			}
			if err := tx.PutClientID(ctx, "c-1", m, 100); !errors.Is(err, ErrConflict) {
				t.Errorf("duplicate client id: %v", err)
			}
			m.Status, m.Error = StatusFailed, "boom"
			if err := tx.UpdateMessage(ctx, m); err != nil {
				return err
			}
			if _, err := tx.DeleteMessage(ctx, "m_1"); err != nil {
				return err
			}
			got, ok, err := tx.LookupClientID(ctx, "c-1")
			if err != nil || !ok || got.ID != "m_1" || got.Status != StatusFailed || got.Error != "boom" {
				t.Errorf("lookup after delete: %+v %v %v", got, ok, err)
			}
			if _, ok, _ := tx.LookupClientID(ctx, "nope"); ok {
				t.Error("unknown client id found")
			}
			if n, _ := tx.PruneClientIDs(ctx, 101); n != 1 {
				t.Errorf("pruned %d", n)
			}
			if err := tx.UpdateMessage(ctx, m); !errors.Is(err, ErrNotFound) {
				t.Errorf("update missing: %v", err)
			}
			return nil
		})
	})
}

func TestThreadOps(t *testing.T) {
	ctx := context.Background()
	s := open(t, ":memory:")
	update(t, s, func(tx *Tx) error {
		for i, mm := range []Message{
			{ID: "1", Peer: "", Direction: DirIn, TS: 10},
			{ID: "2", Peer: "", Direction: DirIn, TS: 20},
			{ID: "3", Peer: "", Direction: DirOut, TS: 15, Read: true},
			{ID: "4", Peer: "x", Direction: DirIn, TS: 5},
		} {
			mm.Status = StatusReceived
			if err := tx.InsertMessage(ctx, mm); err != nil {
				t.Fatal(i, err)
			}
		}
		n, _ := tx.MarkThreadRead(ctx, "", 15)
		if n != 1 {
			t.Errorf("read %d", n)
		}
		u, _ := tx.UnreadCount(ctx)
		if u != 2 {
			t.Errorf("unread %d", u)
		}
		ids, _ := tx.DeleteThread(ctx, "", 15)
		if len(ids) != 2 {
			t.Errorf("deleted %v", ids)
		}
		c, _ := tx.CountMessages(ctx)
		if c != 2 {
			t.Errorf("left %d", c)
		}
		return nil
	})
}

func TestDevicesAndPairing(t *testing.T) {
	both(t, func(t *testing.T, s *Store) {
		ctx := context.Background()
		d := Device{ID: "d_1", TokenHash: []byte{1}, PushKey: bytes.Repeat([]byte{7}, 32), StaticKey: []byte{9, 9}, CreatedMS: 1, LastSeenMS: 1}
		update(t, s, func(tx *Tx) error {
			if err := tx.InsertDevice(ctx, d); err != nil {
				return err
			}
			d2 := Device{ID: "d_2", TokenHash: []byte{2}, PushKey: []byte{1}, StaticKey: []byte{9, 9}}
			if err := tx.InsertDevice(ctx, d2); !errors.Is(err, ErrConflict) {
				t.Errorf("static key reuse: %v", err)
			}
			d3 := Device{ID: "d_3", TokenHash: []byte{3}, PushKey: []byte{1}}
			if err := tx.InsertDevice(ctx, d3); err != nil {
				t.Errorf("second plaintext device: %v", err)
			}
			d4 := Device{ID: "d_4", TokenHash: []byte{4}, PushKey: []byte{1}}
			if err := tx.InsertDevice(ctx, d4); err != nil {
				t.Errorf("third plaintext device (NULL static keys must not collide): %v", err)
			}
			if got, err := tx.DeviceByTokenHash(ctx, []byte{1}); err != nil || got.ID != "d_1" {
				t.Errorf("by token: %v %v", got.ID, err)
			}
			if got, err := tx.DeviceByStaticKey(ctx, []byte{9, 9}); err != nil || got.ID != "d_1" {
				t.Errorf("by static key: %v %v", got.ID, err)
			}
			if _, err := tx.DeviceByStaticKey(ctx, nil); !errors.Is(err, ErrNotFound) {
				t.Errorf("nil static key: %v", err)
			}
			tok, env := "abcd", "sandbox"
			if err := tx.UpdateDeviceInfo(ctx, "d_1", DeviceInfo{VoIPToken: &tok, PushEnv: &env}); err != nil {
				return err
			}
			name := "phone"
			if err := tx.UpdateDeviceInfo(ctx, "d_1", DeviceInfo{Name: &name}); err != nil {
				return err
			}
			got, _ := tx.DeviceByID(ctx, "d_1")
			if got.Name != "phone" || got.VoIPToken != "abcd" || got.PushEnv != "sandbox" {
				t.Errorf("merge lost fields: %+v", got)
			}
			if ok, _ := tx.ClearPushToken(ctx, "d_1", VoIPToken, "other"); ok {
				t.Error("cleared a token that was replaced meanwhile")
			}
			if ok, _ := tx.ClearPushToken(ctx, "d_1", VoIPToken, "abcd"); !ok {
				t.Error("token not cleared")
			}
			if ok, _ := tx.DeleteDevice(ctx, "d_1"); !ok {
				t.Error("delete")
			}
			if _, err := tx.DeviceByTokenHash(ctx, []byte{1}); !errors.Is(err, ErrNotFound) {
				t.Errorf("token still valid after unpair: %v", err)
			}

			if err := tx.InsertPairingCode(ctx, []byte("h"), 0, 100); err != nil {
				return err
			}
			if ok, _ := tx.ConsumePairingCode(ctx, []byte("h"), 100); ok {
				t.Error("expired code accepted")
			}
			if ok, _ := tx.ConsumePairingCode(ctx, []byte("h"), 99); !ok {
				t.Error("valid code refused")
			}
			if ok, _ := tx.ConsumePairingCode(ctx, []byte("h"), 50); ok {
				t.Error("code used twice")
			}
			return tx.PrunePairingCodes(ctx, 200)
		})
	})
}

// A phone re-paired after an unpair the gateway never heard of reports the
// same push tokens on its new row; the stale row must lose them, or every
// push reaches the phone twice.
func TestPushTokenMovesToReportingDevice(t *testing.T) {
	both(t, func(t *testing.T, s *Store) {
		ctx := context.Background()
		update(t, s, func(tx *Tx) error {
			for i, id := range []string{"d_old", "d_new", "d_other"} {
				if err := tx.InsertDevice(ctx, Device{ID: id, TokenHash: []byte{byte(i)}, PushKey: []byte{1}}); err != nil {
					return err
				}
			}
			apns, voip, otherA, otherV := "apns-1", "voip-1", "apns-2", "voip-2"
			if err := tx.UpdateDeviceInfo(ctx, "d_old", DeviceInfo{APNsToken: &apns, VoIPToken: &voip}); err != nil {
				return err
			}
			if err := tx.UpdateDeviceInfo(ctx, "d_other", DeviceInfo{APNsToken: &otherA, VoIPToken: &otherV}); err != nil {
				return err
			}
			if err := tx.UpdateDeviceInfo(ctx, "d_new", DeviceInfo{APNsToken: &apns, VoIPToken: &voip}); err != nil {
				return err
			}
			empty := ""
			if err := tx.UpdateDeviceInfo(ctx, "d_other", DeviceInfo{VoIPToken: &empty}); err != nil {
				return err
			}
			want := map[string][2]string{"d_old": {"", ""}, "d_new": {apns, voip}, "d_other": {otherA, ""}}
			for id, w := range want {
				d, err := tx.DeviceByID(ctx, id)
				if err != nil {
					return err
				}
				if d.APNsToken != w[0] || d.VoIPToken != w[1] {
					t.Errorf("%s tokens %q %q, want %q %q", id, d.APNsToken, d.VoIPToken, w[0], w[1])
				}
			}
			return nil
		})
	})
}

func TestPartsDedupe(t *testing.T) {
	both(t, func(t *testing.T, s *Store) {
		ctx := context.Background()
		p := SMSPart{PDU: []byte{1, 2, 3}, Kind: PartDeliver, Sender: "10086", ConcatRef: 5, ConcatTotal: 2, ConcatSeq: 1,
			ReceivedMS: 10, ModemStore: "ME", ModemIndex: 3}
		update(t, s, func(tx *Tx) error {
			a, ins, err := tx.InsertPart(ctx, p)
			if err != nil || !ins || a.ConcatTotal != 2 {
				t.Fatalf("%+v %v %v", a, ins, err)
			}
			p.ModemIndex = 9
			b, ins, err := tx.InsertPart(ctx, p)
			if err != nil || ins || b.ID != a.ID || b.ModemIndex != 3 {
				t.Fatalf("dup: %+v %v %v", b, ins, err)
			}
			single := SMSPart{PDU: []byte{4}, Kind: PartDeliver, ReceivedMS: 11, ModemStore: "ME"}
			c, _, _ := tx.InsertPart(ctx, single)
			if c.ConcatTotal != 0 {
				t.Errorf("single part has concat %+v", c)
			}
			if err := tx.MarkPartDeleted(ctx, a.ID, 12); err != nil {
				return err
			}
			if err := tx.MarkPartsAssembled(ctx, "m_x", c.ID); err != nil {
				return err
			}
			pend, _ := tx.PendingParts(ctx)
			if len(pend) != 1 || pend[0].ID != a.ID || pend[0].DeletedMS != 12 {
				t.Errorf("pending %+v", pend)
			}
			total, pending, err := tx.CountParts(ctx)
			if total != 2 || pending != 1 || err != nil {
				t.Errorf("count %d %d %v", total, pending, err)
			}
			return nil
		})
	})
}

// Deleting a message clears the raw PDU and sender of its parts but keeps
// the row and hash, so a copy still on the module is not stored again.
func TestDeletedMessagePartsAreScrubbed(t *testing.T) {
	both(t, func(t *testing.T, s *Store) {
		ctx := context.Background()
		part := func(tx *Tx, pdu byte, sender, msg string) SMSPart {
			p, ins, err := tx.InsertPart(ctx, SMSPart{PDU: []byte{pdu, 0xAA}, Kind: PartDeliver, Sender: sender,
				ReceivedMS: 1, ModemStore: "ME", ModemIndex: int(pdu)})
			if err != nil || !ins {
				t.Fatal(err, ins)
			}
			if err := tx.InsertMessage(ctx, Message{ID: msg, Peer: sender, Direction: DirIn, TS: 1, Status: StatusReceived}); err != nil && !errors.Is(err, ErrConflict) {
				t.Fatal(err)
			}
			if err := tx.MarkPartsAssembled(ctx, msg, p.ID); err != nil {
				t.Fatal(err)
			}
			return p
		}
		raw := func(tx *Tx, id int64) (pdu []byte, sender string, hash []byte) {
			if err := tx.tx.QueryRowContext(ctx, `SELECT pdu, sender, pdu_hash FROM sms_parts WHERE id = ?`, id).Scan(&pdu, &sender, &hash); err != nil {
				t.Fatal(err)
			}
			return pdu, sender, hash
		}
		update(t, s, func(tx *Tx) error {
			a1 := part(tx, 1, "10086", "m1") // module delete confirmed
			a2 := part(tx, 2, "10086", "m1") // module copy not yet deleted
			if err := tx.MarkPartDeleted(ctx, a1.ID, 5); err != nil {
				return err
			}
			kept := part(tx, 3, "10010", "m2")
			th := part(tx, 4, "+8613800138000", "m3")

			if ok, err := tx.DeleteMessage(ctx, "m1"); err != nil || !ok {
				t.Fatal(ok, err)
			}
			for _, p := range []SMSPart{a1, a2} {
				pdu, sender, hash := raw(tx, p.ID)
				if len(pdu) != 0 || sender != "" || !bytes.Equal(hash, PDUHash(p.PDU)) {
					t.Errorf("part %d after delete: pdu=%x sender=%q hash kept=%v", p.ID, pdu, sender, bytes.Equal(hash, PDUHash(p.PDU)))
				}
			}
			if pdu, sender, _ := raw(tx, kept.ID); !bytes.Equal(pdu, kept.PDU) || sender != "10010" {
				t.Errorf("part of a kept message changed: %x %q", pdu, sender)
			}
			// The module announces the undeleted copy again: not a new part.
			again, ins, err := tx.InsertPart(ctx, SMSPart{PDU: a2.PDU, Kind: PartDeliver, Sender: "10086", ReceivedMS: 9, ModemStore: "ME", ModemIndex: 2})
			if err != nil || ins || again.ID != a2.ID || !again.Assembled || again.MessageID != "m1" {
				t.Errorf("re-announced part: %+v inserted=%v err=%v", again, ins, err)
			}
			if pend, _ := tx.PendingParts(ctx); len(pend) != 0 {
				t.Errorf("pending %+v", pend)
			}

			if ids, err := tx.DeleteThread(ctx, "+8613800138000", 1); err != nil || len(ids) != 1 {
				t.Fatal(ids, err)
			}
			if pdu, sender, _ := raw(tx, th.ID); len(pdu) != 0 || sender != "" {
				t.Errorf("part of a deleted thread: %x %q", pdu, sender)
			}
			if total, _, _ := tx.CountParts(ctx); total != 4 {
				t.Errorf("parts %d, want all 4 rows kept", total)
			}
			return nil
		})
	})
}

func TestCallsAndJSON(t *testing.T) {
	ctx := context.Background()
	s := open(t, ":memory:")
	c := Call{ID: "abc", Peer: "", Direction: DirIn, StartTS: 5, Result: ResultMissed}
	update(t, s, func(tx *Tx) error {
		if err := tx.InsertCall(ctx, c); err != nil {
			return err
		}
		if err := tx.InsertCall(ctx, c); !errors.Is(err, ErrConflict) {
			t.Errorf("dup call: %v", err)
		}
		live := Call{ID: "def", Direction: DirOut, StartTS: 6, Seen: true}
		tx.InsertCall(ctx, live)
		l, _ := tx.LiveCalls(ctx)
		if len(l) != 1 || l[0].ID != "def" {
			t.Errorf("live %+v", l)
		}
		n, _ := tx.UnseenMissedCount(ctx)
		u, _ := tx.UnseenMissedUpTo(ctx, 4)
		if n != 1 || len(u) != 0 {
			t.Errorf("unseen %d %v", n, u)
		}
		return nil
	})
	b, _ := json.Marshal(c)
	want := `{"id":"abc","peer":"","direction":"in","start_ts":5,"answer_ts":null,"end_ts":null,"result":"missed","seen":false}`
	if string(b) != want {
		t.Errorf("call JSON %s", b)
	}
	var back Call
	if err := json.Unmarshal(b, &back); err != nil || back.Result != ResultMissed || back.AnswerTS != 0 {
		t.Errorf("round trip %+v %v", back, err)
	}
	mb, _ := json.Marshal(Message{ID: "m", Direction: DirIn, Status: StatusReceived})
	if want := `{"id":"m","peer":"","direction":"in","body":"","ts":0,"status":"received","error":null,"read":false,"client_id":null}`; string(mb) != want {
		t.Errorf("message JSON %s", mb)
	}
}

func TestResetAndConcurrency(t *testing.T) {
	ctx := context.Background()
	s := open(t, filepath.Join(t.TempDir(), "x.sqlite"))
	var wg sync.WaitGroup
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			err := s.Update(ctx, func(tx *Tx) error {
				_, err := tx.AppendChange(ctx, ChangeCallUpsert, CallKey(string(rune('a'+i))), 0, Call{})
				return err
			})
			if err != nil {
				t.Error(err)
			}
		}(i)
	}
	wg.Wait()
	s.View(ctx, func(tx *Tx) error {
		if h, _ := tx.HeadSeq(ctx); h != 20 {
			t.Errorf("head %d", h)
		}
		return nil
	})
	old := s.Epoch()
	if err := s.Reset(ctx); err != nil {
		t.Fatal(err)
	}
	if s.Epoch() == old {
		t.Error("epoch unchanged after reset")
	}
	s.View(ctx, func(tx *Tx) error {
		if h, _ := tx.HeadSeq(ctx); h != 0 {
			t.Errorf("head after reset %d", h)
		}
		return nil
	})
}
