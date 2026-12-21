package core

import (
	"context"

	"simlink/gateway/internal/store"
)

// PushTarget is everything a push implementation needs about one device
// (docs/api.md 5.0–5.4): where to send (tokens, environment, topic), how to
// encrypt the body and derive thread-id (PushKey: the raw 32 bytes behind
// the base64 push_key), and the badge to show (unread SMS plus unseen missed
// calls, computed after the event being announced).
type PushTarget struct {
	DeviceID  string
	APNsToken string // "" if the app never reported one: skip alerts
	VoIPToken string // "" if the app never reported one: skip VoIP pushes
	PushEnv   string // "sandbox", "production" or "" (treat as sandbox)
	BundleID  string // apns-topic; VoIP uses BundleID + ".voip"
	PushKey   []byte
	Badge     int
}

// Notifier sends push notifications. Implementations must return quickly
// (queue and send in the background) and must not call back into the
// service synchronously from these methods. Results come back through
// Service.ClearPushToken (dead tokens) and Service.ClaimVoIPPush (which the
// implementation calls before each VoIP push, to send at most one per call
// and device).
type Notifier interface {
	// NotifyIncomingCall is called once when an incoming call record is
	// created while the call is still ringing (5.1). Targets include every
	// paired device; those without a VoIP token are to be skipped.
	NotifyIncomingCall(ctx context.Context, call store.Call, targets []PushTarget)
	// NotifySMS is called once per received message (5.2).
	NotifySMS(ctx context.Context, msg store.Message, targets []PushTarget)
	// NotifyMissedCall is called once when an incoming call ends as missed
	// (5.3).
	NotifyMissedCall(ctx context.Context, call store.Call, targets []PushTarget)
}

// Badge is the app icon badge: unread received messages plus unseen
// missed calls. It is the same for every device today; the device id is
// there so per-device read state can be added without changing callers.
func (s *Service) Badge(ctx context.Context, deviceID string) (int, error) {
	var n int
	err := s.st.View(ctx, func(tx *store.Tx) error {
		u, err := tx.UnreadCount(ctx)
		if err != nil {
			return err
		}
		m, err := tx.UnseenMissedCount(ctx)
		n = u + m
		return err
	})
	return n, err
}

// PushTargets lists every paired device with its current badge.
func (s *Service) PushTargets(ctx context.Context) ([]PushTarget, error) {
	var out []PushTarget
	err := s.st.View(ctx, func(tx *store.Tx) error {
		devs, err := tx.ListDevices(ctx)
		if err != nil {
			return err
		}
		u, err := tx.UnreadCount(ctx)
		if err != nil {
			return err
		}
		m, err := tx.UnseenMissedCount(ctx)
		if err != nil {
			return err
		}
		for _, d := range devs {
			out = append(out, PushTarget{
				DeviceID: d.ID, APNsToken: d.APNsToken, VoIPToken: d.VoIPToken, PushEnv: d.PushEnv,
				BundleID: d.BundleID, PushKey: append([]byte(nil), d.PushKey...), Badge: u + m,
			})
		}
		return nil
	})
	return out, err
}

// notify hands one notifier call to the notification worker, which runs
// them in order (so badges never go backwards) with fresh targets. It never
// blocks the caller: if the queue is full the notification is dropped and
// logged, which only costs a push the app's next sync makes up for.
func (s *Service) notify(what string, call func(ctx context.Context, n Notifier, targets []PushTarget)) {
	p := s.notifier.Load()
	if p == nil {
		return
	}
	n := *p
	job := func(ctx context.Context) {
		targets, err := s.PushTargets(ctx)
		if err != nil {
			if ctx.Err() == nil {
				s.log.Error("list push targets", "push", what, "err", err)
			}
			return
		}
		if len(targets) > 0 {
			call(ctx, n, targets)
		}
	}
	select {
	case s.notifyQ <- job:
	default:
		s.log.Error("notification queue full, push dropped", "push", what)
	}
}

// runNotifications is the notification worker.
func (s *Service) runNotifications(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case job := <-s.notifyQ:
			job(ctx)
		}
	}
}
