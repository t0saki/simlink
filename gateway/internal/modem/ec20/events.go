package ec20

import (
	"sync"

	"simlink/gateway/internal/modem"
)

// maxQueued bounds the events waiting for a reader that stopped reading.
const maxQueued = 1024

// eventQueue decouples the driver from a slow Events() reader. Call events
// are kept in order; a newer StatusEvent replaces one still waiting, and so
// does a newer SMSEvent (every scan lists everything stored, so the latest
// one says all an older one did).
type eventQueue struct {
	mu     sync.Mutex
	q      []modem.Event
	notify chan struct{}
	out    chan modem.Event
	done   chan struct{}
}

func newEventQueue() *eventQueue {
	return &eventQueue{
		notify: make(chan struct{}, 1),
		out:    make(chan modem.Event, 16),
		done:   make(chan struct{}),
	}
}

func (e *eventQueue) push(ev modem.Event) {
	e.mu.Lock()
	switch ev.(type) {
	case modem.StatusEvent:
		e.replace(ev, func(o modem.Event) bool { _, ok := o.(modem.StatusEvent); return ok })
	case modem.SMSEvent:
		e.replace(ev, func(o modem.Event) bool { _, ok := o.(modem.SMSEvent); return ok })
	default:
		e.q = append(e.q, ev)
	}
	if len(e.q) > maxQueued {
		e.q = e.q[len(e.q)-maxQueued:]
	}
	e.mu.Unlock()
	select {
	case e.notify <- struct{}{}:
	default:
	}
}

// replace drops queued events like ev and appends ev. Moving it to the end
// keeps it after any call event that caused it.
func (e *eventQueue) replace(ev modem.Event, like func(modem.Event) bool) {
	kept := e.q[:0]
	for _, o := range e.q {
		if !like(o) {
			kept = append(kept, o)
		}
	}
	e.q = append(kept, ev)
}

// run forwards queued events to out until stop is closed, then closes out.
func (e *eventQueue) run(stop <-chan struct{}) {
	defer close(e.done)
	defer close(e.out)
	for {
		e.mu.Lock()
		var ev modem.Event
		if len(e.q) > 0 {
			ev = e.q[0]
			e.q[0] = nil
			e.q = e.q[1:]
		}
		e.mu.Unlock()
		if ev == nil {
			select {
			case <-e.notify:
				continue
			case <-stop:
				return
			}
		}
		select {
		case e.out <- ev:
		case <-stop:
			return
		}
	}
}
