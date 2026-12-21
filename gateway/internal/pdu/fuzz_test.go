package pdu

import (
	"encoding/hex"
	"strings"
	"testing"
)

func FuzzDecode(f *testing.F) {
	for _, s := range []string{
		"07917283010010F5040BC87238880900F10000993092516195800AE8329BFD4697D9EC37",
		"0011000B916407281553F80000AA0AE8329BFD4697D9EC37",
		"0891683108100005F04405810180F600086210203040500A16092401000804123403024F60597DD83DDE004E16754C",
		"0891683108100005F0040DD0457CB80D67970100006221129003502314C337B90CA2E164B9D80CB4A16C7A1BE0E605",
		"0006D60B911326880736F4111011719551401110117195714000",
		"00440B916407281553F8000099309251619580FF",
	} {
		b, _ := hex.DecodeString(s)
		f.Add(b)
	}
	f.Fuzz(func(t *testing.T, b []byte) {
		m, err := Decode(b)
		if err == nil && m == nil {
			t.Fatal("nil message without error")
		}
		if err == nil {
			_ = JoinText([]*Message{m, m})
		}
	})
}

func FuzzEncodeSubmit(f *testing.F) {
	f.Add("hello", uint8(1))
	f.Add(strings.Repeat("€", 90), uint8(2))
	f.Add(strings.Repeat("中😀", 60), uint8(3))
	f.Add("\xff\xfe broken utf-8", uint8(4))
	f.Fuzz(func(t *testing.T, text string, ref uint8) {
		if len(text) > 4000 {
			return
		}
		parts, err := EncodeSubmit("+8613800138000", text, ref)
		if err != nil {
			return // too long
		}
		var msgs []*Message
		for i, p := range parts {
			if p.TPDULen != len(p.PDU)-1 || p.TPDULen > 164 {
				t.Fatalf("part %d: bad length %d", i, p.TPDULen)
			}
			m, err := Decode(p.PDU)
			if err != nil {
				t.Fatalf("part %d does not decode: %v", i, err)
			}
			msgs = append(msgs, m)
		}
		// Invalid UTF-8 is sent as U+FFFD, which is what []rune makes of it.
		if got, want := JoinText(msgs), string([]rune(text)); got != want {
			t.Fatalf("round trip: got %q want %q", got, want)
		}
	})
}
