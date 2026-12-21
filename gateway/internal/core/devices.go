package core

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"strings"
	"time"
	"unicode/utf8"

	"simlink/gateway/internal/numbers"
	"simlink/gateway/internal/store"
)

func randomBytes(n int) []byte {
	b := make([]byte, n)
	// Since Go 1.24 crypto/rand.Read never returns an error: it crashes the
	// process instead of handing out predictable secrets.
	_, _ = rand.Read(b)
	return b
}

func hashSecret(s string) []byte {
	h := sha256.Sum256([]byte(s))
	return h[:]
}

// newID returns prefix + n random bytes in hex.
func newID(prefix string, n int) string { return prefix + hex.EncodeToString(randomBytes(n)) }

// NewCallID returns a random lowercase UUID (version 4).
func NewCallID() string {
	b := randomBytes(16)
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	h := hex.EncodeToString(b)
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

// CreatePairingCode makes a one-time pairing code: 128 random bits,
// URL-safe, valid for Config.PairingCodeTTL. Only its hash is stored, so the
// database alone cannot be used to pair. Building the simlink:// link is the
// caller's job (it knows the public root URL and the home key).
func (s *Service) CreatePairingCode(ctx context.Context) (string, time.Time, error) {
	code := base64.RawURLEncoding.EncodeToString(randomBytes(16))
	now := s.clock.Now()
	exp := now.Add(s.cfg.PairingCodeTTL)
	err := s.st.Update(ctx, func(tx *store.Tx) error {
		return tx.InsertPairingCode(ctx, hashSecret(code), now.UnixMilli(), exp.UnixMilli())
	})
	if err != nil {
		return "", time.Time{}, err
	}
	s.log.Info("pairing code created", "expires", exp.Format(time.RFC3339))
	return code, exp, nil
}

// PairRequest is POST /v1/pair.
type PairRequest struct {
	Code       string
	DeviceName string
	StaticKey  []byte // the device's Noise static key in sealed mode, nil in plaintext mode
	Source     string // rate-limit key: the client's address
}

// PairResult is the 200 response of POST /v1/pair.
type PairResult struct {
	DeviceID string `json:"device_id"`
	Token    string `json:"token"`
	PushKey  string `json:"push_key"`
}

const maxDeviceName = 100

// Pair consumes a pairing code and registers a new device. The bearer token
// is 256 random bits and only its hash is stored; push_key is 32 random
// bytes for the push body encryption of docs/api.md 5.4.
func (s *Service) Pair(ctx context.Context, req PairRequest) (PairResult, error) {
	if !s.pairLimit.allow(req.Source, s.clock.Now()) {
		s.log.Warn("pairing rate limited")
		return PairResult{}, ErrRateLimited
	}
	if req.Code == "" {
		return PairResult{}, BadRequest("缺少字段或类型不对：code")
	}
	name := strings.TrimSpace(req.DeviceName)
	if utf8.RuneCountInString(name) > maxDeviceName {
		name = string([]rune(name)[:maxDeviceName])
	}
	token := base64.RawURLEncoding.EncodeToString(randomBytes(32))
	pushKey := randomBytes(32)
	now := s.nowMS()
	dev := store.Device{
		ID: newID("d_", 6), Name: name, TokenHash: hashSecret(token), PushKey: pushKey,
		StaticKey: req.StaticKey, CreatedMS: now, LastSeenMS: now,
	}
	err := s.st.Update(ctx, func(tx *store.Tx) error {
		ok, err := tx.ConsumePairingCode(ctx, hashSecret(req.Code), now)
		if err != nil {
			return err
		}
		if !ok {
			return ErrBadCode
		}
		if err := tx.InsertDevice(ctx, dev); err != nil {
			if errors.Is(err, store.ErrConflict) {
				return &Error{Status: ErrConflict.Status, Code: ErrConflict.Code, Message: "这台设备的密钥已经配对过"}
			}
			return err
		}
		return nil
	})
	if err != nil {
		if errors.Is(err, ErrBadCode) {
			s.log.Warn("pairing refused: bad or expired code")
		}
		return PairResult{}, err
	}
	s.log.Info("device paired", "device", dev.ID, "sealed", len(req.StaticKey) > 0)
	return PairResult{DeviceID: dev.ID, Token: token, PushKey: base64.StdEncoding.EncodeToString(pushKey)}, nil
}

// Authenticate returns the device holding a bearer token, or
// ErrUnauthorized.
func (s *Service) Authenticate(ctx context.Context, token string) (store.Device, error) {
	if token == "" {
		return store.Device{}, ErrUnauthorized
	}
	var d store.Device
	err := s.st.View(ctx, func(tx *store.Tx) error {
		var err error
		d, err = tx.DeviceByTokenHash(ctx, hashSecret(token))
		return err
	})
	if errors.Is(err, store.ErrNotFound) {
		return store.Device{}, ErrUnauthorized
	}
	if err != nil {
		return store.Device{}, err
	}
	s.touch(ctx, d)
	return d, nil
}

// DeviceByStaticKey returns the device registered with a Noise static key,
// or ErrUnauthorized.
func (s *Service) DeviceByStaticKey(ctx context.Context, key []byte) (store.Device, error) {
	var d store.Device
	err := s.st.View(ctx, func(tx *store.Tx) error {
		var err error
		d, err = tx.DeviceByStaticKey(ctx, key)
		return err
	})
	if errors.Is(err, store.ErrNotFound) {
		return store.Device{}, ErrUnauthorized
	}
	if err != nil {
		return store.Device{}, err
	}
	s.touch(ctx, d)
	return d, nil
}

// DeviceIDByStaticKey is DeviceByStaticKey for the sealed transport, which
// only needs to know whether a handshake key belongs to a paired device.
// It returns ok=false (and no error) for an unknown key.
func (s *Service) DeviceIDByStaticKey(ctx context.Context, key []byte) (id string, ok bool, err error) {
	d, err := s.DeviceByStaticKey(ctx, key)
	if errors.Is(err, ErrUnauthorized) {
		return "", false, nil
	}
	if err != nil {
		return "", false, err
	}
	return d.ID, true, nil
}

// touch records last-seen at most once a minute per device.
func (s *Service) touch(ctx context.Context, d store.Device) {
	now := s.nowMS()
	s.seenMu.Lock()
	last := max(s.seen[d.ID], d.LastSeenMS)
	if now-last < 60_000 {
		s.seenMu.Unlock()
		return
	}
	s.seen[d.ID] = now
	s.seenMu.Unlock()
	if err := s.st.Update(ctx, func(tx *store.Tx) error { return tx.TouchDevice(ctx, d.ID, now) }); err != nil && ctx.Err() == nil {
		s.log.Warn("record last seen", "device", d.ID, "err", err)
	}
}

const maxDeviceField = 512

// UpdateDevice merges reported device info (PUT /v1/device).
func (s *Service) UpdateDevice(ctx context.Context, deviceID string, info store.DeviceInfo) error {
	for _, f := range []*string{info.Name, info.APNsToken, info.VoIPToken, info.PushEnv, info.BundleID, info.AppVersion, info.OSVersion, info.Locale} {
		if f != nil && len(*f) > maxDeviceField {
			return BadRequest("字段太长")
		}
	}
	if info.Name != nil && strings.TrimSpace(*info.Name) == "" {
		info.Name = nil // an empty name does not replace the one from pairing
	}
	err := s.st.Update(ctx, func(tx *store.Tx) error { return tx.UpdateDeviceInfo(ctx, deviceID, info) })
	if errors.Is(err, store.ErrNotFound) {
		return ErrUnauthorized
	}
	if err != nil {
		return err
	}
	attrs := []any{"device", deviceID}
	if info.APNsToken != nil {
		attrs = append(attrs, "apns_token", numbers.MaskToken(*info.APNsToken))
	}
	if info.VoIPToken != nil {
		attrs = append(attrs, "voip_token", numbers.MaskToken(*info.VoIPToken))
	}
	if info.PushEnv != nil {
		attrs = append(attrs, "push_env", *info.PushEnv)
	}
	if info.AppVersion != nil {
		attrs = append(attrs, "app_version", *info.AppVersion)
	}
	s.log.Info("device info updated", attrs...)
	return nil
}

// Unpair removes a device: its token stops working at once, its push
// tokens and static key are forgotten and its streams are closed. Unpairing
// an unknown device is ErrNotFound.
func (s *Service) Unpair(ctx context.Context, deviceID string) error {
	var d store.Device
	err := s.st.Update(ctx, func(tx *store.Tx) error {
		var err error
		if d, err = tx.DeviceByID(ctx, deviceID); err != nil {
			return err
		}
		_, err = tx.DeleteDevice(ctx, deviceID)
		return err
	})
	if errors.Is(err, store.ErrNotFound) {
		return NotFound("设备不存在")
	}
	if err != nil {
		return err
	}
	s.seenMu.Lock()
	delete(s.seen, deviceID)
	s.seenMu.Unlock()
	s.hub.CloseDevice(deviceID)
	if f := s.unpaired.Load(); f != nil {
		(*f)(deviceID, d.StaticKey)
	}
	s.log.Info("device unpaired", "device", deviceID)
	return nil
}

// ListPairedDevices returns all paired devices.
func (s *Service) ListPairedDevices(ctx context.Context) ([]store.Device, error) {
	var out []store.Device
	err := s.st.View(ctx, func(tx *store.Tx) error {
		var err error
		out, err = tx.ListDevices(ctx)
		return err
	})
	return out, err
}

// ClearPushToken forgets a push token APNs reported as dead (410, or 400
// BadDeviceToken), but only if the device still holds that exact token.
func (s *Service) ClearPushToken(ctx context.Context, deviceID string, kind store.PushTokenKind, token string) error {
	var removed bool
	err := s.st.Update(ctx, func(tx *store.Tx) error {
		var err error
		removed, err = tx.ClearPushToken(ctx, deviceID, kind, token)
		return err
	})
	if err == nil && removed {
		s.log.Info("dead push token removed", "device", deviceID, "voip", kind == store.VoIPToken, "token", numbers.MaskToken(token))
	}
	return err
}

// ClaimVoIPPush records, durably, that a VoIP push for (callID, deviceID)
// is about to be attempted. It returns false if one was attempted before:
// at most one VoIP push per call and device, even across restarts (5.1).
func (s *Service) ClaimVoIPPush(ctx context.Context, callID, deviceID string) (bool, error) {
	var ok bool
	err := s.st.Update(ctx, func(tx *store.Tx) error {
		var err error
		ok, err = tx.ClaimVoIPPush(ctx, strings.ToLower(callID), deviceID, s.nowMS())
		return err
	})
	return ok, err
}

// sealedKey is the context key of the sealed transport's peer identity.
type sealedKey struct{}

// WithSealedPeer marks a request as having arrived over a Noise session
// whose initiator proved possession of staticKey. The HTTP handler then
// ignores the Authorization header: a known key is that device, an unknown
// key may only call POST /v1/pair (which registers it), anything else is
// 401 (docs/transport.md 4.2).
func WithSealedPeer(ctx context.Context, staticKey []byte) context.Context {
	k := append([]byte(nil), staticKey...)
	return context.WithValue(ctx, sealedKey{}, k)
}

// SealedPeer returns the static key set by WithSealedPeer.
func SealedPeer(ctx context.Context) ([]byte, bool) {
	k, ok := ctx.Value(sealedKey{}).([]byte)
	return k, ok
}
