package main

import (
	"fmt"
	"strconv"
	"time"
	"unicode/utf8"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/modem/ec20"
	"simlink/gateway/internal/pdu"
)

// smsInfo is what modemtool prints about a stored part: metadata only,
// unless the caller named the exact sender whose text may be shown.
type smsInfo struct {
	part modem.SMSPart
	msg  *pdu.Message
	err  error
	show bool
}

func partInfo(p modem.SMSPart, showSender string) smsInfo {
	m, err := pdu.Decode(p.PDU)
	return smsInfo{part: p, msg: m, err: err, show: err == nil && showSender != "" && m.Address == showSender}
}

func (i smsInfo) line() string {
	loc := i.part.Store + "#" + strconv.Itoa(i.part.Index)
	hash := pdu.Hash(i.part.PDU)[:12]
	if i.err != nil {
		return fmt.Sprintf("%s undecodable bytes=%d hash=%s err=%q", loc, len(i.part.PDU), hash, i.err)
	}
	m := i.msg
	who := m.Address
	if !m.Alphanumeric {
		who = ec20.MaskNumber(who)
	}
	label := "from"
	if m.Type != pdu.Deliver {
		label = "to" // a stored outgoing message, or the recipient a report is about
	}
	s := fmt.Sprintf("%s %s %s=%q", loc, m.Type, label, who)
	if !m.Time.IsZero() {
		s += " at=" + m.Time.Format(time.RFC3339)
	}
	if m.Type == pdu.StatusReport {
		return s + fmt.Sprintf(" ref=%d status=%d hash=%s", m.Reference, m.Status, hash)
	}
	s += " enc=" + m.Encoding.String()
	if m.Concat != nil {
		s += fmt.Sprintf(" concat=%d/%d/%d", m.Concat.Ref, m.Concat.Total, m.Concat.Seq)
	}
	if m.Port != 0 {
		s += fmt.Sprintf(" port=%d", m.Port)
	}
	if m.Encoding == pdu.EightBit {
		s += fmt.Sprintf(" bytes=%d", len(m.UserData))
	} else {
		s += fmt.Sprintf(" chars=%d", utf8.RuneCountInString(m.Text))
	}
	s += " hash=" + hash
	if i.show {
		s += fmt.Sprintf(" text=%q", m.Text)
	}
	return s
}
