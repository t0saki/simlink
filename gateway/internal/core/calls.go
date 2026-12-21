package core

import (
	"context"
	"errors"
	"strings"

	"simlink/gateway/internal/numbers"
	"simlink/gateway/internal/store"
)

// CallController performs call control for the HTTP endpoints of
// docs/api.md 3.8. The service only calls it for calls that exist and are
// still in progress; unknown and finished calls are answered from the
// stored record. Errors should be *Error values (or modem errors, which
// map to modem_offline / busy).
type CallController interface {
	// Ready is POST /v1/calls/{id}/ready: state "ringing", or "ended" with
	// the result if the call ended meanwhile.
	Ready(ctx context.Context, deviceID, callID string) (state, result string, err error)
	// Reject declines a ringing incoming call (result "rejected").
	Reject(ctx context.Context, deviceID, callID string) error
	// Hangup ends the call in whatever phase it is (answered → "answered",
	// unanswered outgoing → "cancelled", unanswered incoming → "missed").
	Hangup(ctx context.Context, deviceID, callID string) error
}

// ReadyResponse is the body of POST /v1/calls/{id}/ready.
type ReadyResponse struct {
	State  string `json:"state"`
	Result string `json:"result,omitempty"`
}

// normalizeSeen applies the rule of docs/api.md 3.6: only missed calls can
// be unseen; outgoing and finished non-missed calls are always seen, and a
// ringing incoming call is not seen yet.
func normalizeSeen(c *store.Call) {
	switch {
	case c.Direction == store.DirOut:
		c.Seen = true
	case c.Result == "":
		c.Seen = false
	case c.Result != store.ResultMissed:
		c.Seen = true
	}
}

func validResult(r string) bool {
	switch r {
	case "", store.ResultAnswered, store.ResultMissed, store.ResultRejected, store.ResultCancelled, store.ResultBusy, store.ResultFailed:
		return true
	}
	return false
}

// CreateCall stores a new call record, appends call.upsert and, for a call
// in progress, publishes the "call" stream event. The id is lowercased (a
// random UUID if empty), the peer normalised, StartTS defaults to now.
//
// Notifications follow from the record: an incoming call created ringing
// triggers Notifier.NotifyIncomingCall (the VoIP push); an incoming call
// created already missed (e.g. a second call during a call) triggers
// Notifier.NotifyMissedCall. An existing id is ErrConflict.
func (s *Service) CreateCall(ctx context.Context, c store.Call) (store.Call, error) {
	c.ID = strings.ToLower(c.ID)
	if c.ID == "" {
		c.ID = NewCallID()
	}
	if c.Direction != store.DirIn && c.Direction != store.DirOut {
		return store.Call{}, BadRequest("direction 只能是 in 或 out")
	}
	if !validResult(c.Result) {
		return store.Call{}, BadRequest("未知的通话结果")
	}
	c.Peer = numbers.Normalize(c.Peer)
	if c.StartTS == 0 {
		c.StartTS = s.nowMS()
	}
	normalizeSeen(&c)
	err := s.appendAndNotify(ctx, func(tx *store.Tx) error {
		if err := tx.InsertCall(ctx, c); err != nil {
			if errors.Is(err, store.ErrConflict) {
				return &Error{Status: ErrConflict.Status, Code: ErrConflict.Code, Message: "call_id 已被占用"}
			}
			return err
		}
		_, err := tx.AppendChange(ctx, store.ChangeCallUpsert, store.CallKey(c.ID), 0, c)
		return err
	})
	if err != nil {
		return store.Call{}, err
	}
	s.log.Info("call created", "id", c.ID, "dir", c.Direction, "peer", numbers.Mask(c.Peer), "result", c.Result)
	if c.Live() {
		s.Publish(EventCall, c)
	}
	if c.Direction == store.DirIn {
		switch c.Result {
		case "":
			s.notify("voip", func(ctx context.Context, n Notifier, t []PushTarget) { n.NotifyIncomingCall(ctx, c, t) })
		case store.ResultMissed:
			s.notify("missed", func(ctx context.Context, n Notifier, t []PushTarget) { n.NotifyMissedCall(ctx, c, t) })
		}
	}
	return c, nil
}

// UpdateCall changes a call record atomically: fn edits a copy of the
// current record and the result is stored. If anything the app sees
// changed, call.upsert is appended; if the call was in progress before the
// change, the "call" stream event is published (answer, end). A change of
// Owner alone is stored without either. An incoming call ending as missed
// triggers Notifier.NotifyMissedCall. Ended calls cannot be reopened
// (CallEnded error); the id and direction cannot change.
func (s *Service) UpdateCall(ctx context.Context, id string, fn func(c *store.Call) error) (store.Call, error) {
	id = strings.ToLower(id)
	var prev, c store.Call
	changed := false
	err := s.appendAndNotify(ctx, func(tx *store.Tx) error {
		var err error
		prev, err = tx.GetCall(ctx, id)
		if errors.Is(err, store.ErrNotFound) {
			return NotFound("通话不存在")
		}
		if err != nil {
			return err
		}
		c = prev
		if err := fn(&c); err != nil {
			return err
		}
		c.ID, c.Direction = prev.ID, prev.Direction
		c.Peer = numbers.Normalize(c.Peer)
		if !validResult(c.Result) {
			return BadRequest("未知的通话结果")
		}
		if !prev.Live() && c.Live() {
			return CallEnded(prev)
		}
		normalizeSeen(&c)
		if c == prev {
			return nil
		}
		if err := tx.UpdateCall(ctx, c); err != nil {
			return err
		}
		visible := c
		visible.Owner = prev.Owner
		if visible == prev {
			return nil
		}
		changed = true
		_, err = tx.AppendChange(ctx, store.ChangeCallUpsert, store.CallKey(c.ID), 0, c)
		return err
	})
	if err != nil {
		return store.Call{}, err
	}
	if !changed {
		return c, nil
	}
	if prev.Live() {
		s.Publish(EventCall, c)
	}
	if prev.Live() && !c.Live() {
		s.log.Info("call ended", "id", c.ID, "result", c.Result)
		if c.Direction == store.DirIn && c.Result == store.ResultMissed {
			s.notify("missed", func(ctx context.Context, n Notifier, t []PushTarget) { n.NotifyMissedCall(ctx, c, t) })
		}
	}
	return c, nil
}

// MarkCallAnswered records that the call was answered, by deviceID if
// given (it becomes the owner). Answering twice keeps the first time.
func (s *Service) MarkCallAnswered(ctx context.Context, id, deviceID string) (store.Call, error) {
	return s.UpdateCall(ctx, id, func(c *store.Call) error {
		if !c.Live() {
			return CallEnded(*c)
		}
		if c.AnswerTS == 0 {
			c.AnswerTS = s.nowMS()
		}
		if deviceID != "" {
			c.Owner = deviceID
		}
		return nil
	})
}

// EndCall finishes a call in progress with result; an empty result means
// "answered" if the call was answered, otherwise "missed" for incoming and
// "cancelled" for outgoing calls. Ending a finished call is a CallEnded
// error carrying the record.
func (s *Service) EndCall(ctx context.Context, id, result string) (store.Call, error) {
	return s.UpdateCall(ctx, id, func(c *store.Call) error {
		if !c.Live() {
			return CallEnded(*c)
		}
		c.EndTS = s.nowMS()
		switch {
		case result != "":
			c.Result = result
		case c.AnswerTS != 0:
			c.Result = store.ResultAnswered
		case c.Direction == store.DirIn:
			c.Result = store.ResultMissed
		default:
			c.Result = store.ResultCancelled
		}
		return nil
	})
}

// GetCall returns a call record; unknown ids are a not_found error.
func (s *Service) GetCall(ctx context.Context, id string) (store.Call, error) {
	var c store.Call
	err := s.st.View(ctx, func(tx *store.Tx) error {
		var err error
		c, err = tx.GetCall(ctx, strings.ToLower(id))
		return err
	})
	if errors.Is(err, store.ErrNotFound) {
		return store.Call{}, NotFound("通话不存在")
	}
	return c, err
}

// LiveCalls lists calls still marked in progress, e.g. for the calls
// package to settle after a restart.
func (s *Service) LiveCalls(ctx context.Context) ([]store.Call, error) {
	var out []store.Call
	err := s.st.View(ctx, func(tx *store.Tx) error {
		var err error
		out, err = tx.LiveCalls(ctx)
		return err
	})
	return out, err
}

// MarkCallsSeen marks missed calls with start_ts ≤ upTo as seen, one
// call.upsert each (POST /v1/calls/seen). No call stream event: seen is
// not a state change of a call in progress.
func (s *Service) MarkCallsSeen(ctx context.Context, upTo int64) error {
	return s.appendAndNotify(ctx, func(tx *store.Tx) error {
		calls, err := tx.UnseenMissedUpTo(ctx, upTo)
		if err != nil {
			return err
		}
		for _, c := range calls {
			c.Seen = true
			if err := tx.UpdateCall(ctx, c); err != nil {
				return err
			}
			if _, err := tx.AppendChange(ctx, store.ChangeCallUpsert, store.CallKey(c.ID), 0, c); err != nil {
				return err
			}
		}
		return nil
	})
}

// PrepareDial checks an outgoing call request before anything is recorded
// (docs/api.md 6.3, transport.md 6.2): emergency numbers are refused only
// when configured; the module must be online with VoLTE registered and
// idle. It returns the normalised number to dial and record.
func (s *Service) PrepareDial(to string) (string, error) {
	if s.cfg.BlockEmergency && numbers.IsEmergency(to) {
		return "", ErrEmergency
	}
	peer := numbers.Normalize(to)
	if !numbers.ValidRecipient(peer) {
		return "", BadRequest("号码不合法")
	}
	st := s.ModemStatus()
	if !st.Online || !st.IMSRegistered {
		return "", ErrModemOffline
	}
	if st.InCall {
		return "", ErrBusy
	}
	return peer, nil
}

// CallReady handles POST /v1/calls/{id}/ready.
func (s *Service) CallReady(ctx context.Context, deviceID, id string) (ReadyResponse, error) {
	c, err := s.GetCall(ctx, id)
	if err != nil {
		return ReadyResponse{}, err
	}
	if !c.Live() {
		return ReadyResponse{State: "ended", Result: c.Result}, nil
	}
	ctl := s.callController()
	if ctl == nil {
		return ReadyResponse{}, ErrModemOffline
	}
	state, result, err := ctl.Ready(ctx, deviceID, c.ID)
	if err != nil {
		return ReadyResponse{}, err
	}
	if state != "ended" {
		result = ""
	}
	return ReadyResponse{State: state, Result: result}, nil
}

// CallReject handles POST /v1/calls/{id}/reject: unknown is not_found,
// finished is success (idempotent).
func (s *Service) CallReject(ctx context.Context, deviceID, id string) error {
	c, err := s.GetCall(ctx, id)
	if err != nil {
		return err
	}
	if !c.Live() {
		return nil
	}
	ctl := s.callController()
	if ctl == nil {
		return ErrModemOffline
	}
	return ctl.Reject(ctx, deviceID, c.ID)
}

// CallHangup handles POST /v1/calls/{id}/hangup: unknown or finished is
// success (idempotent); a call held by another device that is still paired
// is not_owner, so one phone's reconciliation cannot end another's call.
func (s *Service) CallHangup(ctx context.Context, deviceID, id string) error {
	c, err := s.GetCall(ctx, id)
	if errors.Is(err, ErrNotFound) {
		return nil
	}
	if err != nil {
		return err
	}
	if !c.Live() {
		return nil
	}
	if c.Owner != "" && c.Owner != deviceID {
		var paired bool
		err := s.st.View(ctx, func(tx *store.Tx) error {
			_, err := tx.DeviceByID(ctx, c.Owner)
			if errors.Is(err, store.ErrNotFound) {
				return nil
			}
			paired = err == nil
			return err
		})
		if err != nil {
			return err
		}
		if paired {
			return ErrNotOwner
		}
	}
	ctl := s.callController()
	if ctl == nil {
		return ErrModemOffline
	}
	return ctl.Hangup(ctx, deviceID, c.ID)
}
