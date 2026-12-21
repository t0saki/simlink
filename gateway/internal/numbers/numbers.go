// Package numbers holds the phone-number rules shared by every part of the
// gateway: turning whatever the module or a user supplied into the canonical
// conversation key ("peer", docs/api.md 1.3), deciding whether a string is a
// number an SMS can be sent to (3.4), recognising emergency numbers (6.3) and
// masking numbers for logs.
//
// The rules must stay byte-for-byte compatible with the app's PeerInput and
// EmergencyNumbers and with the Python mock: the same counterpart has to map
// to the same peer string forever, or a conversation splits in two.
package numbers

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// hiddenAliases are what switches and modules put in place of a withheld
// caller ID. They all become the empty peer.
var hiddenAliases = map[string]bool{
	"anonymous": true, "unknown": true, "private": true,
	"restricted": true, "unavailable": true, "withheld": true,
}

// FoldWidth turns full-width digits, plus sign, parentheses, hyphen and the
// ideographic space into their ASCII forms. Numbers pasted from Chinese web
// pages and chats often come full-width. Other characters are left alone.
func FoldWidth(s string) string {
	if !strings.ContainsFunc(s, func(r rune) bool { return r >= 0x3000 }) {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		switch {
		case r >= 0xFF10 && r <= 0xFF19:
			b.WriteByte(byte('0' + r - 0xFF10))
		case r == 0xFF0B:
			b.WriteByte('+')
		case r == 0xFF08:
			b.WriteByte('(')
		case r == 0xFF09:
			b.WriteByte(')')
		case r == 0xFF0D:
			b.WriteByte('-')
		case r == 0x3000:
			b.WriteByte(' ')
		default:
			b.WriteRune(r)
		}
	}
	return b.String()
}

// isInvisible reports Unicode format characters that ride along when a number
// is copied from the contacts app (direction marks, zero-width characters).
func isInvisible(r rune) bool {
	switch r {
	case '\u200B', '\u200C', '\u200D', '\u200E', '\u200F',
		'\u202A', '\u202B', '\u202C', '\u202D', '\u202E',
		'\u2060', '\u2066', '\u2067', '\u2068', '\u2069', '\uFEFF':
		return true
	}
	return false
}

// isSeparator reports characters people put between digit groups.
func isSeparator(r rune) bool {
	if unicode.IsSpace(r) || isInvisible(r) {
		return true
	}
	switch r {
	case '-', '(', ')', '.', '\u2010', '\u2011', '\u2012', '\u2013', '\u2014':
		return true
	}
	return false
}

func trim(s string) string {
	return strings.TrimFunc(s, func(r rune) bool { return unicode.IsSpace(r) || isInvisible(r) })
}

func allDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// Normalize maps a raw number to its peer string (docs/api.md 1.3):
//
//   - mainland mobiles and landlines (with trunk 0) become E.164 +86…;
//   - 0086 and 00 + another country code become +…;
//   - a trunk 0 written after +86/0086 is dropped;
//   - service short codes and SMS channel numbers stay as bare digits;
//   - alphanumeric senders are kept as they are (only trimmed);
//   - withheld numbers ("anonymous", "unknown", …, or nothing) become "".
//
// Normalize is idempotent.
func Normalize(raw string) string {
	s := trim(raw)
	if hiddenAliases[strings.ToLower(s)] {
		return ""
	}
	var b strings.Builder
	for _, r := range FoldWidth(s) {
		if !isSeparator(r) {
			b.WriteRune(r)
		}
	}
	compact := b.String()
	if compact == "" {
		return ""
	}
	plus := strings.HasPrefix(compact, "+")
	digits := strings.TrimPrefix(compact, "+")
	if !allDigits(digits) {
		return s // alphanumeric sender
	}
	switch {
	case plus:
		return "+" + dropTrunkZeroAfter86(digits)
	case strings.HasPrefix(digits, "0086"):
		return "+" + dropTrunkZeroAfter86(digits[2:])
	case len(digits) > 4 && strings.HasPrefix(digits, "00") && digits[2] != '0':
		return "+" + digits[2:] // international prefix 00 + a country code other than 86
	case isMainlandMobile(digits):
		return "+86" + digits
	case isTrunkPrefixedLandline(digits):
		return "+86" + digits[1:]
	}
	return digits
}

// dropTrunkZeroAfter86 removes one trunk 0 written right after country code
// 86 ("86 010 6234 5678", "86 0138…"). The input has no plus sign.
func dropTrunkZeroAfter86(d string) string {
	if !strings.HasPrefix(d, "86") {
		return d
	}
	rest := d[2:]
	if len(rest) >= 2 && rest[0] == '0' && rest[1] != '0' {
		return "86" + rest[1:]
	}
	return d
}

func isMainlandMobile(d string) bool {
	return len(d) == 11 && d[0] == '1' && d[1] >= '3' && d[1] <= '9'
}

// isTrunkPrefixedLandline is "0 + area code + number", 10–12 digits in all.
func isTrunkPrefixedLandline(d string) bool {
	return len(d) >= 10 && len(d) <= 12 && d[0] == '0' && d[1] != '0'
}

// ValidRecipient reports whether a normalised peer is something an SMS can
// be addressed to (docs/api.md 3.4): E.164 (+ and 4–15 digits, first not 0)
// or 3–20 bare digits (short codes, channel numbers).
func ValidRecipient(peer string) bool {
	if rest, ok := strings.CutPrefix(peer, "+"); ok {
		return len(rest) >= 4 && len(rest) <= 15 && rest[0] != '0' && allDigits(rest)
	}
	return len(peer) >= 3 && len(peer) <= 20 && allDigits(peer)
}

// EmergencyKind says where an emergency number would be answered.
type EmergencyKind int

const (
	NotEmergency EmergencyKind = iota
	// Domestic numbers are in the mainland-China (+86) numbering plan;
	// dialled through the module they reach the emergency service of the
	// city the module is in.
	Domestic
	// Foreign numbers belong to other numbering plans or are international;
	// dialled through a +86 SIM they rarely reach anything useful.
	Foreign
)

func (k EmergencyKind) String() string {
	switch k {
	case Domestic:
		return "domestic"
	case Foreign:
		return "foreign"
	}
	return "none"
}

var (
	domesticEmergency = map[string]bool{"110": true, "119": true, "120": true, "122": true, "12110": true, "12395": true, "12119": true}
	foreignEmergency  = map[string]bool{"999": true, "995": true, "112": true, "911": true}
	areaDialable      = map[string]bool{"110": true, "119": true, "120": true, "122": true}
)

// EmergencyCanonical returns the bare emergency number a string dials
// ("+86 120" → "120", "021-110" → "110"), or "" if it is not one. Rules
// (docs/api.md 6.3), after folding width, removing blanks, hyphens,
// parentheses and dots, and stripping a leading +86/0086:
//
//	(a) the whole string is in the table;
//	(b) a single trunk 0, then exactly area code + 110/119/120/122;
//	(c) +86/0086 was stripped and the rest is exactly area code + 110/119/120/122.
func EmergencyCanonical(number string) string {
	var b strings.Builder
	for _, r := range FoldWidth(number) {
		switch r {
		case ' ', '\t', '\n', '-', '(', ')', '.', '\u00A0', '\u3000':
			continue
		}
		b.WriteRune(r)
	}
	s := b.String()
	hadCC := false
	if rest, ok := strings.CutPrefix(s, "+86"); ok {
		s, hadCC = rest, true
	} else if rest, ok := strings.CutPrefix(s, "0086"); ok {
		s, hadCC = rest, true
	}
	if domesticEmergency[s] || foreignEmergency[s] {
		return s
	}
	if strings.HasPrefix(s, "0") && isAreaCodePlusEmergency(s[1:]) {
		return s[len(s)-3:]
	}
	if hadCC && isAreaCodePlusEmergency(s) {
		return s[len(s)-3:]
	}
	return ""
}

// isAreaCodePlusEmergency: two-digit area codes are 10 and 2x, three-digit
// ones start with 3–9.
func isAreaCodePlusEmergency(s string) bool {
	if !allDigits(s) || len(s) < 3 || !areaDialable[s[len(s)-3:]] {
		return false
	}
	switch len(s) {
	case 5:
		return strings.HasPrefix(s, "10") || s[0] == '2'
	case 6:
		return s[0] >= '3' && s[0] <= '9'
	}
	return false
}

// Emergency classifies a number.
func Emergency(number string) EmergencyKind {
	c := EmergencyCanonical(number)
	switch {
	case c == "":
		return NotEmergency
	case domesticEmergency[c]:
		return Domestic
	default:
		return Foreign
	}
}

// IsEmergency reports whether the number is an emergency number.
func IsEmergency(number string) bool { return EmergencyCanonical(number) != "" }

// Mask shortens a number for logs: the first three and last two characters
// survive ("+8613800138000" → "+86…00"). Short strings are masked entirely;
// the empty peer stays empty so "withheld" remains visible in logs.
func Mask(peer string) string {
	n := utf8.RuneCountInString(peer)
	switch {
	case n == 0:
		return ""
	case n <= 5:
		return "…"
	}
	r := []rune(peer)
	return string(r[:3]) + "…" + string(r[n-2:])
}

// MaskToken keeps the first and last four characters of a secret-ish token
// (push tokens), which is what docs/api.md 2.3 allows in logs.
func MaskToken(t string) string {
	if len(t) <= 8 {
		return "…"
	}
	return t[:4] + "…" + t[len(t)-4:]
}
