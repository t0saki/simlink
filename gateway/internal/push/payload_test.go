package push

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"unicode/utf8"
)

// The fixed vector of docs/api.md 5.4, shared with the mock and the app.
const (
	vectorNonceHex  = "cafebabefacedbaddecaf888"
	vectorPlaintext = `{"title": "95588", "body": "【工商银行】验证码 482913，5分钟内有效。", "peer": "95588", "id": "m_27ad30b935f857ee", "ts": 1797741312987}`
	vectorEnc       = "yv66vvrO263eyviI8YHUT94WKjl8K3/kTiixBy8M4HO9dg4NbOUkU10J9Roa9STTRz3a1M76pIuyEsnP1bwG0EQqCfAXqkMFj9dY/u23u/rJrc9AtVyj+DSXFq6QU4b9eAnhLdrIEQI2o7zI+EL+xbWfhNsoB2ougogrrIWYKGz++ainGSF8XARy1vAIDjc1h0JKn+MQLnqpcL6ChvgUJbQsjBQ9ZvdpQDWbpxUMRGTXjekL"
)

func vectorNonce(t *testing.T) *bytes.Reader {
	t.Helper()
	n, err := hex.DecodeString(vectorNonceHex)
	if err != nil {
		t.Fatal(err)
	}
	return bytes.NewReader(n)
}

var vectorMessage = SMS{ID: "m_27ad30b935f857ee", Peer: "95588", Body: "【工商银行】验证码 482913，5分钟内有效。", TS: 1797741312987}

func TestVectorPlaintextSerialisation(t *testing.T) {
	m := vectorMessage
	got := plaintext{Title: m.Peer, Body: m.Body, Peer: m.Peer, ID: m.ID, TS: m.TS}.marshal()
	if string(got) != vectorPlaintext {
		t.Fatalf("plaintext\n got %s\nwant %s", got, vectorPlaintext)
	}
}

func TestVectorEncryption(t *testing.T) {
	enc, err := seal(vectorKey(), []byte(vectorPlaintext), vectorNonce(t))
	if err != nil {
		t.Fatal(err)
	}
	if enc != vectorEnc {
		t.Fatalf("enc\n got %s\nwant %s", enc, vectorEnc)
	}
	if got := openEnc(t, vectorKey(), enc); string(got) != vectorPlaintext {
		t.Fatalf("round trip: %s", got)
	}
}

// TestVectorThroughSMSPayload runs the vector through the production builder.
func TestVectorThroughSMSPayload(t *testing.T) {
	out, err := SMSPayload(vectorMessage, vectorKey(), 3, vectorNonce(t))
	if err != nil {
		t.Fatal(err)
	}
	want := `{"aps":{"alert":{"title-loc-key":"PUSH_SMS_TITLE","loc-key":"PUSH_SMS_BODY"},` +
		`"mutable-content":1,"sound":"default","badge":3,"thread-id":"6a54351ad3b892a6"},` +
		`"v":1,"type":"sms","id":"m_27ad30b935f857ee","enc":"` + vectorEnc + `"}`
	if string(out) != want {
		t.Fatalf("payload\n got %s\nwant %s", out, want)
	}
}

func TestPythonStringEscaping(t *testing.T) {
	tests := []struct {
		name, in, want string
	}{
		{"plain", "abc", `"abc"`},
		{"cjk raw", "验证码", `"验证码"`},
		{"emoji raw", "😀", `"😀"`},
		{"quote and backslash", `a"b\c`, `"a\"b\\c"`},
		{"named controls", "\n\r\t\b\f", `"\n\r\t\b\f"`},
		{"other controls lower hex", "\x00\x1f\x0b", `"\u0000\u001f\u000b"`},
		{"del and slash raw", "\x7f/", "\"\x7f/\""},
		{"html chars raw", "<&>", `"<&>"`},
		{"line separator raw", "\u2028", "\"\u2028\""},
		{"invalid utf8", "a\xffb", "\"a\uFFFDb\""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := string(appendPyString(nil, tt.in))
			if got != tt.want {
				t.Fatalf("got %q want %q", got, tt.want)
			}
			var back string
			if err := json.Unmarshal([]byte(got), &back); err != nil {
				t.Fatalf("not valid JSON: %v", err)
			}
		})
	}
}

func TestThreadID(t *testing.T) {
	// Reference values from Python's hmac/hashlib.
	tests := map[string]string{
		"95588":          "6a54351ad3b892a6",
		"+8613800138000": "eee9810e7b839a5c",
		"":               "d38b42096d80f45f",
	}
	for peer, want := range tests {
		if got := ThreadID(vectorKey(), peer); got != want {
			t.Errorf("ThreadID(%q) = %s, want %s", peer, got, want)
		}
	}
}

func TestVoIPPayload(t *testing.T) {
	tests := []struct {
		name    string
		call    IncomingCall
		want    string
		wantErr bool
	}{
		{"documented", IncomingCall{"c26eaee3-2404-4c2c-be39-a44bc0f511a8", "+8613800138000", 1797741308023},
			`{"v":1,"type":"call","call_id":"c26eaee3-2404-4c2c-be39-a44bc0f511a8","from":"+8613800138000","ts":1797741308023}`, false},
		{"withheld number", IncomingCall{"c26eaee3-2404-4c2c-be39-a44bc0f511a8", "", 1},
			`{"v":1,"type":"call","call_id":"c26eaee3-2404-4c2c-be39-a44bc0f511a8","from":"","ts":1}`, false},
		{"empty call id", IncomingCall{"", "+8613800138000", 1}, "", true},
		{"call id with newline", IncomingCall{"abc\r\nx", "", 1}, "", true},
		{"call id too long", IncomingCall{strings.Repeat("a", 65), "", 1}, "", true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := VoIPPayload(tt.call)
			if (err != nil) != tt.wantErr {
				t.Fatalf("err = %v, wantErr %v", err, tt.wantErr)
			}
			if !tt.wantErr && string(got) != tt.want {
				t.Fatalf("got %s want %s", got, tt.want)
			}
		})
	}
}

func TestMissedCallPayload(t *testing.T) {
	call := MissedCall{CallID: "dc8ea890-9f25-46c2-bb8c-ee4b9e75f833", Peer: "+862158881234", StartTS: 1797741300000}
	out, err := MissedCallPayload(call, vectorKey(), 4, nil)
	if err != nil {
		t.Fatal(err)
	}
	var p struct {
		APS map[string]any `json:"aps"`
		V   int            `json:"v"`
		Typ string         `json:"type"`
		CID string         `json:"call_id"`
		Enc string         `json:"enc"`
	}
	if err := json.Unmarshal(out, &p); err != nil {
		t.Fatal(err)
	}
	wantPrefix := `{"aps":{"alert":{"title-loc-key":"PUSH_MISSED_CALL_TITLE","loc-key":"PUSH_MISSED_CALL_BODY"},` +
		`"mutable-content":1,"sound":"default","badge":4},"v":1,"type":"call_missed","call_id":"dc8ea890-9f25-46c2-bb8c-ee4b9e75f833","enc":"`
	if !strings.HasPrefix(string(out), wantPrefix) {
		t.Fatalf("payload %s\nwant prefix %s", out, wantPrefix)
	}
	if _, ok := p.APS["thread-id"]; ok {
		t.Error("missed-call alert must not carry thread-id (docs/api.md 5.3)")
	}
	plain := openEnc(t, vectorKey(), p.Enc)
	want := `{"title": "未接来电", "body": "+862158881234", "peer": "+862158881234", "id": "dc8ea890-9f25-46c2-bb8c-ee4b9e75f833", "ts": 1797741300000}`
	if string(plain) != want {
		t.Fatalf("plaintext\n got %s\nwant %s", plain, want)
	}
}

func TestNoncesAreFresh(t *testing.T) {
	a, err := SMSPayload(vectorMessage, vectorKey(), 1, nil)
	if err != nil {
		t.Fatal(err)
	}
	b, err := SMSPayload(vectorMessage, vectorKey(), 1, nil)
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Equal(a, b) {
		t.Fatal("two payloads with identical enc: nonce reused")
	}
}

func TestSMSPayloadTruncation(t *testing.T) {
	tests := []struct {
		name string
		body string
	}{
		{"ascii", strings.Repeat("a", 5000)},
		{"cjk", strings.Repeat("验证码", 1000)},
		{"emoji", strings.Repeat("😀", 1500)},
		{"escapes expand", strings.Repeat("\"\\\x01", 2000)},
		{"mixed with invalid utf8", strings.Repeat("ab\xff验😀\n", 600)},
		{"exactly too big by little", strings.Repeat("x", 2900)},
	}
	key := vectorKey()
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			msg := SMS{ID: "m_0000000000000001", Peer: "+8613800138000", Body: tt.body, TS: 1797741312987}
			out, err := SMSPayload(msg, key, 2, nil)
			if err != nil {
				t.Fatal(err)
			}
			if len(out) > MaxPayloadBytes {
				t.Fatalf("payload is %d bytes", len(out))
			}
			var outer struct {
				Enc string `json:"enc"`
			}
			if err := json.Unmarshal(out, &outer); err != nil {
				t.Fatal(err)
			}
			raw := openEnc(t, key, outer.Enc)
			var p struct {
				Title, Body, Peer, ID string
				TS                    int64
				Truncated             *bool
			}
			if err := json.Unmarshal(raw, &p); err != nil {
				t.Fatalf("plaintext not JSON: %v", err)
			}
			if p.Truncated == nil || !*p.Truncated {
				t.Fatal("long body not marked truncated")
			}
			clean := strings.ToValidUTF8(tt.body, "\uFFFD")
			if !utf8.ValidString(p.Body) || !strings.HasPrefix(clean, p.Body) || len(p.Body) == len(clean) {
				t.Fatalf("body is not a proper rune prefix (len %d of %d)", len(p.Body), len(clean))
			}
			// Maximal: one more rune would not have fit. Only enc changes
			// length, so the size can be derived without re-encrypting.
			_, size := utf8.DecodeRuneInString(clean[len(p.Body):])
			longer := plaintext{Title: p.Title, Body: clean[:len(p.Body)+size], Peer: p.Peer, ID: p.ID, TS: p.TS, Truncated: true}
			grown := len(out) - len(outer.Enc) + sealedLen(len(longer.marshal()))
			if grown <= MaxPayloadBytes {
				t.Fatalf("one more rune would still fit (%d bytes): truncation not maximal", grown)
			}
		})
	}
}

func TestSMSPayloadShortBodyNotTruncated(t *testing.T) {
	out, err := SMSPayload(SMS{ID: "m_1", Peer: "10086", Body: "hi", TS: 1}, vectorKey(), 1, nil)
	if err != nil {
		t.Fatal(err)
	}
	var outer struct{ Enc string }
	if err := json.Unmarshal(out, &outer); err != nil {
		t.Fatal(err)
	}
	if got := openEnc(t, vectorKey(), outer.Enc); bytes.Contains(got, []byte("truncated")) {
		t.Fatalf("short body marked truncated: %s", got)
	}
}

func TestPayloadErrors(t *testing.T) {
	key := vectorKey()
	tests := []struct {
		name    string
		build   func() ([]byte, error)
		tooBig  bool
		anError bool
	}{
		{"sms short key", func() ([]byte, error) { return SMSPayload(vectorMessage, key[:16], 1, nil) }, false, true},
		{"sms no id", func() ([]byte, error) { return SMSPayload(SMS{Peer: "1", Body: "x"}, key, 1, nil) }, false, true},
		{"missed no id", func() ([]byte, error) { return MissedCallPayload(MissedCall{Peer: "1"}, key, 1, nil) }, false, true},
		{"missed nil key", func() ([]byte, error) { return MissedCallPayload(MissedCall{CallID: "c"}, nil, 1, nil) }, false, true},
		{"peer alone too large", func() ([]byte, error) {
			return SMSPayload(SMS{ID: "m_1", Peer: strings.Repeat("9", 4000), Body: "x"}, key, 1, nil)
		}, true, true},
		{"nonce source fails", func() ([]byte, error) { return SMSPayload(vectorMessage, key, 1, bytes.NewReader(nil)) }, false, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := tt.build()
			if (err != nil) != tt.anError {
				t.Fatalf("err = %v", err)
			}
			if tt.tooBig && !errors.Is(err, ErrPayloadTooLarge) {
				t.Fatalf("err = %v, want ErrPayloadTooLarge", err)
			}
		})
	}
}

func TestNegativeBadgeClamped(t *testing.T) {
	out, err := SMSPayload(vectorMessage, vectorKey(), -5, nil)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(out, []byte(`"badge":0`)) {
		t.Fatalf("badge not clamped: %s", out)
	}
}

func TestDecodePushKey(t *testing.T) {
	if k, err := DecodePushKey("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="); err != nil || !bytes.Equal(k, vectorKey()) {
		t.Fatalf("DecodePushKey = %x, %v", k, err)
	}
	for _, bad := range []string{"", "AAEC", "not base64!", "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"} {
		if _, err := DecodePushKey(bad); err == nil {
			t.Errorf("DecodePushKey(%q) accepted", bad)
		}
	}
}
