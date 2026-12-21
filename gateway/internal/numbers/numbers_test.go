package numbers

import "testing"

func TestNormalize(t *testing.T) {
	tests := []struct{ in, want string }{
		// docs/api.md 1.3 table.
		{"13800138000", "+8613800138000"},
		{"021-58881234", "+862158881234"},
		{"010-62345678", "+861062345678"},
		{"0086 138 0013 8000", "+8613800138000"},
		{"10086", "10086"},
		{"95588", "95588"},
		{"106575001234567", "106575001234567"},
		{"1069070069", "1069070069"},
		{"Apple", "Apple"},
		{"anonymous", ""},
		{"unknown", ""},
		{"Unknown", ""},
		{"PRIVATE", ""},
		{"restricted", ""},
		{"unavailable", ""},
		{"withheld", ""},
		{"+6591234567", "+6591234567"},
		{"0065 9123 4567", "+6591234567"},
		{"00852 9123 4567", "+85291234567"},
		{"+86 010 62345678", "+861062345678"},
		{"+86 (0)10 6234 5678", "+861062345678"},
		{"0086 010 62345678", "+861062345678"},
		{"+86 0138 0013 8000", "+8613800138000"},
		// 3.4 / the app's PeerInputTests.
		{"138 0013 8000", "+8613800138000"},
		{"138-0013-8000", "+8613800138000"},
		{"+86 138 0013 8000", "+8613800138000"},
		{"+8613800138000", "+8613800138000"},
		{"\u202A+86 138 0013 8000\u202C", "+8613800138000"},
		{"+1 (415) 555-0100", "+14155550100"},
		{"955 88", "95588"},
		{"021 5888 1234", "+862158881234"},
		{"0755-8888 1234", "+8675588881234"},
		{"010 6234 5678", "+861062345678"},
		{"(010) 6907-0069", "+861069070069"},
		{"0138 0013 8000", "+8613800138000"},
		{"0086 21 5888 1234", "+862158881234"},
		{"0123456", "0123456"},
		{"+86 010 6234 5678", "+861062345678"},
		{"0086 010 6234 5678", "+861062345678"},
		// Full-width digits, plus, parentheses, hyphen, ideographic space.
		{"１３８００１３８０００", "+8613800138000"},
		{"＋８６ １３８ ００１３ ８０００", "+8613800138000"},
		{"（０１０）６２３４－５６７８", "+861062345678"},
		{"９５５８８", "95588"},
		{"+65 9123 4567", "+6591234567"},
		{"4008208820", "4008208820"},
		{"  Apple ", "Apple"},
		{"", ""},
		{"   ", ""},
		{"\u200B", ""},
		// Mock seeds.
		{"+862158881234", "+862158881234"},
		{"+8615600001234", "+8615600001234"},
		// Odd inputs stay as they are.
		{"+", "+"},
		{"abc!!", "abc!!"},
		{"12", "12"},
		{"0001234", "0001234"},
		{"示例移动", "示例移动"},
	}
	for _, tt := range tests {
		got := Normalize(tt.in)
		if got != tt.want {
			t.Errorf("Normalize(%q) = %q, want %q", tt.in, got, tt.want)
		}
		if again := Normalize(got); again != got {
			t.Errorf("Normalize not idempotent on %q: %q → %q", tt.in, got, again)
		}
	}
}

func TestValidRecipient(t *testing.T) {
	tests := []struct {
		in   string
		want bool
	}{
		{"10086", true},
		{"+8613800138000", true},
		{"+6591234567", true},
		{"+861062345678", true},
		{"106575001234567", true},
		{"123", true},
		{"12345678901234567890", true},
		{"123456789012345678901", false},
		{"12", false},
		{"", false},
		{"Apple", false},
		{"abc!!", false},
		{"+123", false},
		{"+1234", true},
		{"+123456789012345", true},
		{"+1234567890123456", false},
		{"+0123456", false},
		{"+", false},
		{"+86 138", false},
	}
	for _, tt := range tests {
		if got := ValidRecipient(tt.in); got != tt.want {
			t.Errorf("ValidRecipient(%q) = %v, want %v", tt.in, got, tt.want)
		}
	}
	// What the mock integration test sends as bad recipients, after normalising.
	for _, bad := range []string{"Apple", "abc!!", "12"} {
		if ValidRecipient(Normalize(bad)) {
			t.Errorf("%q should be rejected", bad)
		}
	}
}

func TestEmergency(t *testing.T) {
	yes := []string{
		"110", "119", "120", "122", "112", "911", "999", "995", "12110", "12395", "12119",
		" 110 ", "+86110", "+86 110", "+86-120", "0086119", "0086 122", "1-1-0", "(119)", "1 1 0",
		"021110", "010-110", "0755120", "0755 119", "(021) 122", "0571-110",
		"+86 21 119", "+8621110", "+86 10 110", "+86 755 120", "0086 21 110", "+86 021 110",
		"１１０", "＋８６ １２０", "０２１－１１０",
		"0755 120",
	}
	for _, n := range yes {
		if !IsEmergency(n) {
			t.Errorf("IsEmergency(%q) = false, want true", n)
		}
	}
	no := []string{
		"", "10086", "95588", "+8613800138000", "1100", "0110", "11", "+1 911 555 0100", "+65 999",
		"Apple", "+8611O", "+1110", "+65 993",
		"0755 1101234", "07551101234", "13800110120", "+8613800110120", "021 5888 1100", "21110",
		"+86 21 5888 1110", "+1 212 110", "+44 20 119", "0110120", "+86 1110",
		"000", "08", "118", "993",
	}
	for _, n := range no {
		if IsEmergency(n) {
			t.Errorf("IsEmergency(%q) = true, want false", n)
		}
		if Emergency(n) != NotEmergency {
			t.Errorf("Emergency(%q) = %v, want none", n, Emergency(n))
		}
	}
	kinds := []struct {
		in   string
		want EmergencyKind
	}{
		{"110", Domestic}, {"12395", Domestic}, {"+86 120", Domestic}, {"021-110", Domestic},
		{"+86 755 119", Domestic}, {"１２２", Domestic},
		{"999", Foreign}, {"995", Foreign}, {"112", Foreign}, {"911", Foreign}, {"+86 112", Foreign},
	}
	for _, k := range kinds {
		if got := Emergency(k.in); got != k.want {
			t.Errorf("Emergency(%q) = %v, want %v", k.in, got, k.want)
		}
	}
	canon := []struct{ in, want string }{
		{"+86 120", "120"}, {"021-110", "110"}, {"0755 119", "119"}, {"+86 21 119", "119"}, {"12395", "12395"},
	}
	for _, c := range canon {
		if got := EmergencyCanonical(c.in); got != c.want {
			t.Errorf("EmergencyCanonical(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

func TestMask(t *testing.T) {
	tests := []struct{ in, want string }{
		{"+8613800138000", "+86…00"},
		{"95588", "…"},
		{"10086", "…"},
		{"106575001234567", "106…67"},
		{"", ""},
		{"示例移动通信", "示例移…通信"},
	}
	for _, tt := range tests {
		if got := Mask(tt.in); got != tt.want {
			t.Errorf("Mask(%q) = %q, want %q", tt.in, got, tt.want)
		}
	}
	if got := MaskToken("4be2aaaaaaaa19d3"); got != "4be2…19d3" {
		t.Errorf("MaskToken = %q", got)
	}
	if got := MaskToken("short"); got != "…" {
		t.Errorf("MaskToken(short) = %q", got)
	}
}

func FuzzNormalize(f *testing.F) {
	for _, s := range []string{"13800138000", "+86 (0)10 6234 5678", "Apple", "", "０", "\xff", "+0086"} {
		f.Add(s)
	}
	f.Fuzz(func(t *testing.T, s string) {
		n := Normalize(s)
		if Normalize(n) != n {
			t.Errorf("not idempotent: %q → %q → %q", s, n, Normalize(n))
		}
		_ = IsEmergency(s)
		_ = Mask(s)
	})
}
