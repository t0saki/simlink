package pdu

import (
	"bytes"
	"encoding/hex"
	"errors"
	"strings"
	"testing"
	"time"
	"unicode/utf16"
)

func TestAlphabetTable(t *testing.T) {
	if len(gsm7Basic) != 128 {
		t.Fatalf("basic table has %d entries, want 128", len(gsm7Basic))
	}
	for r, s := range gsm7BasicRev {
		if gsm7Basic[s] != r {
			t.Errorf("reverse table maps %q to %#x, which decodes to %q", r, s, gsm7Basic[s])
		}
	}
}

// Vectors from public references and from an independent encoder (a short
// Python script written from TS 23.040/23.038, not from this package).
func TestDecodeVectors(t *testing.T) {
	cst := time.FixedZone("", 8*3600)
	tests := []struct {
		name    string
		hex     string
		typ     Type
		smsc    string
		addr    string
		alpha   bool
		when    time.Time
		enc     Encoding
		text    string
		concat  *Concat
		port    int
		class   int
		dataHex string
	}{
		{
			// The classic dreamfabric.com SMS-DELIVER example.
			name: "dreamfabric deliver",
			hex:  "07917283010010F5040BC87238880900F10000993092516195800AE8329BFD4697D9EC37",
			typ:  Deliver, smsc: "+27381000015", addr: "27838890001",
			when: time.Date(1999, 3, 29, 15, 16, 59, 0, time.FixedZone("", 2*3600)),
			enc:  GSM7, text: "hellohello", class: -1,
		},
		{
			// Wikipedia / dreamfabric SMS-SUBMIT with a relative validity period.
			name: "submit with relative VP",
			hex:  "0011000B916407281553F80000AA0AE8329BFD4697D9EC37",
			typ:  Submit, addr: "+46708251358", enc: GSM7, text: "hellohello", class: -1,
		},
		{
			name: "gsm7 concatenated part 1 with extension characters",
			hex:  "0891683108100005F0440D91683108108300F000006221129003502395050003A70201A8E832285E4F8FD720B1FC7D7783CC6F3C485D6FC3E7A0B7BD2C07D1D165103BACCF83C8EFB30B44459741F17A7ABC0689E5EFBB1B647EE341EA7A1B3E07BDED6539888E2E83D8617D1E447E9F5D202ABA0C8AD7D3E335482C7FDFDD20F31B0F52D7DBF039E86D2FCB41747419C40EEBF320F2FBEC026D78B1976CE303",
			typ:  Deliver, smsc: "+8613800100500", addr: "+8613800138000",
			when:   time.Date(2026, 12, 21, 9, 30, 5, 0, cst),
			enc:    GSM7,
			text:   strings.Repeat("The quick brown fox jumps over the lazy dog. ", 3) + "[1/2]",
			concat: &Concat{Ref: 0xA7, Total: 2, Seq: 1}, class: -1,
		},
		{
			name: "gsm7 concatenated part 2",
			hex:  "0891683108100005F0440D91683108108300F000006221129003502312050003A70202A8E1341BB4296F509B14",
			typ:  Deliver, smsc: "+8613800100500", addr: "+8613800138000",
			when: time.Date(2026, 12, 21, 9, 30, 5, 0, cst),
			enc:  GSM7, text: "Tail €{}", concat: &Concat{Ref: 0xA7, Total: 2, Seq: 2}, class: -1,
		},
		{
			name: "ucs2 with surrogate pair, 16-bit concat and an unknown IE first",
			hex:  "0891683108100005F04405810180F600086210203040500A16092401000804123403024F60597DD83DDE004E16754C",
			typ:  Deliver, smsc: "+8613800100500", addr: "10086",
			when:   time.Date(2026, 1, 2, 3, 4, 5, 0, time.FixedZone("", -5*3600)),
			enc:    UCS2,
			text:   "你好😀世界",
			concat: &Concat{Ref: 0x1234, Total: 3, Seq: 2}, class: -1,
		},
		{
			name: "alphanumeric sender",
			hex:  "0891683108100005F0040DD0457CB80D67970100006221129003502314C337B90CA2E164B9D80CB4A16C7A1BE0E605",
			typ:  Deliver, smsc: "+8613800100500", addr: "Example", alpha: true,
			when: time.Date(2026, 12, 21, 9, 30, 5, 0, cst),
			enc:  GSM7, text: "Code 482913 ^~|\\", class: -1,
		},
		{
			name: "8-bit data with a WAP push port, class 0 via DCS group F",
			hex:  "0891683108100005F0440D91683108108300F000F462211290035023080605040B8423F0",
			typ:  Deliver, smsc: "+8613800100500", addr: "+8613800138000",
			when: time.Date(2026, 12, 21, 9, 30, 5, 0, cst),
			enc:  EightBit, port: 0x0B84, class: 0, dataHex: "",
		},
		{
			name: "status report",
			hex:  "0006D60B911326880736F4111011719551401110117195714000",
			typ:  StatusReport, addr: "+31628870634",
			when: time.Date(2011, 1, 11, 17, 59, 15, 0, time.FixedZone("", 1*3600)),
			enc:  GSM7, class: -1,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			m, err := DecodeHex(tc.hex)
			if err != nil {
				t.Fatalf("decode: %v", err)
			}
			if m.Type != tc.typ || m.SMSC != tc.smsc || m.Address != tc.addr || m.Alphanumeric != tc.alpha {
				t.Errorf("type/smsc/addr/alpha = %v %q %q %v, want %v %q %q %v",
					m.Type, m.SMSC, m.Address, m.Alphanumeric, tc.typ, tc.smsc, tc.addr, tc.alpha)
			}
			if !m.Time.Equal(tc.when) {
				t.Errorf("time = %v, want %v", m.Time, tc.when)
			}
			if !tc.when.IsZero() {
				_, got := m.Time.Zone()
				_, want := tc.when.Zone()
				if got != want {
					t.Errorf("zone offset = %d, want %d", got, want)
				}
			}
			if m.Encoding != tc.enc || m.Text != tc.text {
				t.Errorf("enc/text = %v %q, want %v %q", m.Encoding, m.Text, tc.enc, tc.text)
			}
			if (m.Concat == nil) != (tc.concat == nil) || (m.Concat != nil && *m.Concat != *tc.concat) {
				t.Errorf("concat = %+v, want %+v", m.Concat, tc.concat)
			}
			if m.Port != tc.port || m.Class != tc.class {
				t.Errorf("port/class = %d %d, want %d %d", m.Port, m.Class, tc.port, tc.class)
			}
		})
	}
}

func TestStatusReportFields(t *testing.T) {
	m, err := DecodeHex("0006D60B911326880736F4111011719551401110117195714000")
	if err != nil {
		t.Fatal(err)
	}
	if m.Reference != 0xD6 || m.Status != 0 {
		t.Errorf("ref/status = %d/%d", m.Reference, m.Status)
	}
	if m.Discharge.IsZero() {
		t.Error("discharge time not decoded")
	}
}

func TestDecodeDCS(t *testing.T) {
	tests := []struct {
		dcs   byte
		enc   Encoding
		class int
	}{
		{0x00, GSM7, -1},
		{0x04, EightBit, -1},
		{0x08, UCS2, -1},
		{0x0C, GSM7, -1}, // reserved alphabet
		{0x10, GSM7, 0},  // flash
		{0x18, UCS2, 0},
		{0x19, UCS2, 1},
		{0x24, EightBit, -1}, // compressed GSM7: kept as bytes
		{0x48, UCS2, -1},     // auto-deletion group
		{0xC0, GSM7, -1},     // message waiting, discard
		{0xD8, GSM7, -1},
		{0xE0, UCS2, -1},
		{0xF0, GSM7, 0},
		{0xF6, EightBit, 2},
		{0x80, GSM7, -1}, // reserved group
	}
	for _, tc := range tests {
		var m Message
		m.Class = -1
		m.setDCS(tc.dcs)
		if m.Encoding != tc.enc || m.Class != tc.class {
			t.Errorf("DCS %#02x: enc %v class %d, want %v %d", tc.dcs, m.Encoding, m.Class, tc.enc, tc.class)
		}
	}
}

func TestDecodeErrors(t *testing.T) {
	tests := []struct {
		name string
		hex  string
		want error
	}{
		{"empty", "", ErrTruncated},
		{"smsc longer than pdu", "0791", ErrTruncated},
		{"no first octet", "00", ErrTruncated},
		{"reserved mti", "0003", ErrUnsupported},
		{"address cut", "00040B91", ErrTruncated},
		{"no scts", "00040B916407281553F80000", ErrTruncated},
		{"header longer than data", "00440B916407281553F8000099309251619580050A0500", ErrTruncated},
		{"udhi without data", "00440B916407281553F8000099309251619580FF", ErrTruncated},
	}
	for _, tc := range tests {
		_, err := DecodeHex(tc.hex)
		if !errors.Is(err, tc.want) {
			t.Errorf("%s: err = %v, want %v", tc.name, err, tc.want)
		}
	}
	if _, err := DecodeHex("zz"); err == nil {
		t.Error("bad hex accepted")
	}
}

func TestDecodeLenient(t *testing.T) {
	// UDL claims 20 septets but only "hellohello" is there.
	m, err := DecodeHex("00040B916407281553F8000099309251619580" + "14" + "E8329BFD4697D9EC37")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(m.Text, "hellohello") {
		t.Errorf("text = %q", m.Text)
	}
	// Invalid time stamp: message still decodes with a zero time.
	m, err = DecodeHex("00040B916407281553F800009913925161958000")
	if err != nil {
		t.Fatal(err)
	}
	if !m.Time.IsZero() {
		t.Errorf("invalid month accepted: %v", m.Time)
	}
	// A lone high surrogate in UCS2 becomes U+FFFD instead of failing.
	m, err = DecodeHex("00040B916407281553F8000899309251619580040041D83D")
	if err != nil {
		t.Fatal(err)
	}
	if m.Text != "A\uFFFD" {
		t.Errorf("text = %q", m.Text)
	}
}

func TestHeaderEdgeCases(t *testing.T) {
	tests := []struct {
		name   string
		header []byte
		concat *Concat
	}{
		{"seq zero ignored", []byte{0x00, 0x03, 0x01, 0x02, 0x00}, nil},
		{"seq beyond total ignored", []byte{0x00, 0x03, 0x01, 0x02, 0x03}, nil},
		{"total one is single", []byte{0x00, 0x03, 0x01, 0x01, 0x01}, nil},
		{"wrong IE length skipped", []byte{0x00, 0x02, 0x01, 0x02, 0x00, 0x03, 0x09, 0x03, 0x01}, &Concat{9, 3, 1}},
		{"truncated IE", []byte{0x00, 0x03, 0x01}, nil},
		{"unknown then 16-bit", []byte{0x70, 0x00, 0x08, 0x04, 0xAB, 0xCD, 0x02, 0x02}, &Concat{0xABCD, 2, 2}},
	}
	for _, tc := range tests {
		var m Message
		m.parseHeader(tc.header)
		if (m.Concat == nil) != (tc.concat == nil) || (m.Concat != nil && *m.Concat != *tc.concat) {
			t.Errorf("%s: concat = %+v, want %+v", tc.name, m.Concat, tc.concat)
		}
	}
}

func TestGSM7Escapes(t *testing.T) {
	tests := []struct {
		septets []byte
		want    string
	}{
		{[]byte{0x1B, 0x65}, "€"},
		{[]byte{0x61, 0x1B}, "a"},        // trailing escape dropped
		{[]byte{0x1B, 0x41}, "A"},        // unknown key shows the basic character
		{[]byte{0x1B, 0x1B, 0x61}, " a"}, // escape-escape is reserved: a space
		{[]byte{0x00, 0x11, 0x7F}, "@_à"},
	}
	for _, tc := range tests {
		if got := decodeGSM7(tc.septets); got != tc.want {
			t.Errorf("decodeGSM7(% x) = %q, want %q", tc.septets, got, tc.want)
		}
	}
	if got := hex.EncodeToString(packSeptets([]byte{0x61, 0x62, 0x1B, 0x65}, 0)); got != "61f1a60c" {
		t.Errorf("pack ab€ = %s", got)
	}
}

func TestEncodeSubmitSingle(t *testing.T) {
	tests := []struct {
		to, text string
		want     string
		tpduLen  int
	}{
		// Matches the classic example's user data byte for byte.
		{"+46708251358", "hellohello", "0001000B916407281553F800000AE8329BFD4697D9EC37", 22},
		{"10086", "CXYE", "00010005810180F6000004436CB608", 14},
		{"10086", "你好", "00010005810180F60008044F60597D", 14},
		{"+8613800138000", "", "0001000D91683108108300F0000000", 14},
	}
	for _, tc := range tests {
		parts, err := EncodeSubmit(tc.to, tc.text, 0)
		if err != nil {
			t.Fatalf("%q: %v", tc.text, err)
		}
		if len(parts) != 1 {
			t.Fatalf("%q: %d parts", tc.text, len(parts))
		}
		if parts[0].Hex() != tc.want || parts[0].TPDULen != tc.tpduLen {
			t.Errorf("%q: got %s (%d), want %s (%d)", tc.text, parts[0].Hex(), parts[0].TPDULen, tc.want, tc.tpduLen)
		}
		if parts[0].TPDULen != len(parts[0].PDU)-1 {
			t.Errorf("TPDULen does not exclude the 00 prefix")
		}
	}
}

func TestEncodeSubmitBadAddress(t *testing.T) {
	for _, to := range []string{"", "+", "abc", "138 0013 8000", "+86-138", "123456789012345678901", "1+2"} {
		if _, err := EncodeSubmit(to, "x", 0); !errors.Is(err, ErrBadAddress) {
			t.Errorf("%q: err = %v", to, err)
		}
	}
	if _, err := EncodeSubmit("*21#", "x", 0); err != nil {
		t.Errorf("service code rejected: %v", err)
	}
}

func TestSplitBoundaries(t *testing.T) {
	tests := []struct {
		name  string
		text  string
		enc   Encoding
		parts int
	}{
		{"160 gsm7 fits", strings.Repeat("a", 160), GSM7, 1},
		{"161 gsm7 splits", strings.Repeat("a", 161), GSM7, 2},
		{"306 gsm7 is two parts", strings.Repeat("a", 306), GSM7, 2},
		{"307 gsm7 is three", strings.Repeat("a", 307), GSM7, 3},
		{"80 euro signs are 160 septets", strings.Repeat("€", 80), GSM7, 1},
		{"81 euro signs", strings.Repeat("€", 81), GSM7, 2},
		{"70 ucs2 fits", strings.Repeat("中", 70), UCS2, 1},
		{"71 ucs2 splits", strings.Repeat("中", 71), UCS2, 2},
		{"134 ucs2 is two", strings.Repeat("中", 134), UCS2, 2},
		{"135 ucs2 is three", strings.Repeat("中", 135), UCS2, 3},
		{"35 emoji fit (70 units)", strings.Repeat("😀", 35), UCS2, 1},
		{"one non-gsm char forces ucs2", strings.Repeat("a", 100) + "ç", UCS2, 2},
	}
	for _, tc := range tests {
		enc, n, err := Count(tc.text)
		if err != nil || enc != tc.enc || n != tc.parts {
			t.Errorf("%s: Count = %v %d %v, want %v %d", tc.name, enc, n, err, tc.enc, tc.parts)
		}
	}
	if _, _, err := Count(strings.Repeat("中", 67*255+1)); !errors.Is(err, ErrTooLong) {
		t.Errorf("256 parts: err = %v", err)
	}
}

func TestSplitNeverBreaksPairs(t *testing.T) {
	// 152 plain septets then an extension character: the escape would be
	// septet 153, so it must move to the next part.
	text := strings.Repeat("a", 152) + "€" + strings.Repeat("b", 20)
	c, err := split(text)
	if err != nil {
		t.Fatal(err)
	}
	if len(c.parts[0]) != 152 || c.parts[1][0] != esc {
		t.Errorf("escape split across parts: first part %d septets", len(c.parts[0]))
	}
	// 66 BMP characters then an emoji: its high surrogate would be unit 67.
	text = strings.Repeat("中", 66) + "😀" + strings.Repeat("文", 10)
	c, err = split(text)
	if err != nil {
		t.Fatal(err)
	}
	if len(c.parts[0]) != 66*2 {
		t.Errorf("surrogate pair split: first part %d bytes", len(c.parts[0]))
	}
	if r := rune(uint16(c.parts[1][0])<<8 | uint16(c.parts[1][1])); !utf16.IsSurrogate(r) {
		t.Errorf("second part does not start with the pair")
	}
}

func TestEncodeSubmitConcatRoundTrip(t *testing.T) {
	texts := []string{
		strings.Repeat("0123456789", 40) + "[end]",
		strings.Repeat("你好，世界。", 30) + "😀🎉",
		strings.Repeat("a", 152) + "€€€" + strings.Repeat("{}", 100),
		strings.Repeat("中", 66) + "😀" + strings.Repeat("😀", 70),
	}
	for _, text := range texts {
		parts, err := EncodeSubmit("+8613800138000", text, 0x42)
		if err != nil {
			t.Fatal(err)
		}
		if len(parts) < 2 {
			t.Fatalf("expected several parts, got %d", len(parts))
		}
		var msgs []*Message
		for i, p := range parts {
			if p.PDU[0] != 0x00 {
				t.Errorf("part %d: SMSC prefix %#x", i, p.PDU[0])
			}
			if p.PDU[1]&0x40 == 0 {
				t.Errorf("part %d: UDHI not set", i)
			}
			if p.TPDULen > 164 {
				t.Errorf("part %d: TPDU %d octets exceeds the maximum", i, p.TPDULen)
			}
			m, err := Decode(p.PDU)
			if err != nil {
				t.Fatalf("part %d: %v", i, err)
			}
			if m.Type != Submit || m.Address != "+8613800138000" {
				t.Errorf("part %d: type %v addr %q", i, m.Type, m.Address)
			}
			want := Concat{Ref: 0x42, Total: len(parts), Seq: i + 1}
			if m.Concat == nil || *m.Concat != want {
				t.Errorf("part %d: concat %+v, want %+v", i, m.Concat, want)
			}
			// Each part decodes on its own without broken characters.
			if strings.ContainsRune(m.Text, '\uFFFD') {
				t.Errorf("part %d has a broken character", i)
			}
			msgs = append(msgs, m)
		}
		if got := JoinText(msgs); got != text {
			t.Errorf("round trip mismatch:\n got %q\nwant %q", got, text)
		}
	}
}

func TestEncodeDeliverRoundTrip(t *testing.T) {
	at := time.Date(2026, 12, 21, 18, 4, 5, 0, time.FixedZone("", 8*3600))
	tests := []struct {
		from, text string
		alpha      bool
	}{
		{"+8613800138000", "Your code is 482913", false},
		{"10086", strings.Repeat("尊敬的客户，", 30), false},
		{"Example", "Hello {there}", true},
	}
	for _, tc := range tests {
		pdus, err := EncodeDeliver(DeliverParams{SMSC: "+8613800100500", From: tc.from, Text: tc.text, Time: at, Ref: 7})
		if err != nil {
			t.Fatal(err)
		}
		var msgs []*Message
		for _, p := range pdus {
			m, err := Decode(p)
			if err != nil {
				t.Fatal(err)
			}
			if m.Type != Deliver || m.Address != tc.from || m.Alphanumeric != tc.alpha || m.SMSC != "+8613800100500" {
				t.Errorf("got %v %q alpha=%v smsc=%q", m.Type, m.Address, m.Alphanumeric, m.SMSC)
			}
			if !m.Time.Equal(at) {
				t.Errorf("time %v, want %v", m.Time, at)
			}
			msgs = append(msgs, m)
		}
		if got := JoinText(msgs); got != tc.text {
			t.Errorf("text %q, want %q", got, tc.text)
		}
	}
	if _, err := EncodeDeliver(DeliverParams{From: "A name that is far too long"}); !errors.Is(err, ErrBadAddress) {
		t.Errorf("long alpha sender: %v", err)
	}
}

func TestJoinTextAcrossSplitPairs(t *testing.T) {
	// A sender that split a surrogate pair and an escape sequence between
	// parts: each part alone is broken, joined they are whole.
	p1 := &Message{Encoding: UCS2, UserData: []byte{0x4F, 0x60, 0xD8, 0x3D}}
	p2 := &Message{Encoding: UCS2, UserData: []byte{0xDE, 0x00}}
	if got := JoinText([]*Message{p1, p2}); got != "你😀" {
		t.Errorf("ucs2 join = %q", got)
	}
	g1 := &Message{Encoding: GSM7, UserData: []byte{0x61, esc}}
	g2 := &Message{Encoding: GSM7, UserData: []byte{0x65, 0x62}}
	if got := JoinText([]*Message{g1, g2}); got != "a€b" {
		t.Errorf("gsm7 join = %q", got)
	}
	if got := JoinText([]*Message{g1, nil, {Type: StatusReport}, p1, p2}); got != "a你😀" {
		t.Errorf("mixed join = %q", got)
	}
}

func TestTimestampRoundTrip(t *testing.T) {
	for _, off := range []int{0, 8 * 3600, -5 * 3600, 5*3600 + 1800, -(3*3600 + 2700)} {
		at := time.Date(2030, 2, 28, 23, 59, 58, 0, time.FixedZone("", off))
		got := decodeTimestamp(encodeTimestamp(at))
		_, gotOff := got.Zone()
		if !got.Equal(at) || gotOff != off {
			t.Errorf("offset %d: got %v", off, got)
		}
	}
}

func TestHashStable(t *testing.T) {
	a := []byte{0x00, 0x04, 0x01}
	if Hash(a) != Hash(append([]byte(nil), a...)) {
		t.Error("hash not stable")
	}
	if Hash(a) == Hash([]byte{0x00, 0x04, 0x02}) {
		t.Error("hash collision on different input")
	}
	if len(Hash(nil)) != 64 {
		t.Error("hash is not hex SHA-256")
	}
}

func TestSemiOctets(t *testing.T) {
	b := encodeSemiOctets("12*#5")
	if !bytes.Equal(b, []byte{0x21, 0xBA, 0xF5}) {
		t.Errorf("encode = % x", b)
	}
	if got := decodeSemiOctets(b, 6); got != "12*#5" {
		t.Errorf("decode = %q", got)
	}
}
