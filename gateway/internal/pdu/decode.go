// Package pdu encodes and decodes short messages in the PDU-mode framing the
// module uses with AT+CMGL and AT+CMGS: an SMSC address followed by a TPDU
// (3GPP TS 27.005, 23.040, 23.038).
//
// It decodes SMS-DELIVER (received messages) and SMS-SUBMIT (stored
// outgoing ones), recognises SMS-STATUS-REPORT, and encodes SMS-SUBMIT,
// splitting long text into concatenated parts. Reassembling parts is left to
// the caller, which keeps them in durable storage; Concat and JoinText give
// it what it needs.
package pdu

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strings"
	"time"
	"unicode/utf16"
)

// Errors returned by Decode and the encoders.
var (
	ErrTruncated   = errors.New("pdu: truncated")
	ErrUnsupported = errors.New("pdu: unsupported message type")
	ErrBadAddress  = errors.New("pdu: invalid address")
	ErrTooLong     = errors.New("pdu: message needs more than 255 parts")
)

// Type is the TPDU type, from the message type indicator. Stored PDUs are
// interpreted as the module holds them: received ones are SMS-DELIVER or
// SMS-STATUS-REPORT, stored outgoing ones SMS-SUBMIT.
type Type int

const (
	Deliver Type = iota
	Submit
	StatusReport
)

func (t Type) String() string {
	switch t {
	case Deliver:
		return "deliver"
	case Submit:
		return "submit"
	case StatusReport:
		return "status-report"
	}
	return "unknown"
}

// Encoding is the user data alphabet.
type Encoding int

const (
	GSM7 Encoding = iota
	EightBit
	UCS2
)

func (e Encoding) String() string {
	switch e {
	case GSM7:
		return "gsm7"
	case EightBit:
		return "8bit"
	case UCS2:
		return "ucs2"
	}
	return "unknown"
}

// Concat identifies one part of a concatenated message. Parts belong
// together when sender, Ref and Total match; Seq runs from 1 to Total.
type Concat struct {
	Ref   int // 0–255 for the 8-bit form, 0–65535 for the 16-bit form
	Total int
	Seq   int
}

// Message is a decoded TPDU. Which fields are set depends on Type.
type Message struct {
	Type Type
	SMSC string // service centre from the PDU prefix, "" when absent

	// Address is the sender of a DELIVER, the destination of a SUBMIT and the
	// recipient of the original message in a STATUS-REPORT. International
	// numbers carry a leading '+'.
	Address      string
	Alphanumeric bool // Address is a name such as a company's, not a number

	Time      time.Time // service centre time stamp (DELIVER, STATUS-REPORT); zero if absent or invalid
	Discharge time.Time // STATUS-REPORT: when the original message was delivered or failed
	Status    int       // STATUS-REPORT: TP-ST
	Reference int       // SUBMIT, STATUS-REPORT: TP-MR

	PID      byte
	DCS      byte
	Encoding Encoding
	Class    int // message class 0–3, -1 when the DCS gives none

	// Text is the decoded text; empty for 8-bit data.
	Text string
	// UserData is the payload after any header, in a form that can be
	// joined across parts: one septet per byte for GSM7, the raw octets
	// otherwise (big-endian UTF-16 code units for UCS2).
	UserData []byte

	Concat *Concat // nil unless the message is one part of several
	Port   int     // application destination port from the header, 0 when absent
}

// reader walks a PDU, recording the first overrun instead of panicking.
type reader struct {
	b   []byte
	p   int
	err error
}

func (r *reader) byte() byte {
	if r.err != nil {
		return 0
	}
	if r.p >= len(r.b) {
		r.err = ErrTruncated
		return 0
	}
	v := r.b[r.p]
	r.p++
	return v
}

func (r *reader) bytes(n int) []byte {
	if r.err != nil {
		return nil
	}
	if n < 0 || n > len(r.b)-r.p {
		r.err = ErrTruncated
		return nil
	}
	v := r.b[r.p : r.p+n]
	r.p += n
	return v
}

func (r *reader) rest() []byte {
	if r.err != nil {
		return nil
	}
	v := r.b[r.p:]
	r.p = len(r.b)
	return v
}

// DecodeHex decodes a PDU as the module prints it.
func DecodeHex(s string) (*Message, error) {
	b, err := hex.DecodeString(strings.TrimSpace(s))
	if err != nil {
		return nil, err
	}
	return Decode(b)
}

// Decode parses a PDU that starts with the SMSC address.
func Decode(pdu []byte) (*Message, error) {
	r := &reader{b: pdu}
	smsc := r.bytes(int(r.byte()))
	fo := r.byte()
	if r.err != nil {
		return nil, r.err
	}
	m := &Message{SMSC: decodeSMSC(smsc), Class: -1}
	switch fo & 0x03 {
	case 0:
		m.Type = Deliver
		m.Address, m.Alphanumeric = decodeAddress(r)
		m.PID = r.byte()
		m.setDCS(r.byte())
		m.Time = decodeTimestamp(r.bytes(7))
	case 1:
		m.Type = Submit
		m.Reference = int(r.byte())
		m.Address, m.Alphanumeric = decodeAddress(r)
		m.PID = r.byte()
		m.setDCS(r.byte())
		switch (fo >> 3) & 0x03 { // validity period format
		case 2:
			r.bytes(1)
		case 1, 3:
			r.bytes(7)
		}
	case 2:
		m.Type = StatusReport
		m.Reference = int(r.byte())
		m.Address, m.Alphanumeric = decodeAddress(r)
		m.Time = decodeTimestamp(r.bytes(7))
		m.Discharge = decodeTimestamp(r.bytes(7))
		m.Status = int(r.byte())
		// Optional parameters (PID, DCS, user data) carry nothing we use.
		if r.err != nil {
			return nil, r.err
		}
		return m, nil
	default:
		return nil, ErrUnsupported
	}
	if r.err != nil {
		return nil, r.err
	}
	if err := m.parseUserData(r, fo&0x40 != 0); err != nil {
		return nil, err
	}
	return m, nil
}

// setDCS interprets the data coding scheme (TS 23.038 section 4).
func (m *Message) setDCS(dcs byte) {
	m.DCS = dcs
	switch {
	case dcs&0x80 == 0: // general data coding, with or without auto-deletion
		switch (dcs >> 2) & 0x03 {
		case 1:
			m.Encoding = EightBit
		case 2:
			m.Encoding = UCS2
		default: // 0, and the reserved 3, which receivers treat as GSM 7-bit
			m.Encoding = GSM7
		}
		if dcs&0x10 != 0 {
			m.Class = int(dcs & 0x03)
		}
		if dcs&0x20 != 0 {
			m.Encoding = EightBit // compressed: we cannot decompress, keep the bytes
		}
	case dcs&0xF0 == 0xF0: // data coding / message class
		if dcs&0x04 != 0 {
			m.Encoding = EightBit
		}
		m.Class = int(dcs & 0x03)
	case dcs&0xF0 == 0xE0: // message waiting indication, UCS2 text
		m.Encoding = UCS2
	default: // message waiting (GSM 7-bit) and reserved groups
		m.Encoding = GSM7
	}
}

func (m *Message) parseUserData(r *reader, udhi bool) error {
	udl := int(r.byte())
	ud := r.rest()
	if r.err != nil {
		return r.err
	}
	headerLen := 0 // octets, including the length octet itself
	if udhi {
		if len(ud) == 0 {
			return ErrTruncated
		}
		headerLen = int(ud[0]) + 1
		if headerLen > len(ud) {
			return ErrTruncated
		}
		m.parseHeader(ud[1:headerLen])
	}
	if m.Encoding == GSM7 {
		// UDL counts septets, the header's (rounded up to whole septets)
		// included; text starts on the first septet boundary after it.
		skip := (headerLen*8 + 6) / 7
		n := udl - skip
		// Be lenient with a UDL that promises more than is there.
		if avail := (len(ud)*8 - skip*7) / 7; n > avail {
			n = avail
		}
		m.UserData = unpackSeptets(ud, skip*7, n)
		m.Text = decodeGSM7(m.UserData)
		return nil
	}
	end := min(udl, len(ud))
	if headerLen < end {
		m.UserData = append([]byte(nil), ud[headerLen:end]...)
	}
	if m.Encoding == UCS2 {
		m.Text = decodeUCS2(m.UserData)
	}
	return nil
}

// parseHeader reads the information elements we use and skips the rest.
func (m *Message) parseHeader(h []byte) {
	for i := 0; i+2 <= len(h); {
		iei, n := h[i], int(h[i+1])
		i += 2
		if n > len(h)-i {
			return
		}
		ie := h[i : i+n]
		i += n
		switch {
		case iei == 0x00 && n == 3:
			m.setConcat(int(ie[0]), int(ie[1]), int(ie[2]))
		case iei == 0x08 && n == 4:
			m.setConcat(int(ie[0])<<8|int(ie[1]), int(ie[2]), int(ie[3]))
		case iei == 0x04 && n == 2:
			m.Port = int(ie[0])
		case iei == 0x05 && n == 4:
			m.Port = int(ie[0])<<8 | int(ie[1])
		}
	}
}

// setConcat records concatenation info. TS 23.040 9.2.3.24.1 says to ignore
// the element when the sequence number is 0 or beyond the total; a total of
// one is a single message.
func (m *Message) setConcat(ref, total, seq int) {
	if total < 2 || seq < 1 || seq > total {
		return
	}
	m.Concat = &Concat{Ref: ref, Total: total, Seq: seq}
}

func decodeUCS2(b []byte) string {
	u := make([]uint16, len(b)/2)
	for i := range u {
		u[i] = uint16(b[2*i])<<8 | uint16(b[2*i+1])
	}
	return string(utf16.Decode(u)) // lone surrogates become U+FFFD
}

// JoinText concatenates the text of parts given in order. Runs of parts in
// the same alphabet are joined before decoding, so a surrogate pair or an
// escape sequence split across parts by a careless sender comes out whole.
// 8-bit parts contribute nothing.
func JoinText(parts []*Message) string {
	var sb strings.Builder
	var run []byte
	runEnc := Encoding(-1)
	flush := func() {
		switch runEnc {
		case GSM7:
			sb.WriteString(decodeGSM7(run))
		case UCS2:
			sb.WriteString(decodeUCS2(run))
		}
		run = run[:0]
	}
	for _, p := range parts {
		if p == nil || p.Type == StatusReport {
			continue
		}
		if p.Encoding != runEnc {
			flush()
			runEnc = p.Encoding
		}
		run = append(run, p.UserData...)
	}
	flush()
	return sb.String()
}

// Hash returns a stable identifier for a stored PDU: the hex SHA-256 of its
// bytes. The same part read again from any slot hashes the same, so storage
// can recognise parts it already holds.
func Hash(pdu []byte) string {
	sum := sha256.Sum256(pdu)
	return hex.EncodeToString(sum[:])
}
