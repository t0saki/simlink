package main

import (
	"context"
	"log/slog"
	"sync"
	"time"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/push"
	"simlink/gateway/internal/store"
)

// pushSender is what the adapter needs from *push.Sender.
type pushSender interface {
	SendIncomingCall(ctx context.Context, call push.IncomingCall, devices []push.Device) error
	SendSMS(ctx context.Context, msg push.SMS, dev push.Device, badge int) error
	SendMissedCall(ctx context.Context, call push.MissedCall, dev push.Device, badge int) error
}

// notifier adapts a push sender to core.Notifier: it maps core's records
// and targets to push's types. Core runs these calls on its notification
// worker; the sender only queues, so they return quickly.
type notifier struct {
	sender pushSender
	log    *slog.Logger
}

var _ core.Notifier = (*notifier)(nil)

func pushDevice(t core.PushTarget) push.Device {
	return push.Device{ID: t.DeviceID, APNsToken: t.APNsToken, VoIPToken: t.VoIPToken,
		PushEnv: t.PushEnv, BundleID: t.BundleID, PushKey: t.PushKey}
}

func (n *notifier) NotifyIncomingCall(ctx context.Context, c store.Call, targets []core.PushTarget) {
	devs := make([]push.Device, 0, len(targets))
	for _, t := range targets {
		devs = append(devs, pushDevice(t))
	}
	err := n.sender.SendIncomingCall(ctx, push.IncomingCall{CallID: c.ID, From: c.Peer, TS: c.StartTS}, devs)
	if err != nil {
		n.log.Warn("push: incoming call not queued", "call", c.ID, "err", err)
	}
}

func (n *notifier) NotifySMS(ctx context.Context, m store.Message, targets []core.PushTarget) {
	msg := push.SMS{ID: m.ID, Peer: m.Peer, Body: m.Body, TS: m.TS}
	for _, t := range targets {
		if err := n.sender.SendSMS(ctx, msg, pushDevice(t), t.Badge); err != nil {
			n.log.Warn("push: message alert not queued", "message", m.ID, "device", t.DeviceID, "err", err)
		}
	}
}

func (n *notifier) NotifyMissedCall(ctx context.Context, c store.Call, targets []core.PushTarget) {
	mc := push.MissedCall{CallID: c.ID, Peer: c.Peer, StartTS: c.StartTS}
	for _, t := range targets {
		if err := n.sender.SendMissedCall(ctx, mc, pushDevice(t), t.Badge); err != nil {
			n.log.Warn("push: missed-call alert not queued", "call", c.ID, "device", t.DeviceID, "err", err)
		}
	}
}

// pushCallbacks connects the sender's result callbacks to core.
type pushCallbacks struct{ svc *core.Service }

func (p pushCallbacks) RemoveToken(ctx context.Context, deviceID string, kind push.Kind, token string) error {
	k := store.APNsToken
	if kind == push.KindVoIP {
		k = store.VoIPToken
	}
	return p.svc.ClearPushToken(ctx, deviceID, k, token)
}

func (p pushCallbacks) ClaimVoIP(ctx context.Context, callID, deviceID string) (bool, error) {
	return p.svc.ClaimVoIPPush(ctx, callID, deviceID)
}

// deliveryRecord is one push attempt as the admin API shows it. Like
// push.Delivery it holds no personal data: the token is masked and there
// is no payload.
type deliveryRecord struct {
	TS       int64  `json:"ts"`
	Kind     string `json:"kind"`
	Type     string `json:"type"`
	Ref      string `json:"ref"`
	DeviceID string `json:"device_id"`
	Token    string `json:"token,omitempty"`
	Env      string `json:"env,omitempty"`
	Skipped  string `json:"skipped,omitempty"`
	Outcome  string `json:"outcome,omitempty"`
	Status   int    `json:"status,omitempty"`
	Reason   string `json:"reason,omitempty"`
	Removed  bool   `json:"token_removed,omitempty"`
}

// deliveryLog keeps the most recent push results for troubleshooting.
type deliveryLog struct {
	mu   sync.Mutex
	max  int
	list []deliveryRecord
}

func newDeliveryLog(max int) *deliveryLog { return &deliveryLog{max: max} }

func (l *deliveryLog) add(d push.Delivery) {
	r := deliveryRecord{
		TS: time.Now().UnixMilli(), Kind: d.Kind.String(), Type: d.Type, Ref: d.Ref, DeviceID: d.DeviceID,
		Token: d.Token, Env: string(d.Env), Skipped: d.Skipped, Removed: d.TokenRemoved,
	}
	if d.Skipped == "" {
		r.Outcome, r.Status, r.Reason = d.Result.Outcome.String(), d.Result.Status, d.Result.Reason
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	l.list = append(l.list, r)
	if over := len(l.list) - l.max; over > 0 {
		l.list = append([]deliveryRecord(nil), l.list[over:]...)
	}
}

func (l *deliveryLog) snapshot() []deliveryRecord {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]deliveryRecord{}, l.list...)
}
