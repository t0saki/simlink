package pdu

import (
	"strings"
	"time"
)

// Type-of-address octets this package writes.
const (
	toaInternational = 0x91 // international number, ISDN numbering plan
	toaUnknown       = 0x81 // unknown type, ISDN numbering plan
	toaAlphanumeric  = 0xD0 // GSM 7-bit alphanumeric
)

const semiOctetDigits = "0123456789*#abc"

// decodeSemiOctets reads up to n BCD digits, low nibble first, stopping at
// the 0xF filler.
func decodeSemiOctets(b []byte, n int) string {
	var sb strings.Builder
	for i := 0; i < n && i/2 < len(b); i++ {
		v := b[i/2]
		if i%2 == 1 {
			v >>= 4
		}
		v &= 0x0F
		if v == 0x0F {
			break
		}
		sb.WriteByte(semiOctetDigits[v])
	}
	return sb.String()
}

// encodeSemiOctets packs digits (0-9, *, #) as swapped BCD, padding with F.
func encodeSemiOctets(digits string) []byte {
	out := make([]byte, (len(digits)+1)/2)
	for i := range out {
		out[i] = 0xFF
	}
	for i := 0; i < len(digits); i++ {
		v := byte(strings.IndexByte(semiOctetDigits, digits[i]))
		if i%2 == 0 {
			out[i/2] = out[i/2]&0xF0 | v
		} else {
			out[i/2] = out[i/2]&0x0F | v<<4
		}
	}
	return out
}

// decodeAddress reads a TP address field: length in semi-octets, type of
// address, value.
func decodeAddress(r *reader) (addr string, alpha bool) {
	n := int(r.byte())
	toa := r.byte()
	raw := r.bytes((n + 1) / 2)
	if r.err != nil {
		return "", false
	}
	switch (toa >> 4) & 0x07 {
	case 5: // alphanumeric, GSM 7-bit packed
		return decodeGSM7(unpackSeptets(raw, 0, n*4/7)), true
	case 1: // international
		if d := decodeSemiOctets(raw, n); d != "" {
			return "+" + d, false
		}
		return "", false
	default:
		return decodeSemiOctets(raw, n), false
	}
}

// decodeSMSC reads the service centre address that precedes the TPDU. Its
// length counts octets (type of address included), not digits.
func decodeSMSC(b []byte) string {
	if len(b) < 2 {
		return ""
	}
	d := decodeSemiOctets(b[1:], 2*(len(b)-1))
	if (b[0]>>4)&0x07 == 1 && d != "" {
		return "+" + d
	}
	return d
}

// validNumber reports whether s is an optional '+' followed by 1–20 of
// 0-9, '*', '#'.
func validNumber(s string) bool {
	s = strings.TrimPrefix(s, "+")
	if s == "" || len(s) > 20 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < '0' || c > '9') && c != '*' && c != '#' {
			return false
		}
	}
	return true
}

// encodeAddress writes a TP address field for a phone number.
func encodeAddress(number string) ([]byte, error) {
	if !validNumber(number) {
		return nil, ErrBadAddress
	}
	toa := byte(toaUnknown)
	digits := number
	if strings.HasPrefix(number, "+") {
		toa = toaInternational
		digits = number[1:]
	}
	out := []byte{byte(len(digits)), toa}
	return append(out, encodeSemiOctets(digits)...), nil
}

// encodeAlphaAddress writes an alphanumeric originating address (at most 11
// GSM 7-bit characters, as networks allow).
func encodeAlphaAddress(name string) ([]byte, error) {
	septets, ok := toSeptets(name)
	if !ok || len(septets) == 0 || len(septets) > 11 {
		return nil, ErrBadAddress
	}
	semi := (len(septets)*7 + 3) / 4
	out := []byte{byte(semi), toaAlphanumeric}
	return append(out, packSeptets(septets, 0)...), nil
}

// encodeSMSC writes the service centre prefix; an empty address is the
// single octet 00, meaning "use the SIM's".
func encodeSMSC(addr string) ([]byte, error) {
	if addr == "" {
		return []byte{0}, nil
	}
	a, err := encodeAddress(addr)
	if err != nil {
		return nil, err
	}
	// Same as a TP address, but the length counts octets including TOA.
	return append([]byte{byte(len(a) - 1)}, a[1:]...), nil
}

// bcdSwapped decodes one swapped-nibble BCD octet; ok is false for a nibble
// above 9.
func bcdSwapped(b byte) (int, bool) {
	lo, hi := int(b&0x0F), int(b>>4)
	if lo > 9 || hi > 9 {
		return 0, false
	}
	return lo*10 + hi, true
}

// decodeTimestamp reads a 7-octet service centre time stamp. An invalid
// stamp yields the zero time rather than an error: the message is still
// worth keeping.
func decodeTimestamp(b []byte) time.Time {
	if len(b) != 7 {
		return time.Time{}
	}
	var f [6]int
	for i := 0; i < 6; i++ {
		v, ok := bcdSwapped(b[i])
		if !ok {
			return time.Time{}
		}
		f[i] = v
	}
	year := 2000 + f[0]
	if f[0] >= 90 {
		year = 1900 + f[0] // only ever seen in old test vectors
	}
	if f[1] < 1 || f[1] > 12 || f[2] < 1 || f[2] > 31 || f[3] > 23 || f[4] > 59 || f[5] > 59 {
		return time.Time{}
	}
	// Time zone: quarter hours, swapped BCD, sign in bit 3 of the low nibble.
	tz := b[6]
	tens, units := int(tz&0x07), int(tz>>4)
	if units > 9 {
		return time.Time{}
	}
	quarters := tens*10 + units
	if quarters > 4*18 {
		return time.Time{}
	}
	offset := quarters * 15 * 60
	if tz&0x08 != 0 {
		offset = -offset
	}
	loc := time.FixedZone("", offset)
	t := time.Date(year, time.Month(f[1]), f[2], f[3], f[4], f[5], 0, loc)
	if t.Day() != f[2] {
		return time.Time{} // e.g. 31 February
	}
	return t
}

// encodeTimestamp writes t as a 7-octet time stamp in t's own zone.
func encodeTimestamp(t time.Time) []byte {
	swap := func(v int) byte { return byte(v%10)<<4 | byte(v/10%10) }
	_, offset := t.Zone()
	neg := offset < 0
	if neg {
		offset = -offset
	}
	q := offset / 900
	tz := swap(q)
	if neg {
		tz |= 0x08
	}
	return []byte{
		swap(t.Year() % 100), swap(int(t.Month())), swap(t.Day()),
		swap(t.Hour()), swap(t.Minute()), swap(t.Second()), tz,
	}
}
