package core

import (
	"context"
	"math"
	"strings"
	"time"
	"unicode/utf8"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/numbers"
	"simlink/gateway/internal/pdu"
	"simlink/gateway/internal/store"
)

// classify decodes a raw part far enough to know what to do with it.
// Undecodable PDUs are still stored (kind "invalid"), so nothing the
// module held is ever thrown away without a trace.
func classify(raw []byte) store.SMSPart {
	p := store.SMSPart{PDU: append([]byte(nil), raw...)}
	m, err := pdu.Decode(raw)
	switch {
	case err != nil:
		p.Kind, p.DecodeError, p.Assembled = store.PartInvalid, err.Error(), true
	case m.Type == pdu.StatusReport:
		// delivery_report is false (api.md 2.5): reports are not shown.
		p.Kind, p.Assembled = store.PartStatusReport, true
	case m.Type != pdu.Deliver, m.Port != 0:
		// Stored outgoing messages, and port-addressed data such as WAP
		// push or MMS notifications, are not text for the user.
		p.Kind, p.Assembled = store.PartOther, true
	default:
		p.Kind, p.Sender = store.PartDeliver, m.Address
		if c := m.Concat; c != nil {
			p.ConcatRef, p.ConcatTotal, p.ConcatSeq = c.Ref, c.Total, c.Seq
		}
	}
	return p
}

// ingestParts handles one announcement of parts in module storage. Each
// part is first written to the database (deduplicated by PDU hash) and only
// then deleted from the module; if the write fails the module keeps it and
// announces it again. A failed delete is retried on the next announcement,
// which the driver makes on every scan until the slot is empty.
func (s *Service) ingestParts(ctx context.Context, parts []modem.SMSPart) {
	for _, mp := range parts {
		if ctx.Err() != nil {
			return
		}
		p := classify(mp.PDU)
		p.ReceivedMS, p.ModemStore, p.ModemIndex = s.nowMS(), mp.Store, mp.Index
		var stored store.SMSPart
		var inserted bool
		err := s.st.Update(ctx, func(tx *store.Tx) error {
			var err error
			stored, inserted, err = tx.InsertPart(ctx, p)
			return err
		})
		if err != nil {
			if ctx.Err() == nil {
				s.log.Error("store sms part; leaving it on the module", "store", mp.Store, "index", mp.Index, "err", err)
			}
			continue
		}
		if inserted {
			attrs := []any{"part", stored.ID, "kind", stored.Kind, "from", numbers.Mask(numbers.Normalize(stored.Sender))}
			if stored.ConcatTotal > 0 {
				attrs = append(attrs, "seq", stored.ConcatSeq, "total", stored.ConcatTotal)
			}
			if stored.Kind == store.PartInvalid {
				s.log.Warn("undecodable sms part kept in the database", append(attrs, "err", stored.DecodeError)...)
			} else {
				s.log.Info("sms part stored", attrs...)
			}
		}
		if err := s.mdm.DeleteSMS(ctx, mp); err != nil {
			if ctx.Err() == nil {
				s.log.Warn("delete sms part from module failed; will retry when it is announced again",
					"store", mp.Store, "index", mp.Index, "err", err)
			}
			continue
		}
		if stored.DeletedMS == 0 {
			err := s.st.Update(ctx, func(tx *store.Tx) error { return tx.MarkPartDeleted(ctx, stored.ID, s.nowMS()) })
			if err != nil && ctx.Err() == nil {
				s.log.Warn("record sms part deletion", "part", stored.ID, "err", err)
			}
		}
	}
}

// armReassembly delivers what can be delivered and sets the timer for the
// next incomplete long message to time out.
func (s *Service) armReassembly(ctx context.Context, t *time.Timer) {
	next := s.assemble(ctx)
	wait := time.Hour
	if !next.IsZero() {
		wait = max(next.Sub(s.clock.Now()), 10*time.Millisecond)
	}
	t.Stop()
	select {
	case <-t.C:
	default:
	}
	t.Reset(wait)
}

type groupKey struct {
	sender     string
	ref, total int
}

// assemble turns pending parts into messages: single parts at once, long
// messages when every part is there, or with "…" for the missing ones once
// ReassemblyTimeout has passed since the group's latest part. It returns
// when the earliest remaining group times out (zero if none).
func (s *Service) assemble(ctx context.Context) time.Time {
	var pending []store.SMSPart
	err := s.st.View(ctx, func(tx *store.Tx) error {
		var err error
		pending, err = tx.PendingParts(ctx)
		return err
	})
	if err != nil {
		if ctx.Err() == nil {
			s.log.Error("read pending sms parts", "err", err)
		}
		return s.clock.Now().Add(time.Minute) // try again later
	}
	groups := map[groupKey][]store.SMSPart{}
	var order []groupKey
	for _, p := range pending {
		if p.ConcatTotal == 0 {
			s.deliver(ctx, []store.SMSPart{p}, 1)
			continue
		}
		k := groupKey{p.Sender, p.ConcatRef, p.ConcatTotal}
		if _, ok := groups[k]; !ok {
			order = append(order, k)
		}
		groups[k] = append(groups[k], p)
	}
	now := s.clock.Now()
	var next time.Time
	for _, k := range order {
		for _, g := range splitGenerations(groups[k]) {
			if len(g) == k.total {
				s.deliver(ctx, g, k.total)
				continue
			}
			var last int64
			for _, p := range g {
				last = max(last, p.ReceivedMS)
			}
			due := time.UnixMilli(last).Add(s.cfg.ReassemblyTimeout)
			if !now.Before(due) {
				s.deliver(ctx, g, k.total)
				continue
			}
			if next.IsZero() || due.Before(next) {
				next = due
			}
		}
	}
	return next
}

// splitGenerations separates parts that share sender, reference and total
// but belong to different messages (a sender reusing one reference, so the
// same sequence number turns up again with a different PDU). Each part, in
// arrival order, joins a message that still lacks its sequence number; if
// several do (two messages arriving interleaved), the one whose service
// centre time stamps are closest to the part's wins, then the oldest. Only
// if none does is a new message started. The headers cannot always tell
// interleaved messages apart, so this is a best effort; an incomplete
// message is only delivered once it times out.
func splitGenerations(parts []store.SMSPart) [][]store.SMSPart {
	type generation struct {
		parts []store.SMSPart
		seqs  map[int]bool
		times []time.Time // service centre time stamps of its parts that have one
	}
	const unknown = time.Duration(math.MaxInt64)
	var gens []*generation
	for _, p := range parts {
		var sent time.Time
		if m, err := pdu.Decode(p.PDU); err == nil {
			sent = m.Time
		}
		var best *generation
		bestDist := unknown
		for _, g := range gens {
			if g.seqs[p.ConcatSeq] {
				continue
			}
			dist := unknown
			if !sent.IsZero() {
				for _, t := range g.times {
					d := sent.Sub(t)
					dist = min(dist, max(d, -d))
				}
			}
			if best == nil || dist < bestDist {
				best, bestDist = g, dist
			}
		}
		if best == nil {
			best = &generation{seqs: map[int]bool{}}
			gens = append(gens, best)
		}
		best.parts = append(best.parts, p)
		best.seqs[p.ConcatSeq] = true
		if !sent.IsZero() {
			best.times = append(best.times, sent)
		}
	}
	out := make([][]store.SMSPart, len(gens))
	for i, g := range gens {
		out[i] = g.parts
	}
	return out
}

// deliver creates the message for a group of parts (total slots, parts
// placed by sequence number) and marks the parts assembled.
func (s *Service) deliver(ctx context.Context, parts []store.SMSPart, total int) {
	slots := make([]*pdu.Message, total)
	ids := make([]int64, 0, len(parts))
	for _, p := range parts {
		ids = append(ids, p.ID)
		m, err := pdu.Decode(p.PDU)
		if err != nil {
			continue // classified as deliverable earlier, so this cannot happen; the slot shows as missing
		}
		i := 0
		if total > 1 {
			i = p.ConcatSeq - 1
		}
		if i >= 0 && i < total {
			slots[i] = m
		}
	}
	missing := 0
	for _, m := range slots {
		if m == nil {
			missing++
		}
	}
	msg := store.Message{
		ID: newID("m_", 8), Peer: numbers.Normalize(parts[0].Sender), Direction: store.DirIn,
		Body: joinParts(slots), Status: store.StatusReceived,
		// Delivery time, not the first part's: a long message completed
		// after a shorter one from the same peer must sort after it, or a
		// thread read/delete bounded by the shorter one's ts (docs/api.md
		// 3.7) would take a message the user never saw.
		TS: s.nowMS(),
	}
	err := s.appendAndNotify(ctx, func(tx *store.Tx) error {
		if err := tx.InsertMessage(ctx, msg); err != nil {
			return err
		}
		if err := tx.MarkPartsAssembled(ctx, msg.ID, ids...); err != nil {
			return err
		}
		_, err := tx.AppendChange(ctx, store.ChangeMessageUpsert, store.MessageKey(msg.ID), 0, msg)
		return err
	})
	if err != nil {
		if ctx.Err() == nil {
			s.log.Error("store received message; parts stay pending", "err", err)
		}
		return
	}
	attrs := []any{"id", msg.ID, "from", numbers.Mask(msg.Peer), "parts", total, "chars", utf8.RuneCountInString(msg.Body)}
	if missing > 0 {
		s.log.Warn("sms delivered incomplete", append(attrs, "missing", missing)...)
	} else {
		s.log.Info("sms received", attrs...)
	}
	s.notify("sms", func(ctx context.Context, n Notifier, t []PushTarget) { n.NotifySMS(ctx, msg, t) })
}

// joinParts concatenates part texts in order, writing "…" once for each
// run of missing parts. Runs of 7-bit and UCS2 parts go through
// pdu.JoinText so characters split across parts come out whole; 8-bit
// parts are shown as UTF-8 when valid, otherwise as Latin-1.
func joinParts(slots []*pdu.Message) string {
	var b strings.Builder
	var run []*pdu.Message
	flush := func() {
		if len(run) > 0 {
			b.WriteString(pdu.JoinText(run))
			run = run[:0]
		}
	}
	gap := false
	for _, m := range slots {
		switch {
		case m == nil:
			flush()
			if !gap {
				b.WriteString("…")
			}
			gap = true
			continue
		case m.Encoding == pdu.EightBit:
			flush()
			b.WriteString(decode8bit(m.UserData))
		default:
			run = append(run, m)
		}
		gap = false
	}
	flush()
	return b.String()
}

func decode8bit(b []byte) string {
	if utf8.Valid(b) {
		return string(b)
	}
	r := make([]rune, len(b))
	for i, c := range b {
		r[i] = rune(c)
	}
	return string(r)
}
