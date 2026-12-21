package pdu

import (
	"encoding/hex"
	"strings"
	"time"
	"unicode/utf16"
)

// Payload limits per part (TS 23.040 9.2.3.24.1): 140 octets, of which a
// concatenation header with an 8-bit reference takes 6.
const (
	singleSeptets = 160
	partSeptets   = 153 // 160 minus the 7 septets the 6-octet header occupies
	singleUnits   = 70
	partUnits     = 67 // (140 - 6) / 2
	maxParts      = 255
	concatHdrLen  = 6
)

// Part is one encoded SMS-SUBMIT ready for AT+CMGS.
type Part struct {
	PDU     []byte // SMSC prefix (always 00: use the SIM's) followed by the TPDU
	TPDULen int    // the length AT+CMGS wants: the TPDU without the prefix
}

// Hex returns the PDU as AT+CMGS expects it after the prompt.
func (p Part) Hex() string { return strings.ToUpper(hex.EncodeToString(p.PDU)) }

// chunks is text split into per-part payloads: septets (one per byte) for
// GSM7, big-endian UTF-16 octets for UCS2.
type chunks struct {
	enc   Encoding
	parts [][]byte
}

// split chooses the alphabet and cuts text into parts. GSM 7-bit is used
// when every character has a form in it (extension characters count as two
// septets); otherwise UCS2. A part never ends between an escape and its key,
// nor between the halves of a surrogate pair.
func split(text string) (chunks, error) {
	if septets, ok := toSeptets(text); ok {
		if len(septets) <= singleSeptets {
			return chunks{GSM7, [][]byte{septets}}, nil
		}
		var parts [][]byte
		for start := 0; start < len(septets); {
			end := min(start+partSeptets, len(septets))
			// Every escape this encoder writes is followed by its key, and
			// no key is itself an escape, so this test is exact.
			if end < len(septets) && septets[end-1] == esc {
				end--
			}
			parts = append(parts, septets[start:end])
			start = end
		}
		if len(parts) > maxParts {
			return chunks{}, ErrTooLong
		}
		return chunks{GSM7, parts}, nil
	}
	units := utf16.Encode([]rune(text))
	if len(units) <= singleUnits {
		return chunks{UCS2, [][]byte{unitsToBytes(units)}}, nil
	}
	var parts [][]byte
	for start := 0; start < len(units); {
		end := min(start+partUnits, len(units))
		if end < len(units) && utf16.IsSurrogate(rune(units[end-1])) && units[end-1] < 0xDC00 {
			end-- // do not leave a high surrogate at the end of a part
		}
		parts = append(parts, unitsToBytes(units[start:end]))
		start = end
	}
	if len(parts) > maxParts {
		return chunks{}, ErrTooLong
	}
	return chunks{UCS2, parts}, nil
}

func unitsToBytes(u []uint16) []byte {
	b := make([]byte, 2*len(u))
	for i, v := range u {
		b[2*i], b[2*i+1] = byte(v>>8), byte(v)
	}
	return b
}

// Count reports the alphabet and number of parts text will be sent as.
func Count(text string) (Encoding, int, error) {
	c, err := split(text)
	if err != nil {
		return 0, 0, err
	}
	return c.enc, len(c.parts), nil
}

// userData builds TP-UDL and TP-UD for part i of c, with a concatenation
// header when there are several parts.
func (c chunks) userData(i int, ref uint8) (udl byte, ud []byte) {
	payload := c.parts[i]
	multi := len(c.parts) > 1
	var header []byte
	if multi {
		header = []byte{concatHdrLen - 1, 0x00, 0x03, ref, byte(len(c.parts)), byte(i + 1)}
	}
	if c.enc == GSM7 {
		skip := (len(header)*8 + 6) / 7
		ud = packSeptets(payload, skip*7)
		copy(ud, header)
		return byte(skip + len(payload)), ud
	}
	ud = append(header, payload...)
	return byte(len(ud)), ud
}

func (c chunks) dcs() byte {
	if c.enc == UCS2 {
		return 0x08
	}
	return 0x00
}

// EncodeSubmit builds the SMS-SUBMIT parts for text to the number to
// (digits, '*' and '#', optionally with a leading '+'). ref is the
// concatenation reference shared by the parts; pick a different one for each
// long message. The service centre is left to the SIM.
func EncodeSubmit(to, text string, ref uint8) ([]Part, error) {
	da, err := encodeAddress(to)
	if err != nil {
		return nil, err
	}
	c, err := split(text)
	if err != nil {
		return nil, err
	}
	out := make([]Part, 0, len(c.parts))
	for i := range c.parts {
		fo := byte(0x01) // SMS-SUBMIT, no validity period, no status report
		if len(c.parts) > 1 {
			fo |= 0x40
		}
		udl, ud := c.userData(i, ref)
		tpdu := []byte{fo, 0x00} // message reference: the module assigns it
		tpdu = append(tpdu, da...)
		tpdu = append(tpdu, 0x00, c.dcs(), udl)
		tpdu = append(tpdu, ud...)
		out = append(out, Part{PDU: append([]byte{0x00}, tpdu...), TPDULen: len(tpdu)})
	}
	return out, nil
}

// DeliverParams describes a received message to synthesise.
type DeliverParams struct {
	SMSC string    // service centre number, "" for none
	From string    // a number, or an alphanumeric name of up to 11 GSM characters
	Text string    //
	Time time.Time // service centre time stamp
	Ref  uint8     // concatenation reference when Text needs several parts
}

// EncodeDeliver builds the SMS-DELIVER PDUs (SMSC prefix included) a
// network would deliver for p, in part order. It exists for simulators and
// tests: the gateway itself only receives these.
func EncodeDeliver(p DeliverParams) ([][]byte, error) {
	smsc, err := encodeSMSC(p.SMSC)
	if err != nil {
		return nil, err
	}
	var oa []byte
	if validNumber(p.From) {
		oa, err = encodeAddress(p.From)
	} else {
		oa, err = encodeAlphaAddress(p.From)
	}
	if err != nil {
		return nil, err
	}
	c, err := split(p.Text)
	if err != nil {
		return nil, err
	}
	ts := encodeTimestamp(p.Time)
	out := make([][]byte, 0, len(c.parts))
	for i := range c.parts {
		fo := byte(0x04) // SMS-DELIVER, no more messages waiting
		if len(c.parts) > 1 {
			fo |= 0x40
		}
		udl, ud := c.userData(i, p.Ref)
		pdu := append([]byte(nil), smsc...)
		pdu = append(pdu, fo)
		pdu = append(pdu, oa...)
		pdu = append(pdu, 0x00, c.dcs())
		pdu = append(pdu, ts...)
		pdu = append(pdu, udl)
		pdu = append(pdu, ud...)
		out = append(out, pdu)
	}
	return out, nil
}
