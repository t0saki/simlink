package core

import (
	"sync"
	"time"
)

// rateLimiter allows n events per key in any sliding window of length per.
// It keeps the timestamps of recent events, which is exact and cheap at the
// gateway's scale (a few devices, a few requests a minute).
type rateLimiter struct {
	n   int
	per time.Duration

	mu     sync.Mutex
	events map[string][]time.Time
}

func newRateLimiter(n int, per time.Duration) *rateLimiter {
	return &rateLimiter{n: n, per: per, events: map[string][]time.Time{}}
}

// allow records an event for key at now and reports whether it is within
// the limit. Refused events are not recorded, so a client that keeps
// hammering regains access once its earlier events age out.
func (l *rateLimiter) allow(key string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	cut := now.Add(-l.per)
	ev := l.events[key]
	i := 0
	for i < len(ev) && !ev[i].After(cut) {
		i++
	}
	ev = ev[i:]
	if len(ev) >= l.n {
		l.events[key] = ev
		return false
	}
	l.events[key] = append(ev, now)
	return true
}

// prune forgets keys with no recent events.
func (l *rateLimiter) prune(now time.Time) {
	l.mu.Lock()
	defer l.mu.Unlock()
	cut := now.Add(-l.per)
	for k, ev := range l.events {
		if len(ev) == 0 || !ev[len(ev)-1].After(cut) {
			delete(l.events, k)
		}
	}
}
