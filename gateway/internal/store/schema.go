package store

import (
	"context"
	"fmt"
)

// migrations[i] brings the schema from user_version i to i+1. Append only;
// never edit a migration that has shipped.
var migrations = []string{
	// 1: initial schema.
	`
CREATE TABLE meta (
	key   TEXT PRIMARY KEY,
	value TEXT NOT NULL
);

CREATE TABLE devices (
	id           TEXT PRIMARY KEY,
	name         TEXT NOT NULL DEFAULT '',
	token_hash   BLOB NOT NULL UNIQUE,
	push_key     BLOB NOT NULL,
	static_key   BLOB UNIQUE,
	apns_token   TEXT NOT NULL DEFAULT '',
	voip_token   TEXT NOT NULL DEFAULT '',
	push_env     TEXT NOT NULL DEFAULT '',
	bundle_id    TEXT NOT NULL DEFAULT '',
	app_version  TEXT NOT NULL DEFAULT '',
	os_version   TEXT NOT NULL DEFAULT '',
	locale       TEXT NOT NULL DEFAULT '',
	created_ms   INTEGER NOT NULL,
	last_seen_ms INTEGER NOT NULL
);

CREATE TABLE pairing_codes (
	code_hash  BLOB PRIMARY KEY,
	created_ms INTEGER NOT NULL,
	expires_ms INTEGER NOT NULL,
	used_ms    INTEGER
);

CREATE TABLE messages (
	id        TEXT PRIMARY KEY,
	peer      TEXT NOT NULL,
	direction TEXT NOT NULL CHECK (direction IN ('in', 'out')),
	body      TEXT NOT NULL,
	ts        INTEGER NOT NULL,
	status    TEXT NOT NULL,
	error     TEXT NOT NULL DEFAULT '',
	read      INTEGER NOT NULL,
	client_id TEXT NOT NULL DEFAULT ''
);
CREATE INDEX messages_peer_ts ON messages(peer, ts);
CREATE INDEX messages_status ON messages(status);

-- Every stored part exactly as the module held it, written before the
-- module's copy is deleted. message_id is set once the part has gone into a
-- message (complete, or delivered incomplete after the timeout).
CREATE TABLE sms_parts (
	id           INTEGER PRIMARY KEY,
	pdu          BLOB NOT NULL,
	pdu_hash     BLOB NOT NULL UNIQUE,
	kind         TEXT NOT NULL,
	sender       TEXT NOT NULL DEFAULT '',
	concat_ref   INTEGER,
	concat_total INTEGER,
	concat_seq   INTEGER,
	received_ms  INTEGER NOT NULL,
	modem_store  TEXT NOT NULL,
	modem_index  INTEGER NOT NULL,
	deleted_ms   INTEGER,
	message_id   TEXT,
	assembled    INTEGER NOT NULL DEFAULT 0,
	decode_error TEXT NOT NULL DEFAULT ''
);
CREATE INDEX sms_parts_pending ON sms_parts(assembled, sender, concat_ref, concat_total);

CREATE TABLE calls (
	id        TEXT PRIMARY KEY,
	peer      TEXT NOT NULL,
	direction TEXT NOT NULL CHECK (direction IN ('in', 'out')),
	start_ts  INTEGER NOT NULL,
	answer_ts INTEGER NOT NULL DEFAULT 0,
	end_ts    INTEGER NOT NULL DEFAULT 0,
	result    TEXT NOT NULL DEFAULT '',
	seen      INTEGER NOT NULL,
	owner     TEXT NOT NULL DEFAULT ''
);
CREATE INDEX calls_start ON calls(start_ts);

-- The change log the app syncs from. key identifies the object an entry is
-- about ("msg:<id>", "call:<id>", "read:<peer>", "tdel:<peer>"); older
-- entries for the same key are compacted away when a newer one supersedes
-- them. up_to is the bound of thread events, for compaction.
CREATE TABLE changes (
	seq   INTEGER PRIMARY KEY,
	type  TEXT NOT NULL,
	key   TEXT NOT NULL,
	up_to INTEGER,
	data  TEXT NOT NULL,
	ts_ms INTEGER NOT NULL
);
CREATE INDEX changes_key ON changes(key);

-- client_id idempotency (docs/api.md 3.4). Kept independently of the message
-- so a retry after the message was deleted still does not send twice;
-- snapshot is the message JSON as last known.
CREATE TABLE client_ids (
	client_id  TEXT PRIMARY KEY,
	message_id TEXT NOT NULL,
	snapshot   TEXT NOT NULL,
	created_ms INTEGER NOT NULL
);
CREATE INDEX client_ids_message ON client_ids(message_id);

-- At most one VoIP push per call and device, across restarts (5.1).
CREATE TABLE voip_pushes (
	call_id      TEXT NOT NULL,
	device_id    TEXT NOT NULL,
	attempted_ms INTEGER NOT NULL,
	PRIMARY KEY (call_id, device_id)
);
`,
}

func (s *Store) migrate(ctx context.Context) error {
	var v int
	if err := s.db.QueryRowContext(ctx, `PRAGMA user_version`).Scan(&v); err != nil {
		return fmt.Errorf("store: read user_version: %w", err)
	}
	if v > len(migrations) {
		return fmt.Errorf("store: database schema version %d is newer than this build (%d)", v, len(migrations))
	}
	for i := v; i < len(migrations); i++ {
		err := s.Update(ctx, func(tx *Tx) error {
			if _, err := tx.tx.ExecContext(ctx, migrations[i]); err != nil {
				return fmt.Errorf("store: migration %d: %w", i+1, err)
			}
			// PRAGMA takes no bound parameters; i is ours, not input.
			if _, err := tx.tx.ExecContext(ctx, fmt.Sprintf("PRAGMA user_version = %d", i+1)); err != nil {
				return fmt.Errorf("store: set user_version: %w", err)
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	return nil
}
