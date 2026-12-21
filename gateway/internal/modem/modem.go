// Package modem is the gateway's view of the cellular module: status, SMS
// parts, one voice call at a time and its 8 kHz audio. Two implementations
// live in subpackages: ec20 (the real Quectel module over its AT and serial
// PCM ports) and sim (a scripted stand-in for tests and development).
//
// The interface is deliberately small. Everything stateful above it (SMS
// reassembly and storage, call records, pushes, bridging audio to a phone)
// belongs to other packages.
package modem

import (
	"context"
	"errors"
	"time"
)

// Errors a driver returns for the conditions callers branch on.
var (
	ErrOffline = errors.New("modem: offline")          // port gone, not registered, or IMS not registered for voice
	ErrBusy    = errors.New("modem: call in progress") // a second call was requested
	ErrNoCall  = errors.New("modem: no call")          // answer/hangup/dtmf without a call

	// SendSMS failures after the network may already have something. A
	// caller must not send such a message again on its own.
	ErrSMSUnconfirmed = errors.New("modem: sms may have been sent") // a part was handed over, its result never came
	ErrSMSPartlySent  = errors.New("modem: sms only partly sent")   // earlier parts were accepted, a later one was not
)

// Status is a snapshot of the module. Fields the module could not report are
// left at their "unknown" value: empty string, -1, or false.
type Status struct {
	Online        bool   // AT port open, SIM ready, registered on the network
	Operator      string // e.g. "EXAMPLE MOBILE"
	RAT           string // e.g. "LTE"
	SignalBars    int    // 0–5, -1 unknown
	IMSRegistered bool   // voice needs this
	InCall        bool
	Number        string // own number if the SIM carries it (usually empty)
	SMSUsed       int    // messages held in module storage, -1 unknown
	SMSTotal      int    // capacity, -1 unknown
}

// CallState is where the single voice call stands.
type CallState int

const (
	CallIdle     CallState = iota
	CallRinging            // incoming, not answered
	CallDialing            // outgoing, sent to the network
	CallAlerting           // outgoing, far end is ringing
	CallActive             // answered either way
	CallEnded
)

func (s CallState) String() string {
	return [...]string{"idle", "ringing", "dialing", "alerting", "active", "ended"}[s]
}

// EndReason says why a call ended, as far as the module can tell.
type EndReason int

const (
	EndNone      EndReason = iota
	EndLocal               // we hung up
	EndRemote              // the far end hung up, or stopped ringing us
	EndBusy                // outgoing: far end busy
	EndNoAnswer            // outgoing: not answered
	EndFailed              // anything else: unreachable, invalid number, network error
	EndModemLost           // the module disappeared mid-call
)

func (r EndReason) String() string {
	return [...]string{"", "local", "remote", "busy", "no_answer", "failed", "modem_lost"}[r]
}

// Call describes the current call. Number is exactly what the module
// reported or what was dialled; normalising it is the caller's job. An empty
// Number on an incoming call means the caller withheld it.
type Call struct {
	State     CallState
	Incoming  bool
	Number    string
	WasActive bool      // true once the call has been answered
	Reason    EndReason // set when State is CallEnded
	Detail    string    // module's own cause text (e.g. the AT+CEER line), for logs only
}

// SMSPart is one stored short message exactly as the module holds it. A long
// message arrives as several parts, in any order. The driver does not delete a
// part until DeleteSMS is called with it, so the caller can persist first.
type SMSPart struct {
	Store string // module storage name, e.g. "ME" or "SM"
	Index int    // slot in that storage
	PDU   []byte // the raw PDU as stored, including the SMSC prefix
}

// Event is delivered on Events(). Concrete types: StatusEvent, CallEvent,
// SMSEvent.
type Event interface{ isEvent() }

// StatusEvent is sent when anything in Status changes.
type StatusEvent struct{ Status Status }

// CallEvent is sent on every change of the current call, including the final
// CallEnded.
type CallEvent struct{ Call Call }

// SMSEvent announces parts waiting in module storage. The same part is
// announced again on every scan until it is deleted, so handling must be
// idempotent.
type SMSEvent struct{ Parts []SMSPart }

func (StatusEvent) isEvent() {}
func (CallEvent) isEvent()   {}
func (SMSEvent) isEvent()    {}

// Frame is 20 ms of audio: 160 samples, 8 kHz, signed 16-bit, mono.
type Frame [160]int16

// Modem drives one module. All methods are safe for concurrent use.
//
// Call control takes priority inside a driver: an SMS storage scan must never
// delay Answer or Hangup by more than a moment.
type Modem interface {
	// Events returns the stream of events. It is never closed while the Modem
	// is open; a slow reader must not block the driver for long, so drivers
	// buffer and coalesce StatusEvents.
	Events() <-chan Event

	// Status returns the latest snapshot without touching the module.
	Status() Status

	// SendSMS submits one message, splitting it into parts as needed, and
	// returns once the network has accepted every part. It may take tens of
	// seconds. The context cancels waiting, not a part already handed over.
	// A failure once a part has been handed over is ErrSMSUnconfirmed; a
	// later part failing after earlier ones were accepted is
	// ErrSMSPartlySent. When ctx is cancelled or times out, the context's
	// error is returned as is: a part may already have been handed to the
	// module, or may still be handed to it after SendSMS has returned, so
	// the caller must treat the message as possibly sent. Any other error
	// means nothing was sent.
	SendSMS(ctx context.Context, to, text string) error

	// DeleteSMS removes the stored part p, but only while its slot (p.Store,
	// p.Index) still holds p.PDU. A listing can be stale by the time the
	// delete runs, and the module puts the next message into the lowest free
	// slot, so deleting by index alone could erase a part nobody has read.
	// A slot that is empty or now holds a different PDU is left alone and is
	// not an error: p is no longer there.
	DeleteSMS(ctx context.Context, p SMSPart) error

	// Dial starts an outgoing call and returns once the module has accepted
	// the request; progress arrives as CallEvents, the first (CallDialing)
	// before Dial returns. Audio is open from the moment it returns so early
	// media can be heard. A driver may hold the call for several seconds
	// first (the EC20 needs a pause after the previous call), so callers
	// must not block anything else on it. Hangup cancels a held call.
	Dial(ctx context.Context, number string) error

	// Answer accepts the ringing call. Like Dial, it may be held for a few
	// seconds when another call has only just ended.
	Answer(ctx context.Context) error

	// Hangup ends the call in whatever state it is. No call is not an error.
	Hangup(ctx context.Context) error

	// SendDTMF plays digits (0-9, *, #) into the active call.
	SendDTMF(ctx context.Context, digits string) error

	// ReadAudio returns the next downlink frame of the current call, blocking
	// until one is available (about every 20 ms). It returns ErrNoCall when
	// no call has audio open.
	ReadAudio(ctx context.Context) (Frame, error)

	// WriteAudio queues one uplink frame. The driver writes to the module on
	// its own 20 ms clock, sends silence when the queue is empty and sheds
	// frames when the queue stays above its target depth, so the caller may
	// write as frames arrive from the network. Frames written when no call
	// has audio open are dropped.
	WriteAudio(f Frame)

	// Close releases the ports.
	Close() error
}

// Clock lets tests drive time.
type Clock interface {
	Now() time.Time
}
