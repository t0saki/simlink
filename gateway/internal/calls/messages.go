package calls

import (
	"encoding/json"
	"strings"
)

// Control message types of docs/transport.md 6.2.
const (
	msgAttach = "attach"
	msgDial   = "dial"
	msgAnswer = "answer"
	msgHangup = "hangup"
	msgDTMF   = "dtmf"
	msgPing   = "ping"
	msgPong   = "pong"
	msgState  = "state"
	msgError  = "error"
)

// Channel states (the "state" field of a state message).
const (
	stateRinging  = "ringing"
	stateDialing  = "dialing"
	stateAlerting = "alerting"
	stateActive   = "active"
	stateEnded    = "ended"
)

// resultAnsweredElsewhere only appears on the channel: the call record says
// "answered" (docs/api.md 6.1 point 7).
const resultAnsweredElsewhere = "answered_elsewhere"

// codecPCMU is the only codec of v1; frames are 20 ms.
const (
	codecPCMU = "pcmu"
	ptimeMS   = 20
)

// Hangup reasons an app may give.
const (
	reasonNormal  = "normal"
	reasonDecline = "decline"
	reasonBusy    = "busy"
	reasonFailed  = "failed"
)

// inMsg is any app → home control message. Fields absent from a message
// type are simply empty; unknown fields are ignored (docs/api.md 1.1).
type inMsg struct {
	T      string          `json:"t"`
	CallID string          `json:"call_id"`
	To     *string         `json:"to"`
	Codecs []string        `json:"codecs"`
	Reason string          `json:"reason"`
	Digits string          `json:"digits"`
	N      json.RawMessage `json:"n"`
}

// stateMsg is home → app "state".
type stateMsg struct {
	T      string `json:"t"`
	CallID string `json:"call_id"`
	State  string `json:"state"`
	Codec  string `json:"codec"`
	PTime  int    `json:"ptime"`
	Result string `json:"result,omitempty"`
	Cause  string `json:"cause,omitempty"`
}

func newState(callID, state, result, cause string) stateMsg {
	m := stateMsg{T: msgState, CallID: callID, State: state, Codec: codecPCMU, PTime: ptimeMS}
	if state == stateEnded {
		m.Result, m.Cause = result, cause
	}
	return m
}

// errorMsg is home → app "error"; the channel is closed after it.
type errorMsg struct {
	T    string `json:"t"`
	Code string `json:"code"`
}

// pongMsg echoes a ping's n exactly as received (any JSON value).
type pongMsg struct {
	T string          `json:"t"`
	N json.RawMessage `json:"n,omitempty"`
}

// Error codes a dial or attach may be refused with (transport.md 6.2).
const (
	codeBusy       = "busy"
	codeOffline    = "modem_offline"
	codeEmergency  = "emergency_blocked"
	codeBadRequest = "bad_request"
	codeNotFound   = "not_found"
	codeCallEnded  = "call_ended"
)

// normalizeCallID lowercases a call id and checks it is a UUID in the
// canonical 8-4-4-4-12 form (docs/api.md 1.2).
func normalizeCallID(id string) (string, bool) {
	id = strings.ToLower(strings.TrimSpace(id))
	if len(id) != 36 {
		return "", false
	}
	for i := 0; i < len(id); i++ {
		c := id[i]
		switch i {
		case 8, 13, 18, 23:
			if c != '-' {
				return "", false
			}
		default:
			if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
				return "", false
			}
		}
	}
	return id, true
}

// codecsOK accepts an absent list (an app that predates the field) or one
// that offers pcmu.
func codecsOK(codecs []string) bool {
	if codecs == nil {
		return true
	}
	for _, c := range codecs {
		if strings.EqualFold(c, codecPCMU) {
			return true
		}
	}
	return false
}

// validDTMF accepts 0-9, * and #, at least one.
func validDTMF(d string) bool {
	if d == "" || len(d) > 64 {
		return false
	}
	for i := 0; i < len(d); i++ {
		if !strings.ContainsRune("0123456789*#", rune(d[i])) {
			return false
		}
	}
	return true
}
