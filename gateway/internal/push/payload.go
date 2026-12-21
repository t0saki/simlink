package push

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"unicode/utf8"
)

// PushKeySize is the length of a device's push key (docs/api.md 2.2).
const PushKeySize = 32

const nonceSize = 12

// Placeholder localisation keys (docs/api.md 5.2). The phone resolves them in
// the app's Localizable strings; renaming them needs a coordinated app release.
const (
	locSMSTitle        = "PUSH_SMS_TITLE"
	locSMSBody         = "PUSH_SMS_BODY"
	locMissedCallTitle = "PUSH_MISSED_CALL_TITLE"
	locMissedCallBody  = "PUSH_MISSED_CALL_BODY"
)

// missedCallTitle is the "title" field of the missed-call plaintext. It is
// protocol data only; the app shows its own localised title (5.3).
const missedCallTitle = "未接来电"

// ErrPayloadTooLarge means a payload cannot be brought under the APNs limit
// even with the message body cut to nothing.
var ErrPayloadTooLarge = errors.New("push: payload exceeds the APNs size limit")

// IncomingCall is the data of a VoIP push (docs/api.md 5.1).
type IncomingCall struct {
	CallID string // lowercase UUID
	From   string // normalised caller number, "" when withheld
	TS     int64  // call start, Unix milliseconds
}

// SMS is the data of a new-message notification (docs/api.md 5.2).
type SMS struct {
	ID   string // message id, e.g. "m_27ad30b935f857ee"
	Peer string // normalised sender
	Body string
	TS   int64 // Unix milliseconds
}

// MissedCall is the data of a missed-call notification (docs/api.md 5.3).
type MissedCall struct {
	CallID  string
	Peer    string // normalised caller, "" when withheld
	StartTS int64  // Unix milliseconds
}

// DecodePushKey decodes the standard-base64 push_key handed out at pairing.
func DecodePushKey(s string) ([]byte, error) {
	key, err := base64.StdEncoding.DecodeString(s)
	if err != nil || len(key) != PushKeySize {
		return nil, errors.New("push: push_key must be standard base64 of 32 bytes")
	}
	return key, nil
}

// ThreadID is the notification grouping key: the first 16 hex characters of
// HMAC-SHA256(push_key, peer). It groups one peer's notifications without
// showing Apple the number, and the app computes the same value after
// decrypting (docs/api.md 5.2).
func ThreadID(pushKey []byte, peer string) string {
	mac := hmac.New(sha256.New, pushKey)
	mac.Write([]byte(peer))
	return hex.EncodeToString(mac.Sum(nil))[:16]
}

// VoIPPayload builds the PushKit body of docs/api.md 5.1. The caller number
// is sent in the clear: CallKit has to show it before the app can fetch
// anything.
func VoIPPayload(call IncomingCall) ([]byte, error) {
	if !validCollapseID(call.CallID) {
		return nil, errors.New("push: call id must be 1–64 printable ASCII bytes")
	}
	out, err := marshalCompact(struct {
		V      int    `json:"v"`
		Type   string `json:"type"`
		CallID string `json:"call_id"`
		From   string `json:"from"`
		TS     int64  `json:"ts"`
	}{1, "call", call.CallID, call.From, call.TS})
	if err != nil {
		return nil, err
	}
	if len(out) > MaxVoIPPayloadBytes {
		return nil, ErrPayloadTooLarge
	}
	return out, nil
}

// SMSPayload builds the alert of docs/api.md 5.2 for one device: placeholder
// text only, the real sender and body encrypted under the device's push key,
// thread-id derived from the peer. A body that would push the payload past
// 4 KB is cut at a rune boundary and the plaintext marked "truncated". rnd
// supplies the nonce; nil means crypto/rand.
func SMSPayload(msg SMS, pushKey []byte, badge int, rnd io.Reader) ([]byte, error) {
	if msg.ID == "" {
		return nil, errors.New("push: message id is required")
	}
	if len(pushKey) != PushKeySize {
		return nil, errors.New("push: push key must be 32 bytes")
	}
	type aps struct {
		Alert          alertKeys `json:"alert"`
		MutableContent int       `json:"mutable-content"`
		Sound          string    `json:"sound"`
		Badge          int       `json:"badge"`
		ThreadID       string    `json:"thread-id"`
	}
	a := aps{alertKeys{locSMSTitle, locSMSBody}, 1, "default", max(badge, 0), ThreadID(pushKey, msg.Peer)}
	plain := plaintext{Title: msg.Peer, Body: msg.Body, Peer: msg.Peer, ID: msg.ID, TS: msg.TS}
	return sealWithin(pushKey, plain, rnd, func(enc string) ([]byte, error) {
		return marshalCompact(struct {
			APS  aps    `json:"aps"`
			V    int    `json:"v"`
			Type string `json:"type"`
			ID   string `json:"id"`
			Enc  string `json:"enc"`
		}{a, 1, "sms", msg.ID, enc})
	})
}

// MissedCallPayload builds the alert of docs/api.md 5.3. As documented there
// it has no thread-id; the app sets the group after decrypting.
func MissedCallPayload(call MissedCall, pushKey []byte, badge int, rnd io.Reader) ([]byte, error) {
	if call.CallID == "" {
		return nil, errors.New("push: call id is required")
	}
	if len(pushKey) != PushKeySize {
		return nil, errors.New("push: push key must be 32 bytes")
	}
	type aps struct {
		Alert          alertKeys `json:"alert"`
		MutableContent int       `json:"mutable-content"`
		Sound          string    `json:"sound"`
		Badge          int       `json:"badge"`
	}
	a := aps{alertKeys{locMissedCallTitle, locMissedCallBody}, 1, "default", max(badge, 0)}
	plain := plaintext{Title: missedCallTitle, Body: call.Peer, Peer: call.Peer, ID: call.CallID, TS: call.StartTS}
	return sealWithin(pushKey, plain, rnd, func(enc string) ([]byte, error) {
		return marshalCompact(struct {
			APS    aps    `json:"aps"`
			V      int    `json:"v"`
			Type   string `json:"type"`
			CallID string `json:"call_id"`
			Enc    string `json:"enc"`
		}{a, 1, "call_missed", call.CallID, enc})
	})
}

type alertKeys struct {
	TitleLocKey string `json:"title-loc-key"`
	LocKey      string `json:"loc-key"`
}

// plaintext is the encrypted part of an alert (docs/api.md 5.2 / 5.3).
type plaintext struct {
	Title     string
	Body      string
	Peer      string
	ID        string
	TS        int64
	Truncated bool
}

// marshal serialises p byte-for-byte like Python's
// json.dumps(p, ensure_ascii=False): fixed key order, ", " and ": "
// separators, non-ASCII left raw. The app accepts any JSON; matching the
// reference implementation exactly lets the shared test vector of 5.4 check
// this production path instead of a test-only one.
func (p plaintext) marshal() []byte {
	b := make([]byte, 0, 64+len(p.Title)+len(p.Body)+len(p.Peer)+len(p.ID))
	b = append(b, `{"title": `...)
	b = appendPyString(b, p.Title)
	b = append(b, `, "body": `...)
	b = appendPyString(b, p.Body)
	b = append(b, `, "peer": `...)
	b = appendPyString(b, p.Peer)
	b = append(b, `, "id": `...)
	b = appendPyString(b, p.ID)
	b = append(b, `, "ts": `...)
	b = strconv.AppendInt(b, p.TS, 10)
	if p.Truncated {
		b = append(b, `, "truncated": true`...)
	}
	return append(b, '}')
}

// appendPyString appends s as a JSON string the way Python's json module
// does with ensure_ascii=False. Invalid UTF-8 becomes U+FFFD, so the output
// is always valid JSON.
func appendPyString(b []byte, s string) []byte {
	s = strings.ToValidUTF8(s, "\uFFFD")
	const hexDigits = "0123456789abcdef"
	b = append(b, '"')
	for i := 0; i < len(s); i++ {
		switch c := s[i]; c {
		case '"':
			b = append(b, '\\', '"')
		case '\\':
			b = append(b, '\\', '\\')
		case '\n':
			b = append(b, '\\', 'n')
		case '\r':
			b = append(b, '\\', 'r')
		case '\t':
			b = append(b, '\\', 't')
		case '\b':
			b = append(b, '\\', 'b')
		case '\f':
			b = append(b, '\\', 'f')
		default:
			if c < 0x20 {
				b = append(b, '\\', 'u', '0', '0', hexDigits[c>>4], hexDigits[c&0xf])
			} else {
				b = append(b, c)
			}
		}
	}
	return append(b, '"')
}

// sealedLen is the length of enc for a plaintext of n bytes: the ciphertext
// is as long as the plaintext, so it is known before encrypting.
func sealedLen(n int) int {
	return base64.StdEncoding.EncodedLen(nonceSize + n + 16)
}

// sealWithin encrypts plain into the payload produced by render, cutting the
// body first if the payload would exceed MaxPayloadBytes. Sizes are computed
// with a placeholder of the exact ciphertext length, so the search needs no
// encryption, and the final payload is measured again after encrypting.
func sealWithin(key []byte, plain plaintext, rnd io.Reader, render func(enc string) ([]byte, error)) ([]byte, error) {
	plain.Body = strings.ToValidUTF8(plain.Body, "\uFFFD")
	size := func(p plaintext) (int, error) {
		out, err := render(strings.Repeat("A", sealedLen(len(p.marshal()))))
		return len(out), err
	}
	n, err := size(plain)
	if err != nil {
		return nil, err
	}
	if n > MaxPayloadBytes {
		plain, err = truncateBody(plain, size)
		if err != nil {
			return nil, err
		}
	}
	enc, err := seal(key, plain.marshal(), rnd)
	if err != nil {
		return nil, err
	}
	out, err := render(enc)
	if err != nil {
		return nil, err
	}
	if len(out) > MaxPayloadBytes {
		return nil, ErrPayloadTooLarge
	}
	return out, nil
}

// truncateBody returns plain with the longest rune prefix of the body that
// fits, marked truncated. JSON escaping makes the size non-linear in the
// prefix length but still monotonic, so a binary search finds it.
func truncateBody(plain plaintext, size func(plaintext) (int, error)) (plaintext, error) {
	// offs[k] is the byte length of the first k runes.
	offs := make([]int, 0, utf8.RuneCountInString(plain.Body)+1)
	for i := range plain.Body {
		offs = append(offs, i)
	}
	offs = append(offs, len(plain.Body))
	fits := func(k int) (bool, error) {
		p := plain
		p.Body, p.Truncated = plain.Body[:offs[k]], true
		n, err := size(p)
		return n <= MaxPayloadBytes, err
	}
	if ok, err := fits(0); err != nil || !ok {
		if err == nil {
			err = ErrPayloadTooLarge
		}
		return plaintext{}, err
	}
	lo, hi := 0, len(offs)-1 // fits(lo) holds; the full body (hi) does not
	for hi-lo > 1 {
		mid := lo + (hi-lo)/2
		ok, err := fits(mid)
		if err != nil {
			return plaintext{}, err
		}
		if ok {
			lo = mid
		} else {
			hi = mid
		}
	}
	plain.Body, plain.Truncated = plain.Body[:offs[lo]], true
	return plain, nil
}

// seal implements docs/api.md 5.4: AES-256-GCM under the push key, a fresh
// 12-byte nonce, no AAD, base64(nonce ‖ ciphertext ‖ tag) with padding.
func seal(key, plain []byte, rnd io.Reader) (string, error) {
	if len(key) != PushKeySize {
		return "", errors.New("push: push key must be 32 bytes")
	}
	if rnd == nil {
		rnd = rand.Reader
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return "", err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return "", err
	}
	out := make([]byte, nonceSize, nonceSize+len(plain)+gcm.Overhead())
	if _, err := io.ReadFull(rnd, out); err != nil {
		return "", fmt.Errorf("push: nonce: %w", err)
	}
	out = gcm.Seal(out, out[:nonceSize], plain, nil)
	return base64.StdEncoding.EncodeToString(out), nil
}

// marshalCompact is json.Marshal without HTML escaping, so sizes are what
// APNs counts and nothing is needlessly expanded.
func marshalCompact(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}
