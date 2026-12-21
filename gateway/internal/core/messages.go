package core

import (
	"context"
	"errors"
	"fmt"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/numbers"
	"simlink/gateway/internal/store"
)

// Readable failure reasons for the message "error" field. They are shown
// to the user, so they say what happened without internals.
const (
	errSendOffline     = "模块不在线，短信未发出"
	errSendFailed      = "运营商拒绝发送或网络出错"
	errSendTimeout     = "发送超时，可能已发出"
	errSendInterrupted = "网关重启时这条短信还没确认发出，可能已发出也可能没有；为避免重复，没有自动重发"
	errSendNotStarted  = "网关重启时这条短信还在排队，没有发出"
	errSendUnconfirmed = "模块没有确认这条短信是否发出，可能已发出也可能没有；为避免重复，没有自动重发"
	errSendPartial     = "长短信只发出了前面一部分，其余没有发出；重发会把整条再发一次"
)

// SendMessage handles POST /v1/messages (docs/api.md 3.4). It returns the
// message and whether it was created now (201) or found by its client_id
// (200). The client_id check comes first, so a retry is answered with the
// original message whatever it carries and whatever the module's state;
// validation, limits and the module check apply only to new messages, and
// the message is only queued if the module is online at submit time.
func (s *Service) SendMessage(ctx context.Context, deviceID, to, body, clientID string) (store.Message, bool, error) {
	if clientID != "" {
		var m store.Message
		var found bool
		err := s.st.View(ctx, func(tx *store.Tx) error {
			var err error
			m, found, err = tx.LookupClientID(ctx, clientID)
			return err
		})
		if err != nil {
			return store.Message{}, false, err
		}
		if found {
			return m, false, nil
		}
	}
	if body == "" {
		return store.Message{}, false, BadRequest("缺少字段或类型不对：body")
	}
	peer := numbers.Normalize(to)
	if !numbers.ValidRecipient(peer) {
		return store.Message{}, false, BadRequest("号码不合法")
	}
	if n := utf8.RuneCountInString(body); n > s.cfg.SMSMaxChars {
		return store.Message{}, false, &Error{Status: ErrTooLong.Status, Code: ErrTooLong.Code,
			Message: fmt.Sprintf("短信超过 %d 字", s.cfg.SMSMaxChars)}
	}
	if !s.ModemStatus().Online {
		return store.Message{}, false, ErrModemOffline
	}
	if !s.sendLimit.allow(deviceID, s.clock.Now()) {
		return store.Message{}, false, ErrRateLimited
	}
	m := store.Message{
		ID: newID("m_", 8), Peer: peer, Direction: store.DirOut, Body: body, TS: s.nowMS(),
		Status: store.StatusQueued, Read: true, ClientID: clientID,
	}
	var existing store.Message
	raced := false
	err := s.appendAndNotify(ctx, func(tx *store.Tx) error {
		if clientID != "" {
			// A concurrent request with the same client_id may have won
			// between the lookup above and this transaction.
			got, found, err := tx.LookupClientID(ctx, clientID)
			if err != nil {
				return err
			}
			if found {
				existing, raced = got, true
				return nil
			}
		}
		if err := tx.InsertMessage(ctx, m); err != nil {
			return err
		}
		if clientID != "" {
			if err := tx.PutClientID(ctx, clientID, m, m.TS); err != nil {
				return err
			}
		}
		_, err := tx.AppendChange(ctx, store.ChangeMessageUpsert, store.MessageKey(m.ID), 0, m)
		return err
	})
	if err != nil {
		return store.Message{}, false, err
	}
	if raced {
		return existing, false, nil
	}
	s.log.Info("sms queued", "id", m.ID, "to", numbers.Mask(peer), "chars", utf8.RuneCountInString(body))
	select {
	case s.sendWake <- struct{}{}:
	default:
	}
	return m, true, nil
}

// failInterruptedSends marks messages a previous run left queued or
// sending as failed. Re-sending one that was sending could duplicate an SMS
// the module already handed to the network; one still queued was never
// tried, and its reason says so.
func (s *Service) failInterruptedSends(ctx context.Context) error {
	var n int
	err := s.appendAndNotify(ctx, func(tx *store.Tx) error {
		ms, err := tx.MessagesWithStatus(ctx, store.StatusQueued, store.StatusSending)
		if err != nil {
			return err
		}
		for _, m := range ms {
			if m.Direction != store.DirOut {
				continue
			}
			reason := errSendInterrupted
			if m.Status == store.StatusQueued {
				reason = errSendNotStarted
			}
			m.Status, m.Error = store.StatusFailed, reason
			if err := tx.UpdateMessage(ctx, m); err != nil {
				return err
			}
			if _, err := tx.AppendChange(ctx, store.ChangeMessageUpsert, store.MessageKey(m.ID), 0, m); err != nil {
				return err
			}
			n++
		}
		return nil
	})
	if n > 0 {
		s.log.Warn("outgoing messages interrupted by a restart marked failed", "count", n)
	}
	return err
}

// runSender sends queued messages one at a time until ctx ends.
func (s *Service) runSender(ctx context.Context) {
	for {
		m, ok, err := s.nextQueued(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			s.log.Error("read send queue", "err", err)
		}
		if !ok {
			select {
			case <-ctx.Done():
				return
			case <-s.sendWake:
			}
			continue
		}
		s.sendOne(ctx, m)
	}
}

func (s *Service) nextQueued(ctx context.Context) (store.Message, bool, error) {
	var ms []store.Message
	err := s.st.View(ctx, func(tx *store.Tx) error {
		var err error
		ms, err = tx.MessagesWithStatus(ctx, store.StatusQueued)
		return err
	})
	for _, m := range ms {
		if m.Direction == store.DirOut {
			return m, true, err
		}
	}
	return store.Message{}, false, err
}

// setStatus moves a message to a new status. It reports false if the
// message is gone (deleted by the user meanwhile).
func (s *Service) setStatus(ctx context.Context, id, status, reason string) (bool, error) {
	exists := true
	err := s.appendAndNotify(ctx, func(tx *store.Tx) error {
		m, err := tx.GetMessage(ctx, id)
		if errors.Is(err, store.ErrNotFound) {
			exists = false
			return nil
		}
		if err != nil {
			return err
		}
		m.Status, m.Error = status, reason
		if err := tx.UpdateMessage(ctx, m); err != nil {
			return err
		}
		_, err = tx.AppendChange(ctx, store.ChangeMessageUpsert, store.MessageKey(m.ID), 0, m)
		return err
	})
	return exists, err
}

func (s *Service) sendOne(ctx context.Context, m store.Message) {
	ok, err := s.setStatus(ctx, m.ID, store.StatusSending, "")
	if err != nil {
		if ctx.Err() == nil {
			s.log.Error("mark message sending", "id", m.ID, "err", err)
			// Do not spin on a broken database: the message stays queued
			// and is tried again after a pause.
			t := time.NewTimer(5 * time.Second)
			defer t.Stop()
			select {
			case <-ctx.Done():
			case <-t.C:
			}
		}
		return
	}
	if !ok {
		return
	}
	// A shutdown does not cancel the send at once, which could cut a long
	// SMS between parts: it gets SendDrain to finish (Run waits for it).
	sendCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), s.cfg.SendTimeout)
	sent := make(chan struct{})
	var abandoned atomic.Bool
	go func() {
		select {
		case <-sent:
			return
		case <-ctx.Done():
		}
		t := time.NewTimer(s.cfg.SendDrain)
		defer t.Stop()
		select {
		case <-sent:
		case <-t.C:
			abandoned.Store(true)
			cancel()
		}
	}()
	err = s.mdm.SendSMS(sendCtx, m.Peer, m.Body)
	close(sent)
	timedOut := errors.Is(sendCtx.Err(), context.DeadlineExceeded)
	cancel()
	if err != nil && abandoned.Load() {
		// Shut down before the send finished: leave it "sending"; the next
		// start marks it failed rather than risk sending it twice.
		return
	}
	status, reason := store.StatusSent, ""
	switch {
	case err == nil:
	case errors.Is(err, modem.ErrSMSUnconfirmed):
		status, reason = store.StatusFailed, errSendUnconfirmed
	case errors.Is(err, modem.ErrOffline):
		status, reason = store.StatusFailed, errSendOffline
	case timedOut:
		status, reason = store.StatusFailed, errSendTimeout
	case errors.Is(err, modem.ErrSMSPartlySent):
		status, reason = store.StatusFailed, errSendPartial
	default:
		status, reason = store.StatusFailed, errSendFailed
	}
	if err != nil {
		s.log.Warn("sms send failed", "id", m.ID, "to", numbers.Mask(m.Peer), "err", err)
	} else {
		s.log.Info("sms sent", "id", m.ID, "to", numbers.Mask(m.Peer))
	}
	// The outcome must be recorded even if the request context is being
	// torn down, so use a short independent context.
	if _, err := s.setStatus(context.WithoutCancel(ctx), m.ID, status, reason); err != nil {
		s.log.Error("record send result", "id", m.ID, "err", err)
	}
}

// DeleteMessage deletes one message (idempotent).
func (s *Service) DeleteMessage(ctx context.Context, id string) error {
	return s.appendAndNotify(ctx, func(tx *store.Tx) error {
		existed, err := tx.DeleteMessage(ctx, id)
		if err != nil || !existed {
			return err
		}
		_, err = tx.AppendChange(ctx, store.ChangeMessageDelete, store.MessageKey(id), 0, map[string]string{"id": id})
		return err
	})
}

type threadBound struct {
	Peer string `json:"peer"`
	UpTo int64  `json:"up_to_ts"`
}

// ReadThread marks received messages of peer with ts ≤ upTo as read. The
// empty peer (withheld numbers) is a valid thread.
func (s *Service) ReadThread(ctx context.Context, peer string, upTo int64) error {
	return s.appendAndNotify(ctx, func(tx *store.Tx) error {
		if _, err := tx.MarkThreadRead(ctx, peer, upTo); err != nil {
			return err
		}
		_, err := tx.AppendChange(ctx, store.ChangeThreadRead, store.ThreadReadKey(peer), upTo, threadBound{peer, upTo})
		return err
	})
}

// DeleteThread deletes messages of peer with ts ≤ upTo; later ones stay,
// so a delete that arrives late cannot take a newer message with it.
func (s *Service) DeleteThread(ctx context.Context, peer string, upTo int64) error {
	return s.appendAndNotify(ctx, func(tx *store.Tx) error {
		ids, err := tx.DeleteThread(ctx, peer, upTo)
		if err != nil {
			return err
		}
		keys := make([]string, len(ids))
		for i, id := range ids {
			keys[i] = store.MessageKey(id)
		}
		if err := tx.DropChanges(ctx, keys...); err != nil {
			return err
		}
		_, err = tx.AppendChange(ctx, store.ChangeThreadDelete, store.ThreadDelKey(peer), upTo, threadBound{peer, upTo})
		return err
	})
}
