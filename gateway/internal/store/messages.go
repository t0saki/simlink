package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

const messageCols = `id, peer, direction, body, ts, status, error, read, client_id`

type scanner interface{ Scan(...any) error }

func scanMessage(r scanner) (Message, error) {
	var m Message
	var read int
	err := r.Scan(&m.ID, &m.Peer, &m.Direction, &m.Body, &m.TS, &m.Status, &m.Error, &read, &m.ClientID)
	m.Read = read != 0
	return m, err
}

func b2i(b bool) int {
	if b {
		return 1
	}
	return 0
}

// InsertMessage stores a new message.
func (tx *Tx) InsertMessage(ctx context.Context, m Message) error {
	_, err := tx.exec(ctx, `INSERT INTO messages(`+messageCols+`) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		m.ID, m.Peer, m.Direction, m.Body, m.TS, m.Status, m.Error, b2i(m.Read), m.ClientID)
	return err
}

// UpdateMessage overwrites a stored message and refreshes the idempotency
// snapshot of its client_id, if any.
func (tx *Tx) UpdateMessage(ctx context.Context, m Message) error {
	r, err := tx.exec(ctx, `UPDATE messages SET peer = ?, direction = ?, body = ?, ts = ?, status = ?, error = ?, read = ?, client_id = ?
		WHERE id = ?`, m.Peer, m.Direction, m.Body, m.TS, m.Status, m.Error, b2i(m.Read), m.ClientID, m.ID)
	if err != nil {
		return err
	}
	if n, _ := r.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	if m.ClientID != "" {
		snap, err := json.Marshal(m)
		if err != nil {
			return err
		}
		if _, err := tx.exec(ctx, `UPDATE client_ids SET snapshot = ? WHERE client_id = ? AND message_id = ?`, string(snap), m.ClientID, m.ID); err != nil {
			return err
		}
	}
	return nil
}

// GetMessage returns a message or ErrNotFound.
func (tx *Tx) GetMessage(ctx context.Context, id string) (Message, error) {
	m, err := scanMessage(tx.tx.QueryRowContext(ctx, `SELECT `+messageCols+` FROM messages WHERE id = ?`, id))
	if errors.Is(err, sql.ErrNoRows) {
		return Message{}, ErrNotFound
	}
	if err != nil {
		return Message{}, fmt.Errorf("store: get message: %w", err)
	}
	return m, nil
}

// DeleteMessage removes a message and reports whether it existed.
func (tx *Tx) DeleteMessage(ctx context.Context, id string) (bool, error) {
	r, err := tx.exec(ctx, `DELETE FROM messages WHERE id = ?`, id)
	if err != nil {
		return false, err
	}
	n, _ := r.RowsAffected()
	if n > 0 {
		if err := tx.scrubDeletedParts(ctx); err != nil {
			return false, err
		}
	}
	return n > 0, nil
}

// scrubDeletedParts clears the raw PDU and sender of SMS parts whose
// message no longer exists (deleted now, or before this was done). The row
// and its pdu_hash stay: the hash is what makes a copy still on the module
// (its delete not yet confirmed) or announced again count as already
// stored instead of turning into a new message. Assembled parts are never
// decoded again, so nothing needs the PDU.
func (tx *Tx) scrubDeletedParts(ctx context.Context) error {
	_, err := tx.exec(ctx, `UPDATE sms_parts SET pdu = x'', sender = ''
		WHERE message_id IS NOT NULL AND (length(pdu) > 0 OR sender != '')
			AND message_id NOT IN (SELECT id FROM messages)`)
	return err
}

// MarkThreadRead marks received messages of peer with ts ≤ upTo as read and
// returns how many changed.
func (tx *Tx) MarkThreadRead(ctx context.Context, peer string, upTo int64) (int, error) {
	r, err := tx.exec(ctx, `UPDATE messages SET read = 1 WHERE peer = ? AND direction = 'in' AND ts <= ? AND read = 0`, peer, upTo)
	if err != nil {
		return 0, err
	}
	n, _ := r.RowsAffected()
	return int(n), nil
}

// DeleteThread removes the messages of peer with ts ≤ upTo and returns
// their ids.
func (tx *Tx) DeleteThread(ctx context.Context, peer string, upTo int64) ([]string, error) {
	ids, err := tx.strings(ctx, `SELECT id FROM messages WHERE peer = ? AND ts <= ?`, peer, upTo)
	if err != nil {
		return nil, err
	}
	if _, err := tx.exec(ctx, `DELETE FROM messages WHERE peer = ? AND ts <= ?`, peer, upTo); err != nil {
		return nil, err
	}
	if len(ids) > 0 {
		if err := tx.scrubDeletedParts(ctx); err != nil {
			return nil, err
		}
	}
	return ids, nil
}

// MessagesWithStatus lists messages in any of the given statuses, oldest
// first.
func (tx *Tx) MessagesWithStatus(ctx context.Context, statuses ...string) ([]Message, error) {
	if len(statuses) == 0 {
		return nil, nil
	}
	args := make([]any, len(statuses))
	for i, s := range statuses {
		args[i] = s
	}
	q := `SELECT ` + messageCols + ` FROM messages WHERE status IN (?` + strings.Repeat(", ?", len(statuses)-1) + `) ORDER BY ts, rowid`
	rows, err := tx.tx.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, fmt.Errorf("store: list messages: %w", err)
	}
	defer rows.Close()
	var out []Message
	for rows.Next() {
		m, err := scanMessage(rows)
		if err != nil {
			return nil, fmt.Errorf("store: list messages: %w", err)
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// UnreadCount is the number of received messages not yet read.
func (tx *Tx) UnreadCount(ctx context.Context) (int, error) {
	var n int
	err := tx.tx.QueryRowContext(ctx, `SELECT count(*) FROM messages WHERE direction = 'in' AND read = 0`).Scan(&n)
	return n, err
}

// CountMessages is the number of stored messages.
func (tx *Tx) CountMessages(ctx context.Context) (int, error) {
	var n int
	err := tx.tx.QueryRowContext(ctx, `SELECT count(*) FROM messages`).Scan(&n)
	return n, err
}

// LookupClientID returns the message a client_id was first used for: the
// stored message if it still exists, otherwise the last snapshot of it.
func (tx *Tx) LookupClientID(ctx context.Context, clientID string) (Message, bool, error) {
	var id, snap string
	err := tx.tx.QueryRowContext(ctx, `SELECT message_id, snapshot FROM client_ids WHERE client_id = ?`, clientID).Scan(&id, &snap)
	if errors.Is(err, sql.ErrNoRows) {
		return Message{}, false, nil
	}
	if err != nil {
		return Message{}, false, fmt.Errorf("store: client id: %w", err)
	}
	m, err := tx.GetMessage(ctx, id)
	if err == nil {
		return m, true, nil
	}
	if !errors.Is(err, ErrNotFound) {
		return Message{}, false, err
	}
	if err := json.Unmarshal([]byte(snap), &m); err != nil {
		return Message{}, false, fmt.Errorf("store: client id snapshot: %w", err)
	}
	return m, true, nil
}

// PutClientID records that clientID created message m. ErrConflict if the
// client_id is already taken.
func (tx *Tx) PutClientID(ctx context.Context, clientID string, m Message, nowMS int64) error {
	snap, err := json.Marshal(m)
	if err != nil {
		return err
	}
	_, err = tx.exec(ctx, `INSERT INTO client_ids(client_id, message_id, snapshot, created_ms) VALUES(?, ?, ?, ?)`,
		clientID, m.ID, string(snap), nowMS)
	return err
}

// PruneClientIDs forgets idempotency keys created before beforeMS.
func (tx *Tx) PruneClientIDs(ctx context.Context, beforeMS int64) (int, error) {
	r, err := tx.exec(ctx, `DELETE FROM client_ids WHERE created_ms < ?`, beforeMS)
	if err != nil {
		return 0, err
	}
	n, _ := r.RowsAffected()
	return int(n), nil
}

func (tx *Tx) strings(ctx context.Context, q string, args ...any) ([]string, error) {
	rows, err := tx.tx.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, fmt.Errorf("store: %w", err)
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			return nil, fmt.Errorf("store: %w", err)
		}
		out = append(out, s)
	}
	return out, rows.Err()
}
