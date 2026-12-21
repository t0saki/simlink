// Package store is the gateway's persistent state in one SQLite database:
// paired devices, pairing codes, messages, raw SMS parts, call records, the
// change log the app syncs from, send idempotency keys and VoIP push dedupe.
//
// It uses the pure-Go modernc.org/sqlite driver in WAL mode behind a single
// connection. One connection is a deliberate simplification: SQLite allows
// one writer anyway, the gateway's load is a handful of requests a minute,
// and it makes ":memory:" databases (tests) behave like files.
//
// The package knows the shape of the data and how the change log compacts;
// business rules (what to log when, who may do what) live in package core.
package store

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"sync/atomic"
	"time"

	_ "modernc.org/sqlite" // registers driver "sqlite"
)

// ErrNotFound is returned when a looked-up row does not exist.
var ErrNotFound = errors.New("store: not found")

// ErrConflict is returned when a unique key is already taken.
var ErrConflict = errors.New("store: conflict")

// Store is an open database. It is safe for concurrent use; all access is
// serialised over one connection.
type Store struct {
	db    *sql.DB
	epoch atomic.Value // string
	now   func() time.Time
}

// SetClock replaces the clock used for bookkeeping timestamps (change log
// entry times). Call it before using the store.
func (s *Store) SetClock(now func() time.Time) { s.now = now }

func (s *Store) nowMS() int64 { return s.now().UnixMilli() }

// Open opens (creating if needed) the database at path and brings its
// schema up to date. path ":memory:" gives a private in-memory database.
func Open(ctx context.Context, path string) (*Store, error) {
	// synchronous(FULL): in WAL mode NORMAL does not fsync a commit, so a
	// power cut could roll back an SMS part after the module copy was
	// deleted (docs/api.md 7), or a client_id or "sending" mark that guards
	// against sending an SMS twice. Writes are rare; one fsync each is cheap.
	pragmas := []string{"busy_timeout(5000)", "foreign_keys(1)", "synchronous(FULL)"}
	var dsn string
	if path == ":memory:" {
		dsn = "file::memory:"
	} else {
		pragmas = append(pragmas, "journal_mode(WAL)")
		dsn = "file:" + (&url.URL{Path: path}).EscapedPath()
	}
	q := make([]string, len(pragmas))
	for i, p := range pragmas {
		q[i] = "_pragma=" + url.QueryEscape(p)
	}
	dsn += "?" + strings.Join(q, "&")

	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("store: open: %w", err)
	}
	// One connection, never recycled: a :memory: database lives exactly as
	// long as its connection, and a single writer is what SQLite wants.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	db.SetConnMaxLifetime(0)
	db.SetConnMaxIdleTime(0)
	s := &Store{db: db, now: time.Now}
	if err := s.migrate(ctx); err != nil {
		db.Close()
		return nil, err
	}
	if err := s.loadEpoch(ctx); err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}

// Close closes the database.
func (s *Store) Close() error { return s.db.Close() }

// Epoch is the random identifier of this change log (docs/api.md 3.1). It
// is created with the database and survives restarts; only a new database
// (or Reset) gets a new one.
func (s *Store) Epoch() string { e, _ := s.epoch.Load().(string); return e }

func (s *Store) loadEpoch(ctx context.Context) error {
	return s.Update(ctx, func(tx *Tx) error {
		e, err := tx.meta(ctx, "epoch")
		if err != nil {
			return err
		}
		if e == "" {
			e = newEpoch()
			if err := tx.setMeta(ctx, "epoch", e); err != nil {
				return err
			}
		}
		s.epoch.Store(e)
		return nil
	})
}

func newEpoch() string {
	b := make([]byte, 4)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// Tx is one transaction. Methods on Tx must only be called inside the
// function passed to Update or View.
type Tx struct {
	tx *sql.Tx
	s  *Store
}

// Update runs fn in a write transaction, committing if fn returns nil.
func (s *Store) Update(ctx context.Context, fn func(*Tx) error) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("store: begin: %w", err)
	}
	if err := fn(&Tx{tx: tx, s: s}); err != nil {
		_ = tx.Rollback()
		return err
	}
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("store: commit: %w", err)
	}
	return nil
}

// View runs fn in a transaction that is always rolled back. With a single
// connection it still excludes writers, which keeps multi-query reads
// consistent.
func (s *Store) View(ctx context.Context, fn func(*Tx) error) error {
	tx, err := s.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return fmt.Errorf("store: begin: %w", err)
	}
	defer tx.Rollback()
	return fn(&Tx{tx: tx, s: s})
}

func (tx *Tx) exec(ctx context.Context, q string, args ...any) (sql.Result, error) {
	r, err := tx.tx.ExecContext(ctx, q, args...)
	if err != nil {
		if isUnique(err) {
			return nil, fmt.Errorf("%w: %v", ErrConflict, err)
		}
		return nil, fmt.Errorf("store: %w", err)
	}
	return r, nil
}

func isUnique(err error) bool {
	return err != nil && strings.Contains(err.Error(), "UNIQUE constraint failed")
}

func (tx *Tx) meta(ctx context.Context, key string) (string, error) {
	var v string
	err := tx.tx.QueryRowContext(ctx, `SELECT value FROM meta WHERE key = ?`, key).Scan(&v)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	if err != nil {
		return "", fmt.Errorf("store: meta %s: %w", key, err)
	}
	return v, nil
}

func (tx *Tx) setMeta(ctx context.Context, key, value string) error {
	_, err := tx.exec(ctx, `INSERT INTO meta(key, value) VALUES(?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value`, key, value)
	return err
}

func (tx *Tx) metaInt(ctx context.Context, key string) (int64, error) {
	v, err := tx.meta(ctx, key)
	if err != nil || v == "" {
		return 0, err
	}
	var n int64
	if _, err := fmt.Sscan(v, &n); err != nil {
		return 0, fmt.Errorf("store: meta %s: %w", key, err)
	}
	return n, nil
}

func (tx *Tx) setMetaInt(ctx context.Context, key string, v int64) error {
	return tx.setMeta(ctx, key, fmt.Sprint(v))
}

// Reset wipes messages, calls, SMS parts, the change log and idempotency
// keys and starts a new epoch, so every app gets 410 and resyncs. Devices
// stay paired. Meant for the admin interface.
func (s *Store) Reset(ctx context.Context) error {
	e := newEpoch()
	err := s.Update(ctx, func(tx *Tx) error {
		for _, t := range []string{"messages", "sms_parts", "calls", "changes", "client_ids", "voip_pushes"} {
			if _, err := tx.exec(ctx, "DELETE FROM "+t); err != nil {
				return err
			}
		}
		if err := tx.setMetaInt(ctx, "head_seq", 0); err != nil {
			return err
		}
		if err := tx.setMetaInt(ctx, "floor_seq", 0); err != nil {
			return err
		}
		return tx.setMeta(ctx, "epoch", e)
	})
	if err == nil {
		s.epoch.Store(e)
	}
	return err
}
