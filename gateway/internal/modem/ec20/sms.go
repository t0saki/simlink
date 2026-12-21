package ec20

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"strings"
	"sync/atomic"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/pdu"
)

// smsStores are scanned in this order. ME comes last so that <mem1> ends
// up back on ME, where the module keeps it (docs/modem-notes.md).
var smsStores = []string{"SM", "ME"}

const defaultStore = "ME"

// SendSMS encodes text and submits it part by part with AT+CMGS. On a
// failure the remaining parts are not sent; the error says which part
// failed and how far the message got (sendError), and never contains the
// number or the text.
func (d *Driver) SendSMS(ctx context.Context, to, text string) error {
	d.mu.Lock()
	s, online := d.sess, d.status.Online
	d.mu.Unlock()
	if s == nil || !online {
		return modem.ErrOffline
	}
	parts, err := pdu.EncodeSubmit(to, text, uint8(d.smsRef.Add(1)))
	if err != nil {
		return fmt.Errorf("ec20: %w", err)
	}
	for i, p := range parts {
		if err := ctx.Err(); err != nil {
			return fmt.Errorf("ec20: sms part %d of %d not sent: %w", i+1, len(parts), err)
		}
		var submitted atomic.Bool
		lines, err := s.eng.Do(ctx, request{
			cmd:       fmt.Sprintf("AT+CMGS=%d", p.TPDULen),
			payload:   []byte(p.Hex()),
			prio:      prioNormal,
			timeout:   timeoutSend,
			submitted: &submitted,
		})
		if err != nil {
			s.log.Warn("ec20: sms part failed", "part", i+1, "parts", len(parts), "submitted", submitted.Load(), "err", err)
			return sendError(i, len(parts), submitted.Load(), err)
		}
		if !hasPrefix(lines, "+CMGS:") {
			s.log.Debug("ec20: AT+CMGS answered OK without +CMGS")
		}
	}
	s.log.Info("ec20: sms sent", "to", MaskNumber(to), "parts", len(parts))
	return nil
}

// sendError describes part i (0-based) of n failing with err; submitted
// says whether its PDU and Ctrl-Z had been written.
//   - submitted, and the module never gave a final result (port lost or
//     timeout): the part may be on its way, ErrSMSUnconfirmed;
//   - otherwise, with earlier parts accepted: ErrSMSPartlySent;
//   - otherwise nothing went out, and the error is as before: ErrOffline
//     for a lost port, the module's result for a rejection.
//
// A cancelled ctx is reported as such: the caller knows why it gave up.
func sendError(i, n int, submitted bool, err error) error {
	var ce *CommandError
	switch {
	case errors.Is(err, context.Canceled), errors.Is(err, context.DeadlineExceeded):
	case submitted && !errors.As(err, &ce):
		return fmt.Errorf("ec20: sms part %d of %d not confirmed: %w (%v)", i+1, n, modem.ErrSMSUnconfirmed, err)
	case i > 0:
		return fmt.Errorf("ec20: sms part %d of %d failed after %d sent: %w (%v)", i+1, n, i, modem.ErrSMSPartlySent, err)
	}
	return fmt.Errorf("ec20: sms part %d of %d failed: %w", i+1, n, mapErr(err))
}

func hasPrefix(lines []string, prefix string) bool {
	for _, l := range lines {
		if strings.HasPrefix(l, prefix) {
			return true
		}
	}
	return false
}

func validStore(store string) bool {
	if len(store) != 2 {
		return false
	}
	for i := 0; i < 2; i++ {
		if store[i] < 'A' || store[i] > 'Z' {
			return false
		}
	}
	return true
}

// DeleteSMS removes p if its slot still holds p.PDU: it reads the slot with
// AT+CMGR first and sends AT+CMGD only on a match. An empty slot, or one the
// module has since refilled with another message, is left alone. Only the
// caller deletes parts, one at a time, and the module never overwrites an
// occupied slot, so the slot cannot change between the read and the delete.
func (d *Driver) DeleteSMS(ctx context.Context, p modem.SMSPart) error {
	if !validStore(p.Store) || p.Index < 0 || len(p.PDU) == 0 {
		return errors.New("ec20: invalid SMS location")
	}
	s, err := d.current()
	if err != nil {
		return err
	}
	if p.Store != defaultStore {
		defer s.eng.Do(ctx, request{store: defaultStore, prio: prioNormal})
	}
	lines, err := s.eng.Do(ctx, request{cmd: fmt.Sprintf("AT+CMGR=%d", p.Index), store: p.Store, prio: prioNormal})
	if err != nil {
		var ce *CommandError
		if errors.As(err, &ce) && emptySlot(ce.Result) {
			return nil
		}
		return mapErr(err)
	}
	held, found, err := parseCMGR(lines)
	switch {
	case err != nil:
		return err
	case !found:
		return nil // empty slot
	case !bytes.Equal(held, p.PDU):
		s.log.Info("ec20: stored message changed since it was listed; not deleting it", "store", p.Store, "index", p.Index)
		return nil
	}
	return s.deleteSlot(ctx, p.Store, p.Index)
}

// DeleteSlot empties one storage slot whatever it holds (for manual
// maintenance). An empty slot is not an error.
func (d *Driver) DeleteSlot(ctx context.Context, store string, index int) error {
	if !validStore(store) || index < 0 {
		return errors.New("ec20: invalid SMS location")
	}
	s, err := d.current()
	if err != nil {
		return err
	}
	if store != defaultStore {
		defer s.eng.Do(ctx, request{store: defaultStore, prio: prioNormal})
	}
	return s.deleteSlot(ctx, store, index)
}

func (s *session) deleteSlot(ctx context.Context, store string, index int) error {
	_, err := s.eng.Do(ctx, request{cmd: fmt.Sprintf("AT+CMGD=%d", index), store: store, prio: prioNormal})
	var ce *CommandError
	if errors.As(err, &ce) && emptySlot(ce.Result) {
		return nil
	}
	return mapErr(err)
}

// emptySlot recognises "+CMS ERROR: 321" (invalid memory index) in its
// numeric and verbose forms.
func emptySlot(result string) bool {
	r := strings.ToLower(result)
	return strings.HasSuffix(r, " 321") || strings.Contains(r, "invalid memory index")
}

// ListSMS scans both storages now and returns every stored part.
func (d *Driver) ListSMS(ctx context.Context) ([]modem.SMSPart, error) {
	s, err := d.current()
	if err != nil {
		return nil, err
	}
	parts, _, err := s.scan(ctx, prioNormal, false)
	return parts, mapErr(err)
}

// callControlPending is true while the AT port should be left to call
// control: an operation is running or queued, or a call is being set up.
func (s *session) callControlPending() bool {
	if s.callOps.Load() > 0 || s.eng.pending(prioCall) {
		return true
	}
	d := s.d
	d.mu.Lock()
	defer d.mu.Unlock()
	c := d.call
	return c != nil && !c.ending && c.call.State != modem.CallActive
}

// scanLoop rescans storage when kicked (+CMTI, every status poll). Scans
// yield to call control: they are skipped while a call is being set up and
// stop between commands when call control comes in; the skipped scan is
// owed and runs once the call settles.
func (s *session) scanLoop(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-s.scanKick:
		}
		if !s.ready.Load() || !s.simReady.Load() {
			s.scanPending.Store(true) // the next poll rescans
			continue
		}
		if s.callControlPending() {
			s.owe()
			continue
		}
		s.scanPending.Store(false)
		parts, complete, err := s.scan(ctx, prioScan, true)
		if !complete && err == nil {
			s.owe() // yielded to call control
		}
		if err != nil && !errors.Is(err, errPortClosed) && ctx.Err() == nil {
			s.log.Warn("ec20: sms scan failed", "err", err)
		}
		if len(parts) > 0 {
			s.d.events.push(modem.SMSEvent{Parts: parts})
		}
	}
}

// owe records a skipped scan. Whoever settles the call (call active or
// ended, a call operation finished) kicks the scan if one is owed; if that
// happened just before the flag was set, there is nothing pending any more
// and the scan is retried at once.
func (s *session) owe() {
	s.scanPending.Store(true)
	if !s.callControlPending() {
		s.kickScan()
	}
}

func (s *session) beginCallOp() { s.callOps.Add(1) }

func (s *session) endCallOp() {
	if s.callOps.Add(-1) == 0 && s.scanPending.Load() {
		s.kickScan()
	}
}

// scan lists both storages with AT+CPMS + AT+CMGL=4 and leaves <mem1> on
// ME. With abortable set it stops between commands when call control is
// pending; complete is false then.
func (s *session) scan(ctx context.Context, prio int, abortable bool) (all []modem.SMSPart, complete bool, err error) {
	complete = true
	defer func() {
		// Put <mem1> back even after an aborted scan.
		s.eng.Do(ctx, request{store: defaultStore, prio: prio})
	}()
	for _, store := range smsStores {
		if abortable && s.callControlPending() {
			return all, false, nil
		}
		lines, err := s.eng.Do(ctx, request{cmd: "AT+CMGL=4", store: store, prio: prio, timeout: timeoutList})
		if err != nil {
			if errors.Is(err, errPortClosed) || ctx.Err() != nil {
				return all, false, err
			}
			var ce *CommandError
			if store == "SM" && errors.As(err, &ce) {
				s.log.Debug("ec20: SIM storage not readable", "err", err)
				continue
			}
			// Retried on the next poll; retrying now would only spin.
			s.log.Warn("ec20: listing storage failed", "store", store, "err", err)
			continue
		}
		parts, bad := parseCMGL(store, lines)
		if bad > 0 {
			s.log.Warn("ec20: unreadable stored messages", "store", store, "count", bad)
		}
		all = append(all, parts...)
	}
	return all, complete, nil
}
