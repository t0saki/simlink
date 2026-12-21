package pdu

import "strings"

// gsm7Basic is the GSM 7-bit default alphabet (3GPP TS 23.038 6.2.1),
// indexed by septet value. Position 0x1B is the escape to the extension
// table; it never stands for a character of its own.
var gsm7Basic = []rune("@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ\x1bÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?" +
	"¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà")

const esc = 0x1B

// gsm7Ext is the default extension table (TS 23.038 6.2.1.1): the
// characters reached by an escape septet followed by the key.
var gsm7Ext = map[byte]rune{
	0x0A: '\f', 0x14: '^', 0x28: '{', 0x29: '}', 0x2F: '\\',
	0x3C: '[', 0x3D: '~', 0x3E: ']', 0x40: '|', 0x65: '€',
}

var (
	gsm7BasicRev = func() map[rune]byte {
		m := make(map[rune]byte, len(gsm7Basic))
		for i, r := range gsm7Basic {
			if i != esc {
				m[r] = byte(i)
			}
		}
		return m
	}()
	gsm7ExtRev = func() map[rune]byte {
		m := make(map[rune]byte, len(gsm7Ext))
		for k, r := range gsm7Ext {
			m[r] = k
		}
		return m
	}()
)

// toSeptets maps text to GSM 7-bit septets, extension characters taking two
// (escape + key). ok is false when some character has no GSM 7-bit form.
func toSeptets(text string) (septets []byte, ok bool) {
	septets = make([]byte, 0, len(text))
	for _, r := range text {
		if s, found := gsm7BasicRev[r]; found {
			septets = append(septets, s)
			continue
		}
		if s, found := gsm7ExtRev[r]; found {
			septets = append(septets, esc, s)
			continue
		}
		return nil, false
	}
	return septets, true
}

// decodeGSM7 turns unpacked septets into text. An escape followed by a key
// that is not in the extension table shows the basic character for that key,
// as TS 23.038 asks receivers to do; a trailing escape is dropped.
func decodeGSM7(septets []byte) string {
	var sb strings.Builder
	sb.Grow(len(septets))
	for i := 0; i < len(septets); i++ {
		s := septets[i] & 0x7F
		if s != esc {
			sb.WriteRune(gsm7Basic[s])
			continue
		}
		if i+1 >= len(septets) {
			break
		}
		i++
		key := septets[i] & 0x7F
		if r, ok := gsm7Ext[key]; ok {
			sb.WriteRune(r)
		} else if key == esc {
			sb.WriteRune(' ') // reserved for a further extension table
		} else {
			sb.WriteRune(gsm7Basic[key])
		}
	}
	return sb.String()
}

// unpackSeptets reads n septets packed LSB first, starting startBit bits into
// b. It stops early rather than reading past the end of b.
func unpackSeptets(b []byte, startBit, n int) []byte {
	if n <= 0 || startBit < 0 {
		return nil
	}
	out := make([]byte, 0, min(n, len(b)*8/7+1))
	for i := 0; i < n; i++ {
		bit := startBit + 7*i
		idx, shift := bit/8, bit%8
		if idx >= len(b) {
			break
		}
		v := uint16(b[idx]) >> shift
		if shift > 1 {
			if idx+1 >= len(b) {
				break // the septet's high bits are missing
			}
			v |= uint16(b[idx+1]) << (8 - shift)
		}
		out = append(out, byte(v&0x7F))
	}
	return out
}

// packSeptets packs septets LSB first into a fresh slice, leaving the first
// startBit bits zero for a user data header.
func packSeptets(septets []byte, startBit int) []byte {
	total := startBit + 7*len(septets)
	out := make([]byte, (total+7)/8)
	for i, s := range septets {
		bit := startBit + 7*i
		idx, shift := bit/8, bit%8
		v := uint16(s&0x7F) << shift
		out[idx] |= byte(v)
		if shift > 1 {
			out[idx+1] |= byte(v >> 8)
		}
	}
	return out
}
