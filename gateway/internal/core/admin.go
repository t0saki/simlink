package core

import (
	"context"

	"simlink/gateway/internal/store"
)

// Health is a status dump for the local admin interface. It holds counts
// and states only: no numbers, bodies or secrets.
type Health struct {
	Modem          ModemJSON `json:"modem"`
	ModemNumberSet bool      `json:"modem_number_known"`
	Epoch          string    `json:"epoch"`
	HeadSeq        int64     `json:"head_seq"`
	FloorSeq       int64     `json:"floor_seq"`
	Changes        int       `json:"changes"`
	Messages       int       `json:"messages"`
	Unread         int       `json:"unread"`
	UnseenMissed   int       `json:"unseen_missed"`
	QueuedSMS      int       `json:"queued_sms"`
	SMSParts       int       `json:"sms_parts"`
	PendingParts   int       `json:"pending_sms_parts"`
	LiveCalls      int       `json:"live_calls"`
	Devices        int       `json:"devices"`
	Streams        int       `json:"streams"`
	ServerTS       int64     `json:"server_ts"`
	Version        string    `json:"version"`
}

// Health collects the admin status dump.
func (s *Service) Health(ctx context.Context) (Health, error) {
	st := s.ModemStatus()
	h := Health{Modem: modemJSON(st), ModemNumberSet: st.Number != "", Epoch: s.st.Epoch(),
		Streams: s.hub.Count(), ServerTS: s.nowMS(), Version: s.cfg.Version}
	err := s.st.View(ctx, func(tx *store.Tx) error {
		var err error
		if h.HeadSeq, err = tx.HeadSeq(ctx); err != nil {
			return err
		}
		if h.FloorSeq, err = tx.FloorSeq(ctx); err != nil {
			return err
		}
		if h.Changes, err = tx.CountChanges(ctx); err != nil {
			return err
		}
		if h.Messages, err = tx.CountMessages(ctx); err != nil {
			return err
		}
		if h.Unread, err = tx.UnreadCount(ctx); err != nil {
			return err
		}
		if h.UnseenMissed, err = tx.UnseenMissedCount(ctx); err != nil {
			return err
		}
		q, err := tx.MessagesWithStatus(ctx, store.StatusQueued, store.StatusSending)
		if err != nil {
			return err
		}
		h.QueuedSMS = len(q)
		if h.SMSParts, h.PendingParts, err = tx.CountParts(ctx); err != nil {
			return err
		}
		live, err := tx.LiveCalls(ctx)
		if err != nil {
			return err
		}
		h.LiveCalls = len(live)
		devs, err := tx.ListDevices(ctx)
		h.Devices = len(devs)
		return err
	})
	return h, err
}
