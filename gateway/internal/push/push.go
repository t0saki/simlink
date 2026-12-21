// Package push sends Apple push notifications for the gateway
// (docs/api.md section 5):
//
//   - VoIP pushes that wake the app for an incoming call (5.1),
//   - alert notifications for a new SMS (5.2) and a missed call (5.3), whose
//     real content travels AES-256-GCM encrypted under the device's push key
//     (5.4) so that Apple only ever sees placeholder text.
//
// It is built in three layers:
//
//   - Client speaks APNs: HTTP/2 over one reused connection per host, the
//     provider-token JWT, the header table of 5.0, response classification and
//     the retry policy (alert pushes may be retried, VoIP pushes never are).
//   - The payload builders (VoIPPayload, SMSPayload, MissedCallPayload)
//     produce the exact JSON bodies, including the 4 KB budget.
//   - Sender ties both together per device behind a bounded worker pool, with
//     at-most-once VoIP delivery and dead-token cleanup delegated to small
//     interfaces (VoIPClaimer, TokenRemover) that the storage layer implements.
//
// Nothing here logs JWTs, keys, full device tokens, phone numbers or message
// bodies.
package push

import (
	"context"
	"strings"
)

// Environment selects the APNs host a device token belongs to. A token is
// only valid in the environment it was issued for.
type Environment string

const (
	Sandbox    Environment = "sandbox"
	Production Environment = "production"
)

// ParseEnvironment maps a device's reported push_env to an Environment.
// Anything other than "production" means sandbox: devices that never
// reported one are development builds (docs/api.md 5.0).
func ParseEnvironment(s string) Environment {
	if s == string(Production) {
		return Production
	}
	return Sandbox
}

// Kind is the kind of push, which also names the device token it goes to:
// VoIP pushes go to the PushKit token, alerts to the regular APNs token.
type Kind int

const (
	KindVoIP  Kind = iota + 1 // PushKit, sent to Device.VoIPToken
	KindAlert                 // user-visible notification, sent to Device.APNsToken
)

func (k Kind) String() string {
	switch k {
	case KindVoIP:
		return "voip"
	case KindAlert:
		return "alert"
	default:
		return "unknown"
	}
}

// Device is what the sender needs to know about one paired phone. The
// storage layer fills it from its device record (docs/api.md 2.2, 2.3).
type Device struct {
	ID        string // gateway device id; used in logs and callbacks only
	APNsToken string // lowercase hex from the app, "" if never reported
	VoIPToken string // lowercase hex from PushKit, "" if never reported
	PushEnv   string // "sandbox" | "production" | "" (= sandbox)
	BundleID  string // apns-topic; VoIP pushes use BundleID + ".voip"
	PushKey   []byte // the 32 raw bytes behind the base64 push_key from pairing
}

// TokenRemover forgets a device token that APNs declared dead (410, or 400
// BadDeviceToken), so nothing is sent to it until the app reports a new one.
type TokenRemover interface {
	// RemoveToken clears the device's token of the given kind, but only if
	// the stored value still equals token: the app may have reported a fresh
	// token while the push was in flight, and that one must survive.
	RemoveToken(ctx context.Context, deviceID string, kind Kind, token string) error
}

// VoIPClaimer enforces "at most one VoIP push per call per device, even
// across restarts" (docs/api.md 5.1). iOS punishes apps that receive a VoIP
// push without reporting a call, so a duplicate is worse than a miss: the
// missed-call alert (5.3) is the fallback for a push that never arrived.
type VoIPClaimer interface {
	// ClaimVoIP atomically records that a VoIP push for (callID, deviceID)
	// is about to be attempted and reports whether this caller made the
	// record. The record must be durable before it returns true. If it
	// returns false or an error, nothing is sent.
	ClaimVoIP(ctx context.Context, callID, deviceID string) (bool, error)
}

// MaskToken shortens a device token for logs to its first and last four
// characters (docs/api.md 2.3: "4be2…19d3").
func MaskToken(t string) string {
	if len(t) <= 8 {
		return "…"
	}
	return t[:4] + "…" + t[len(t)-4:]
}

// maskNumber keeps a phone number recognisable in development logs without
// writing it out in full.
func maskNumber(s string) string {
	if len(s) <= 5 {
		if s == "" {
			return ""
		}
		return "…"
	}
	return s[:3] + "…" + s[len(s)-2:]
}

// validToken reports whether t looks like a hex device token. Tokens end up
// in the request path, so anything else is refused rather than escaped.
// Apple does not promise a length, hence the loose bounds.
func validToken(t string) bool {
	if len(t) < 16 || len(t) > 200 {
		return false
	}
	for i := 0; i < len(t); i++ {
		c := t[i]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// validBundleID reports whether b can be used as an apns-topic header value.
func validBundleID(b string) bool {
	if b == "" || len(b) > 150 {
		return false
	}
	for i := 0; i < len(b); i++ {
		c := b[i]
		alnum := c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z'
		if !alnum && (i == 0 || c != '.' && c != '-') {
			return false
		}
	}
	return !strings.HasSuffix(b, ".")
}

// validCollapseID reports whether id can go into apns-collapse-id: APNs caps
// it at 64 bytes, and as a header value it must be printable ASCII.
func validCollapseID(id string) bool {
	if id == "" || len(id) > 64 {
		return false
	}
	for i := 0; i < len(id); i++ {
		if id[i] < 0x21 || id[i] > 0x7e {
			return false
		}
	}
	return true
}
