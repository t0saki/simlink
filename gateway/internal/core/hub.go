package core

import (
	"encoding/json"
	"sync"
	"time"
)

// Stream event names (docs/api.md section 4).
const (
	EventSync   = "sync"
	EventStatus = "status"
	EventCall   = "call"
)

// Event is one server-sent event: a name and its JSON data.
type Event struct {
	Name string
	Data json.RawMessage
}

// NewEvent builds an Event, encoding data as JSON.
func NewEvent(name string, data any) (Event, error) {
	b, err := json.Marshal(data)
	if err != nil {
		return Event{}, err
	}
	return Event{Name: name, Data: b}, nil
}

// Hub fans stream events out to the connected event streams. Delivery is
// best effort and never blocks the publisher: a subscriber whose buffer is
// full is disconnected, and the app, which syncs on every reconnect, loses
// nothing but a little latency.
type Hub struct {
	coalesce time.Duration
	buf      int

	mu      sync.Mutex
	subs    map[*subscriber]struct{}
	pending int64 // latest seq waiting for the coalescing timer
	timer   *time.Timer
	closed  bool
}

type subscriber struct {
	device string
	ch     chan Event
}

// NewHub returns a hub that merges sync events arriving within coalesce
// into one carrying the latest seq, and gives each subscriber a buffer of
// buf events.
func NewHub(coalesce time.Duration, buf int) *Hub {
	if buf < 1 {
		buf = 1
	}
	return &Hub{coalesce: coalesce, buf: buf, subs: map[*subscriber]struct{}{}}
}

// Subscribe registers an event stream of a device. The channel is closed
// when cancel is called, when the subscriber falls too far behind, when the
// device is unpaired or when the hub closes.
func (h *Hub) Subscribe(deviceID string) (<-chan Event, func()) {
	s := &subscriber{device: deviceID, ch: make(chan Event, h.buf)}
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		close(s.ch)
		return s.ch, func() {}
	}
	h.subs[s] = struct{}{}
	h.mu.Unlock()
	return s.ch, func() {
		h.mu.Lock()
		h.drop(s)
		h.mu.Unlock()
	}
}

// drop removes a subscriber; h.mu must be held.
func (h *Hub) drop(s *subscriber) {
	if _, ok := h.subs[s]; ok {
		delete(h.subs, s)
		close(s.ch)
	}
}

// send delivers to matching subscribers; h.mu must be held.
func (h *Hub) send(ev Event, device string) {
	for s := range h.subs {
		if device != "" && s.device != device {
			continue
		}
		select {
		case s.ch <- ev:
		default:
			h.drop(s)
		}
	}
}

// Publish sends an event to every stream.
func (h *Hub) Publish(ev Event) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.send(ev, "")
}

// PublishTo sends an event to the streams of one device.
func (h *Hub) PublishTo(deviceID string, ev Event) {
	if deviceID == "" {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	h.send(ev, deviceID)
}

// NotifySync announces that the change log reached seq. Announcements are
// merged: the first starts a timer, and when it fires one sync event with
// the latest seq goes out (docs/api.md 4: "100ms 内多条只发一次最后的 seq").
func (h *Hub) NotifySync(seq int64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closed {
		return
	}
	if seq > h.pending {
		h.pending = seq
	}
	if h.timer != nil {
		return
	}
	if h.coalesce <= 0 {
		h.flushLocked()
		return
	}
	h.timer = time.AfterFunc(h.coalesce, func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		h.timer = nil
		if !h.closed {
			h.flushLocked()
		}
	})
}

func (h *Hub) flushLocked() {
	b, _ := json.Marshal(map[string]int64{"seq": h.pending})
	h.send(Event{Name: EventSync, Data: b}, "")
}

// CloseDevice disconnects every stream of a device (it was unpaired).
func (h *Hub) CloseDevice(deviceID string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for s := range h.subs {
		if s.device == deviceID {
			h.drop(s)
		}
	}
}

// Count returns the number of connected streams.
func (h *Hub) Count() int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return len(h.subs)
}

// Close disconnects everyone and stops accepting subscribers.
func (h *Hub) Close() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.closed = true
	if h.timer != nil {
		h.timer.Stop()
		h.timer = nil
	}
	for s := range h.subs {
		h.drop(s)
	}
}
