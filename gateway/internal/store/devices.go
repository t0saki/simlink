package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
)

const deviceCols = `id, name, token_hash, push_key, static_key, apns_token, voip_token, push_env, bundle_id,
	app_version, os_version, locale, created_ms, last_seen_ms`

func scanDevice(r scanner) (Device, error) {
	var d Device
	err := r.Scan(&d.ID, &d.Name, &d.TokenHash, &d.PushKey, &d.StaticKey, &d.APNsToken, &d.VoIPToken, &d.PushEnv,
		&d.BundleID, &d.AppVersion, &d.OSVersion, &d.Locale, &d.CreatedMS, &d.LastSeenMS)
	return d, err
}

func (tx *Tx) device(ctx context.Context, where string, arg any) (Device, error) {
	d, err := scanDevice(tx.tx.QueryRowContext(ctx, `SELECT `+deviceCols+` FROM devices WHERE `+where, arg))
	if errors.Is(err, sql.ErrNoRows) {
		return Device{}, ErrNotFound
	}
	if err != nil {
		return Device{}, fmt.Errorf("store: get device: %w", err)
	}
	return d, nil
}

// InsertDevice stores a newly paired device. ErrConflict if its static key
// (or, astronomically unlikely, its token hash) is already registered.
func (tx *Tx) InsertDevice(ctx context.Context, d Device) error {
	var static any
	if len(d.StaticKey) > 0 {
		static = d.StaticKey
	}
	_, err := tx.exec(ctx, `INSERT INTO devices(`+deviceCols+`) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		d.ID, d.Name, d.TokenHash, d.PushKey, static, d.APNsToken, d.VoIPToken, d.PushEnv, d.BundleID,
		d.AppVersion, d.OSVersion, d.Locale, d.CreatedMS, d.LastSeenMS)
	return err
}

// DeviceByID returns a device or ErrNotFound.
func (tx *Tx) DeviceByID(ctx context.Context, id string) (Device, error) {
	return tx.device(ctx, `id = ?`, id)
}

// DeviceByTokenHash returns the device holding a bearer token.
func (tx *Tx) DeviceByTokenHash(ctx context.Context, hash []byte) (Device, error) {
	return tx.device(ctx, `token_hash = ?`, hash)
}

// DeviceByStaticKey returns the device registered with a Noise static key.
func (tx *Tx) DeviceByStaticKey(ctx context.Context, key []byte) (Device, error) {
	if len(key) == 0 {
		return Device{}, ErrNotFound
	}
	return tx.device(ctx, `static_key = ?`, key)
}

// ListDevices returns all paired devices, oldest first.
func (tx *Tx) ListDevices(ctx context.Context) ([]Device, error) {
	rows, err := tx.tx.QueryContext(ctx, `SELECT `+deviceCols+` FROM devices ORDER BY created_ms, id`)
	if err != nil {
		return nil, fmt.Errorf("store: list devices: %w", err)
	}
	defer rows.Close()
	var out []Device
	for rows.Next() {
		d, err := scanDevice(rows)
		if err != nil {
			return nil, fmt.Errorf("store: list devices: %w", err)
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// UpdateDeviceInfo merges the non-nil fields of info into the device.
func (tx *Tx) UpdateDeviceInfo(ctx context.Context, id string, info DeviceInfo) error {
	d, err := tx.DeviceByID(ctx, id)
	if err != nil {
		return err
	}
	set := func(dst *string, v *string) {
		if v != nil {
			*dst = *v
		}
	}
	set(&d.Name, info.Name)
	set(&d.APNsToken, info.APNsToken)
	set(&d.VoIPToken, info.VoIPToken)
	set(&d.PushEnv, info.PushEnv)
	set(&d.BundleID, info.BundleID)
	set(&d.AppVersion, info.AppVersion)
	set(&d.OSVersion, info.OSVersion)
	set(&d.Locale, info.Locale)
	_, err = tx.exec(ctx, `UPDATE devices SET name = ?, apns_token = ?, voip_token = ?, push_env = ?, bundle_id = ?,
		app_version = ?, os_version = ?, locale = ? WHERE id = ?`,
		d.Name, d.APNsToken, d.VoIPToken, d.PushEnv, d.BundleID, d.AppVersion, d.OSVersion, d.Locale, id)
	if err != nil {
		return err
	}
	// A push token belongs to one app install. If another row still holds
	// it, that row is a stale pairing of the same phone (unpaired while the
	// gateway was unreachable): pushing to it too would ring twice and show
	// alerts encrypted with a key the phone no longer has.
	for col, tok := range map[string]*string{"apns_token": info.APNsToken, "voip_token": info.VoIPToken} {
		if tok == nil || *tok == "" {
			continue
		}
		if _, err := tx.exec(ctx, `UPDATE devices SET `+col+` = '' WHERE `+col+` = ? AND id != ?`, *tok, id); err != nil {
			return err
		}
	}
	return nil
}

// TouchDevice records when the device was last seen.
func (tx *Tx) TouchDevice(ctx context.Context, id string, ms int64) error {
	_, err := tx.exec(ctx, `UPDATE devices SET last_seen_ms = ? WHERE id = ? AND last_seen_ms < ?`, ms, id, ms)
	return err
}

// ClearPushToken removes one of a device's push tokens, but only if it is
// still the given token: a fresh token reported meanwhile must survive the
// late "this token is dead" answer about the old one. It reports whether a
// token was removed.
func (tx *Tx) ClearPushToken(ctx context.Context, id string, kind PushTokenKind, token string) (bool, error) {
	col := "apns_token"
	if kind == VoIPToken {
		col = "voip_token"
	}
	r, err := tx.exec(ctx, `UPDATE devices SET `+col+` = '' WHERE id = ? AND `+col+` = ? AND `+col+` != ''`, id, token)
	if err != nil {
		return false, err
	}
	n, _ := r.RowsAffected()
	return n > 0, nil
}

// DeleteDevice unpairs a device: its token, push tokens and static key go
// with the row. It reports whether the device existed.
func (tx *Tx) DeleteDevice(ctx context.Context, id string) (bool, error) {
	r, err := tx.exec(ctx, `DELETE FROM devices WHERE id = ?`, id)
	if err != nil {
		return false, err
	}
	if _, err := tx.exec(ctx, `DELETE FROM voip_pushes WHERE device_id = ?`, id); err != nil {
		return false, err
	}
	n, _ := r.RowsAffected()
	return n > 0, nil
}

// InsertPairingCode stores the hash of a new one-time pairing code.
func (tx *Tx) InsertPairingCode(ctx context.Context, hash []byte, createdMS, expiresMS int64) error {
	_, err := tx.exec(ctx, `INSERT INTO pairing_codes(code_hash, created_ms, expires_ms) VALUES(?, ?, ?)`, hash, createdMS, expiresMS)
	return err
}

// ConsumePairingCode marks a code used if it exists, is unused and has not
// expired at nowMS. It reports whether the code was valid. The check and
// the update are one statement, so a code can be used only once even under
// concurrent requests.
func (tx *Tx) ConsumePairingCode(ctx context.Context, hash []byte, nowMS int64) (bool, error) {
	r, err := tx.exec(ctx, `UPDATE pairing_codes SET used_ms = ? WHERE code_hash = ? AND used_ms IS NULL AND expires_ms > ?`, nowMS, hash, nowMS)
	if err != nil {
		return false, err
	}
	n, _ := r.RowsAffected()
	return n == 1, nil
}

// PrunePairingCodes deletes codes that expired before nowMS.
func (tx *Tx) PrunePairingCodes(ctx context.Context, nowMS int64) error {
	_, err := tx.exec(ctx, `DELETE FROM pairing_codes WHERE expires_ms <= ?`, nowMS)
	return err
}
