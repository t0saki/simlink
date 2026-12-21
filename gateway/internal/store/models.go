package store

import (
	"encoding/json"
)

// Message directions and statuses (docs/api.md 3.4, 3.5).
const (
	DirIn  = "in"
	DirOut = "out"

	StatusQueued    = "queued"
	StatusSending   = "sending"
	StatusSent      = "sent"
	StatusDelivered = "delivered"
	StatusFailed    = "failed"
	StatusReceived  = "received"
)

// Call results (docs/api.md 3.6). The empty result means "in progress".
const (
	ResultAnswered  = "answered"
	ResultMissed    = "missed"
	ResultRejected  = "rejected"
	ResultCancelled = "cancelled"
	ResultBusy      = "busy"
	ResultFailed    = "failed"
)

// Message is one SMS as the app sees it. Empty Error and ClientID are
// encoded as JSON null.
type Message struct {
	ID        string
	Peer      string
	Direction string
	Body      string
	TS        int64
	Status    string
	Error     string
	Read      bool
	ClientID  string
}

type messageJSON struct {
	ID        string  `json:"id"`
	Peer      string  `json:"peer"`
	Direction string  `json:"direction"`
	Body      string  `json:"body"`
	TS        int64   `json:"ts"`
	Status    string  `json:"status"`
	Error     *string `json:"error"`
	Read      bool    `json:"read"`
	ClientID  *string `json:"client_id"`
}

func nullable(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

// MarshalJSON encodes the wire form of docs/api.md 3.5.
func (m Message) MarshalJSON() ([]byte, error) {
	return json.Marshal(messageJSON{
		ID: m.ID, Peer: m.Peer, Direction: m.Direction, Body: m.Body, TS: m.TS,
		Status: m.Status, Error: nullable(m.Error), Read: m.Read, ClientID: nullable(m.ClientID),
	})
}

// UnmarshalJSON decodes the wire form.
func (m *Message) UnmarshalJSON(b []byte) error {
	var w messageJSON
	if err := json.Unmarshal(b, &w); err != nil {
		return err
	}
	*m = Message{ID: w.ID, Peer: w.Peer, Direction: w.Direction, Body: w.Body, TS: w.TS,
		Status: w.Status, Error: deref(w.Error), Read: w.Read, ClientID: deref(w.ClientID)}
	return nil
}

// Call is one call record (docs/api.md 3.6). Zero AnswerTS/EndTS and an
// empty Result are encoded as JSON null. Owner is the device that dialled
// or answered the call; it is not part of the wire form.
type Call struct {
	ID        string
	Peer      string
	Direction string
	StartTS   int64
	AnswerTS  int64
	EndTS     int64
	Result    string
	Seen      bool
	Owner     string
}

// Live reports whether the call is still in progress.
func (c Call) Live() bool { return c.Result == "" }

type callJSON struct {
	ID        string  `json:"id"`
	Peer      string  `json:"peer"`
	Direction string  `json:"direction"`
	StartTS   int64   `json:"start_ts"`
	AnswerTS  *int64  `json:"answer_ts"`
	EndTS     *int64  `json:"end_ts"`
	Result    *string `json:"result"`
	Seen      bool    `json:"seen"`
}

func nullableInt(v int64) *int64 {
	if v == 0 {
		return nil
	}
	return &v
}

// MarshalJSON encodes the wire form of docs/api.md 3.6.
func (c Call) MarshalJSON() ([]byte, error) {
	return json.Marshal(callJSON{
		ID: c.ID, Peer: c.Peer, Direction: c.Direction, StartTS: c.StartTS,
		AnswerTS: nullableInt(c.AnswerTS), EndTS: nullableInt(c.EndTS), Result: nullable(c.Result), Seen: c.Seen,
	})
}

// UnmarshalJSON decodes the wire form (Owner stays empty).
func (c *Call) UnmarshalJSON(b []byte) error {
	var w callJSON
	if err := json.Unmarshal(b, &w); err != nil {
		return err
	}
	*c = Call{ID: w.ID, Peer: w.Peer, Direction: w.Direction, StartTS: w.StartTS, Result: deref(w.Result), Seen: w.Seen}
	if w.AnswerTS != nil {
		c.AnswerTS = *w.AnswerTS
	}
	if w.EndTS != nil {
		c.EndTS = *w.EndTS
	}
	return nil
}

// Device is a paired phone.
type Device struct {
	ID         string
	Name       string
	TokenHash  []byte
	PushKey    []byte // 32 bytes, AES-256-GCM key for push bodies (5.4)
	StaticKey  []byte // Noise static public key; nil in plaintext mode
	APNsToken  string
	VoIPToken  string
	PushEnv    string
	BundleID   string
	AppVersion string
	OSVersion  string
	Locale     string
	CreatedMS  int64
	LastSeenMS int64
}

// DeviceInfo is a partial update of a device (PUT /v1/device): nil fields
// keep their stored value.
type DeviceInfo struct {
	Name       *string
	APNsToken  *string
	VoIPToken  *string
	PushEnv    *string
	BundleID   *string
	AppVersion *string
	OSVersion  *string
	Locale     *string
}

// PushTokenKind selects one of a device's two push tokens.
type PushTokenKind int

const (
	APNsToken PushTokenKind = iota // regular notifications
	VoIPToken                      // PushKit
)

// SMSPart is a stored raw part.
type SMSPart struct {
	ID          int64
	PDU         []byte
	Kind        string // "deliver", "status_report", "other", "invalid"
	Sender      string // as decoded from the PDU, not normalised
	ConcatRef   int    // 0 with ConcatTotal 0 for single-part messages
	ConcatTotal int
	ConcatSeq   int
	ReceivedMS  int64
	ModemStore  string
	ModemIndex  int
	DeletedMS   int64 // when the module's copy was deleted; 0 if not yet
	MessageID   string
	Assembled   bool
	DecodeError string
}

// Change is one entry of the change log.
type Change struct {
	Seq  int64           `json:"seq"`
	Type string          `json:"type"`
	Data json.RawMessage `json:"data"`
}
