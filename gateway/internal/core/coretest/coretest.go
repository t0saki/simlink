// Package coretest has test doubles for the gateway core: a scriptable
// modem.Modem, a settable clock and a recording Notifier. It is imported
// only by tests.
package coretest

import (
	"bytes"
	"context"
	"fmt"
	"sort"
	"sync"
	"time"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/store"
)

// Modem is a minimal in-memory modem.Modem. Events are pushed by the test
// with Emit; SMS storage is a map the test fills with Store and the code
// under test empties with DeleteSMS.
type Modem struct {
	events chan modem.Event

	mu         sync.Mutex
	status     modem.Status
	slots      map[slotKey][]byte
	deletes    []string // successful deletions, in order
	deleteFail int      // fail this many upcoming DeleteSMS calls
	sent       []SentSMS
	sendFn     func(ctx context.Context, to, text string) error
	sendCalls  chan SentSMS
}

// SentSMS is one SendSMS call.
type SentSMS struct{ To, Text string }

// NewModem returns an online, idle, registered modem.
func NewModem() *Modem {
	return &Modem{
		events:    make(chan modem.Event, 64),
		status:    modem.Status{Online: true, Operator: "EXAMPLE MOBILE", RAT: "LTE", SignalBars: 4, IMSRegistered: true, SMSUsed: 0, SMSTotal: 255},
		slots:     map[slotKey][]byte{},
		sendCalls: make(chan SentSMS, 64),
	}
}

type slotKey struct {
	store string
	index int
}

func (k slotKey) String() string { return fmt.Sprintf("%s:%d", k.store, k.index) }

// Events implements modem.Modem.
func (m *Modem) Events() <-chan modem.Event { return m.events }

// Emit delivers an event to the reader.
func (m *Modem) Emit(ev modem.Event) { m.events <- ev }

// Status implements modem.Modem.
func (m *Modem) Status() modem.Status {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.status
}

// SetStatus changes the status and emits a StatusEvent.
func (m *Modem) SetStatus(st modem.Status) {
	m.mu.Lock()
	m.status = st
	m.mu.Unlock()
	m.Emit(modem.StatusEvent{Status: st})
}

// StoreSMS puts a part in a slot.
func (m *Modem) StoreSMS(store string, index int, pdu []byte) modem.SMSPart {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.slots[slotKey{store, index}] = pdu
	return modem.SMSPart{Store: store, Index: index, PDU: pdu}
}

// Announce emits an SMSEvent for every occupied slot, in slot order, as
// the driver does on each scan.
func (m *Modem) Announce() {
	m.mu.Lock()
	var parts []modem.SMSPart
	for k, pdu := range m.slots {
		parts = append(parts, modem.SMSPart{Store: k.store, Index: k.index, PDU: pdu})
	}
	m.mu.Unlock()
	sort.Slice(parts, func(i, j int) bool {
		if parts[i].Store != parts[j].Store {
			return parts[i].Store < parts[j].Store
		}
		return parts[i].Index < parts[j].Index
	})
	if len(parts) > 0 {
		m.Emit(modem.SMSEvent{Parts: parts})
	}
}

// Slots is the number of occupied slots.
func (m *Modem) Slots() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.slots)
}

// Deletes returns the successful deletions so far.
func (m *Modem) Deletes() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]string(nil), m.deletes...)
}

// FailDeletes makes the next n DeleteSMS calls fail.
func (m *Modem) FailDeletes(n int) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.deleteFail = n
}

// OnSend replaces the SendSMS behaviour (default: succeed at once).
func (m *Modem) OnSend(f func(ctx context.Context, to, text string) error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.sendFn = f
}

// SendCalls receives every SendSMS call as it starts.
func (m *Modem) SendCalls() <-chan SentSMS { return m.sendCalls }

// Sent returns the messages SendSMS accepted.
func (m *Modem) Sent() []SentSMS {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]SentSMS(nil), m.sent...)
}

// SendSMS implements modem.Modem.
func (m *Modem) SendSMS(ctx context.Context, to, text string) error {
	m.mu.Lock()
	f := m.sendFn
	m.mu.Unlock()
	select {
	case m.sendCalls <- SentSMS{to, text}:
	default:
	}
	var err error
	if f != nil {
		err = f(ctx, to, text)
	}
	if err == nil {
		m.mu.Lock()
		m.sent = append(m.sent, SentSMS{to, text})
		m.mu.Unlock()
	}
	return err
}

// DeleteSMS implements modem.Modem: a slot that holds a different PDU is
// left alone and not recorded.
func (m *Modem) DeleteSMS(ctx context.Context, p modem.SMSPart) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.deleteFail > 0 {
		m.deleteFail--
		return fmt.Errorf("fake: CMS ERROR 500")
	}
	k := slotKey{p.Store, p.Index}
	if held, ok := m.slots[k]; ok && !bytes.Equal(held, p.PDU) {
		return nil
	}
	delete(m.slots, k)
	m.deletes = append(m.deletes, k.String())
	return nil
}

// Dial implements modem.Modem.
func (m *Modem) Dial(context.Context, string) error { return nil }

// Answer implements modem.Modem.
func (m *Modem) Answer(context.Context) error { return nil }

// Hangup implements modem.Modem.
func (m *Modem) Hangup(context.Context) error { return nil }

// SendDTMF implements modem.Modem.
func (m *Modem) SendDTMF(context.Context, string) error { return nil }

// ReadAudio implements modem.Modem.
func (m *Modem) ReadAudio(context.Context) (modem.Frame, error) {
	return modem.Frame{}, modem.ErrNoCall
}

// WriteAudio implements modem.Modem.
func (m *Modem) WriteAudio(modem.Frame) {}

// Close implements modem.Modem.
func (m *Modem) Close() error { return nil }

// Clock is a settable clock.
type Clock struct {
	mu sync.Mutex
	t  time.Time
}

// NewClock starts at t.
func NewClock(t time.Time) *Clock { return &Clock{t: t} }

// Now implements modem.Clock.
func (c *Clock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

// Advance moves the clock forward.
func (c *Clock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

// Notification is one recorded Notifier call.
type Notification struct {
	Kind    string // "call", "sms", "missed"
	Call    store.Call
	Message store.Message
	Targets []core.PushTarget
}

// Notifier records calls and makes them available on a channel.
type Notifier struct{ C chan Notification }

// NewNotifier returns a recorder with room for n notifications.
func NewNotifier(n int) *Notifier { return &Notifier{C: make(chan Notification, n)} }

// NotifyIncomingCall implements core.Notifier.
func (n *Notifier) NotifyIncomingCall(_ context.Context, c store.Call, t []core.PushTarget) {
	n.C <- Notification{Kind: "call", Call: c, Targets: t}
}

// NotifySMS implements core.Notifier.
func (n *Notifier) NotifySMS(_ context.Context, m store.Message, t []core.PushTarget) {
	n.C <- Notification{Kind: "sms", Message: m, Targets: t}
}

// NotifyMissedCall implements core.Notifier.
func (n *Notifier) NotifyMissedCall(_ context.Context, c store.Call, t []core.PushTarget) {
	n.C <- Notification{Kind: "missed", Call: c, Targets: t}
}

// Next waits up to d for a notification.
func (n *Notifier) Next(d time.Duration) (Notification, bool) {
	select {
	case x := <-n.C:
		return x, true
	case <-time.After(d):
		return Notification{}, false
	}
}

var _ modem.Modem = (*Modem)(nil)
var _ core.Notifier = (*Notifier)(nil)
