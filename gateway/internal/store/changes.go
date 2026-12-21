package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
)

// Change types (docs/api.md 3.3).
const (
	ChangeMessageUpsert = "message.upsert"
	ChangeMessageDelete = "message.delete"
	ChangeThreadRead    = "thread.read"
	ChangeThreadDelete  = "thread.delete"
	ChangeCallUpsert    = "call.upsert"
)

// Keys group change entries by the object they describe; see AppendChange.
func MessageKey(id string) string      { return "msg:" + id }
func CallKey(id string) string         { return "call:" + id }
func ThreadReadKey(peer string) string { return "read:" + peer }
func ThreadDelKey(peer string) string  { return "tdel:" + peer }

// AppendChange adds an entry to the change log and returns its seq.
//
// Compaction happens here, on write, so the log only ever holds the
// current state plus the tombstones a client behind it still needs:
//
//   - message.upsert, message.delete and call.upsert replace every older
//     entry with the same key (a delete therefore removes the message's
//     upserts and stays as the only trace);
//   - thread.read and thread.delete replace older entries of the same key
//     whose bound is not larger.
//
// This never invalidates a cursor: a client that had not yet seen a
// removed entry receives the newer one that supersedes it.
func (tx *Tx) AppendChange(ctx context.Context, typ, key string, upTo int64, data any) (int64, error) {
	raw, err := json.Marshal(data)
	if err != nil {
		return 0, fmt.Errorf("store: encode %s: %w", typ, err)
	}
	var bound sql.NullInt64
	switch typ {
	case ChangeThreadRead, ChangeThreadDelete:
		bound = sql.NullInt64{Int64: upTo, Valid: true}
		_, err = tx.exec(ctx, `DELETE FROM changes WHERE key = ? AND up_to <= ?`, key, upTo)
	default:
		_, err = tx.exec(ctx, `DELETE FROM changes WHERE key = ?`, key)
	}
	if err != nil {
		return 0, err
	}
	head, err := tx.HeadSeq(ctx)
	if err != nil {
		return 0, err
	}
	seq := head + 1
	if _, err := tx.exec(ctx, `INSERT INTO changes(seq, type, key, up_to, data, ts_ms) VALUES(?, ?, ?, ?, ?, ?)`,
		seq, typ, key, bound, string(raw), tx.s.nowMS()); err != nil {
		return 0, err
	}
	if err := tx.setMetaInt(ctx, "head_seq", seq); err != nil {
		return 0, err
	}
	return seq, nil
}

// DropChanges removes every entry for the given keys. Used when messages
// disappear under a thread.delete: the thread.delete itself tells clients
// that had them, and clients that had not have nothing to remove.
func (tx *Tx) DropChanges(ctx context.Context, keys ...string) error {
	for _, k := range keys {
		if _, err := tx.exec(ctx, `DELETE FROM changes WHERE key = ?`, k); err != nil {
			return err
		}
	}
	return nil
}

// HeadSeq is the largest seq ever handed out (0 for an empty log). It does
// not go down when entries are compacted away.
func (tx *Tx) HeadSeq(ctx context.Context) (int64, error) { return tx.metaInt(ctx, "head_seq") }

// FloorSeq is the largest seq of an entry that was pruned without being
// superseded. Cursors below it may have missed something and must resync.
func (tx *Tx) FloorSeq(ctx context.Context) (int64, error) { return tx.metaInt(ctx, "floor_seq") }

// Changes returns up to limit entries with after < seq <= upTo, in order,
// and whether more follow below upTo. With snapshot set (a sync that began
// at "0") pure tombstones are skipped: their targets are already gone from
// the log, so a client starting empty has nothing to apply them to.
func (tx *Tx) Changes(ctx context.Context, after, upTo int64, limit int, snapshot bool) ([]Change, bool, error) {
	filter := ""
	if snapshot {
		filter = ` AND type NOT IN ('` + ChangeMessageDelete + `', '` + ChangeThreadDelete + `')`
	}
	rows, err := tx.tx.QueryContext(ctx, `SELECT seq, type, data FROM changes WHERE seq > ? AND seq <= ?`+filter+` ORDER BY seq LIMIT ?`, after, upTo, limit+1)
	if err != nil {
		return nil, false, fmt.Errorf("store: changes: %w", err)
	}
	defer rows.Close()
	var out []Change
	for rows.Next() {
		var c Change
		var data string
		if err := rows.Scan(&c.Seq, &c.Type, &data); err != nil {
			return nil, false, fmt.Errorf("store: changes: %w", err)
		}
		c.Data = json.RawMessage(data)
		out = append(out, c)
	}
	if err := rows.Err(); err != nil {
		return nil, false, fmt.Errorf("store: changes: %w", err)
	}
	more := len(out) > limit
	if more {
		out = out[:limit]
	}
	return out, more, nil
}

// PruneTombstones deletes message.delete and thread.delete entries written
// before beforeMS and raises the floor past them, so cursors older than the
// pruned entries get 410 and resync instead of silently keeping deleted
// messages. It returns how many entries were removed.
func (tx *Tx) PruneTombstones(ctx context.Context, beforeMS int64) (int, error) {
	var maxSeq sql.NullInt64
	err := tx.tx.QueryRowContext(ctx, `SELECT max(seq) FROM changes WHERE type IN (?, ?) AND ts_ms < ?`,
		ChangeMessageDelete, ChangeThreadDelete, beforeMS).Scan(&maxSeq)
	if err != nil {
		return 0, fmt.Errorf("store: prune: %w", err)
	}
	if !maxSeq.Valid {
		return 0, nil
	}
	r, err := tx.exec(ctx, `DELETE FROM changes WHERE type IN (?, ?) AND seq <= ?`, ChangeMessageDelete, ChangeThreadDelete, maxSeq.Int64)
	if err != nil {
		return 0, err
	}
	floor, err := tx.FloorSeq(ctx)
	if err != nil {
		return 0, err
	}
	if maxSeq.Int64 > floor {
		if err := tx.setMetaInt(ctx, "floor_seq", maxSeq.Int64); err != nil {
			return 0, err
		}
	}
	n, _ := r.RowsAffected()
	return int(n), nil
}

// CountChanges is the number of entries currently retained.
func (tx *Tx) CountChanges(ctx context.Context) (int, error) {
	var n int
	err := tx.tx.QueryRowContext(ctx, `SELECT count(*) FROM changes`).Scan(&n)
	return n, err
}
