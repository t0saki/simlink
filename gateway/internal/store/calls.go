package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
)

const callCols = `id, peer, direction, start_ts, answer_ts, end_ts, result, seen, owner`

func scanCall(r scanner) (Call, error) {
	var c Call
	var seen int
	err := r.Scan(&c.ID, &c.Peer, &c.Direction, &c.StartTS, &c.AnswerTS, &c.EndTS, &c.Result, &seen, &c.Owner)
	c.Seen = seen != 0
	return c, err
}

// InsertCall stores a new call record. ErrConflict if the id exists.
func (tx *Tx) InsertCall(ctx context.Context, c Call) error {
	_, err := tx.exec(ctx, `INSERT INTO calls(`+callCols+`) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		c.ID, c.Peer, c.Direction, c.StartTS, c.AnswerTS, c.EndTS, c.Result, b2i(c.Seen), c.Owner)
	return err
}

// UpdateCall overwrites a stored call record.
func (tx *Tx) UpdateCall(ctx context.Context, c Call) error {
	r, err := tx.exec(ctx, `UPDATE calls SET peer = ?, direction = ?, start_ts = ?, answer_ts = ?, end_ts = ?, result = ?, seen = ?, owner = ?
		WHERE id = ?`, c.Peer, c.Direction, c.StartTS, c.AnswerTS, c.EndTS, c.Result, b2i(c.Seen), c.Owner, c.ID)
	if err != nil {
		return err
	}
	if n, _ := r.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	return nil
}

// GetCall returns a call record or ErrNotFound.
func (tx *Tx) GetCall(ctx context.Context, id string) (Call, error) {
	c, err := scanCall(tx.tx.QueryRowContext(ctx, `SELECT `+callCols+` FROM calls WHERE id = ?`, id))
	if errors.Is(err, sql.ErrNoRows) {
		return Call{}, ErrNotFound
	}
	if err != nil {
		return Call{}, fmt.Errorf("store: get call: %w", err)
	}
	return c, nil
}

func (tx *Tx) listCalls(ctx context.Context, where string, args ...any) ([]Call, error) {
	rows, err := tx.tx.QueryContext(ctx, `SELECT `+callCols+` FROM calls WHERE `+where+` ORDER BY start_ts, rowid`, args...)
	if err != nil {
		return nil, fmt.Errorf("store: list calls: %w", err)
	}
	defer rows.Close()
	var out []Call
	for rows.Next() {
		c, err := scanCall(rows)
		if err != nil {
			return nil, fmt.Errorf("store: list calls: %w", err)
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

// UnseenMissedUpTo lists missed calls not yet seen that started at or
// before upTo.
func (tx *Tx) UnseenMissedUpTo(ctx context.Context, upTo int64) ([]Call, error) {
	return tx.listCalls(ctx, `result = ? AND seen = 0 AND start_ts <= ?`, ResultMissed, upTo)
}

// LiveCalls lists calls without a result.
func (tx *Tx) LiveCalls(ctx context.Context) ([]Call, error) {
	return tx.listCalls(ctx, `result = ''`)
}

// UnseenMissedCount is the number of missed calls not yet seen.
func (tx *Tx) UnseenMissedCount(ctx context.Context) (int, error) {
	var n int
	err := tx.tx.QueryRowContext(ctx, `SELECT count(*) FROM calls WHERE result = ? AND seen = 0`, ResultMissed).Scan(&n)
	return n, err
}

// ClaimVoIPPush records that a VoIP push for (callID, deviceID) is being
// attempted. It returns false if one was attempted before, in this process
// or an earlier one: at most one VoIP push per call and device (5.1).
func (tx *Tx) ClaimVoIPPush(ctx context.Context, callID, deviceID string, nowMS int64) (bool, error) {
	r, err := tx.exec(ctx, `INSERT OR IGNORE INTO voip_pushes(call_id, device_id, attempted_ms) VALUES(?, ?, ?)`, callID, deviceID, nowMS)
	if err != nil {
		return false, err
	}
	n, _ := r.RowsAffected()
	return n == 1, nil
}

// PruneVoIPPushes forgets push attempts older than beforeMS. Calls ring for
// at most a minute, so anything older is history.
func (tx *Tx) PruneVoIPPushes(ctx context.Context, beforeMS int64) error {
	_, err := tx.exec(ctx, `DELETE FROM voip_pushes WHERE attempted_ms < ?`, beforeMS)
	return err
}
