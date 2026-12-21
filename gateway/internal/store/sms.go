package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"fmt"
)

// SMS part kinds.
const (
	PartDeliver      = "deliver"
	PartStatusReport = "status_report"
	PartOther        = "other"
	PartInvalid      = "invalid"
)

const partCols = `id, pdu, kind, sender, concat_ref, concat_total, concat_seq, received_ms, modem_store, modem_index,
	deleted_ms, message_id, assembled, decode_error`

func scanPart(r scanner) (SMSPart, error) {
	var p SMSPart
	var ref, total, seq, deleted sql.NullInt64
	var msg sql.NullString
	var assembled int
	err := r.Scan(&p.ID, &p.PDU, &p.Kind, &p.Sender, &ref, &total, &seq, &p.ReceivedMS, &p.ModemStore, &p.ModemIndex,
		&deleted, &msg, &assembled, &p.DecodeError)
	p.ConcatRef, p.ConcatTotal, p.ConcatSeq = int(ref.Int64), int(total.Int64), int(seq.Int64)
	p.DeletedMS, p.MessageID, p.Assembled = deleted.Int64, msg.String, assembled != 0
	return p, err
}

// PDUHash is the dedupe key of a raw part.
func PDUHash(pdu []byte) []byte {
	h := sha256.Sum256(pdu)
	return h[:]
}

// InsertPart stores a raw part unless the same PDU is already stored. It
// returns the stored row and whether it was inserted now. The module
// re-announces a part on every scan until it is deleted, so seeing the same
// PDU again is normal.
func (tx *Tx) InsertPart(ctx context.Context, p SMSPart) (SMSPart, bool, error) {
	null := func(v int, ok bool) any {
		if !ok {
			return nil
		}
		return v
	}
	isConcat := p.ConcatTotal > 0
	r, err := tx.exec(ctx, `INSERT OR IGNORE INTO sms_parts(pdu, pdu_hash, kind, sender, concat_ref, concat_total, concat_seq,
		received_ms, modem_store, modem_index, decode_error, assembled) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		p.PDU, PDUHash(p.PDU), p.Kind, p.Sender, null(p.ConcatRef, isConcat), null(p.ConcatTotal, isConcat), null(p.ConcatSeq, isConcat),
		p.ReceivedMS, p.ModemStore, p.ModemIndex, p.DecodeError, b2i(p.Assembled))
	if err != nil {
		return SMSPart{}, false, err
	}
	n, _ := r.RowsAffected()
	stored, err := scanPart(tx.tx.QueryRowContext(ctx, `SELECT `+partCols+` FROM sms_parts WHERE pdu_hash = ?`, PDUHash(p.PDU)))
	if err != nil {
		return SMSPart{}, false, fmt.Errorf("store: read part: %w", err)
	}
	return stored, n == 1, nil
}

// MarkPartDeleted records that the module's copy of a part is gone.
func (tx *Tx) MarkPartDeleted(ctx context.Context, id, ms int64) error {
	_, err := tx.exec(ctx, `UPDATE sms_parts SET deleted_ms = ? WHERE id = ? AND deleted_ms IS NULL`, ms, id)
	return err
}

// MarkPartsAssembled records that parts went into a message.
func (tx *Tx) MarkPartsAssembled(ctx context.Context, messageID string, ids ...int64) error {
	for _, id := range ids {
		if _, err := tx.exec(ctx, `UPDATE sms_parts SET assembled = 1, message_id = ? WHERE id = ?`, messageID, id); err != nil {
			return err
		}
	}
	return nil
}

// PendingParts lists deliverable parts that are not in a message yet,
// oldest first.
func (tx *Tx) PendingParts(ctx context.Context) ([]SMSPart, error) {
	rows, err := tx.tx.QueryContext(ctx, `SELECT `+partCols+` FROM sms_parts WHERE assembled = 0 AND kind = ? ORDER BY received_ms, id`, PartDeliver)
	if err != nil {
		return nil, fmt.Errorf("store: pending parts: %w", err)
	}
	defer rows.Close()
	var out []SMSPart
	for rows.Next() {
		p, err := scanPart(rows)
		if err != nil {
			return nil, fmt.Errorf("store: pending parts: %w", err)
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

// CountParts returns the number of stored parts and of those still waiting
// for their siblings.
func (tx *Tx) CountParts(ctx context.Context) (total, pending int, err error) {
	err = tx.tx.QueryRowContext(ctx, `SELECT count(*), coalesce(sum(assembled = 0 AND kind = ?), 0) FROM sms_parts`, PartDeliver).Scan(&total, &pending)
	return total, pending, err
}
