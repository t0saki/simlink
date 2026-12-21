package edge

import (
	"net/netip"
	"sync"
	"time"
)

// limiter enforces the per-source limits of docs/transport.md section 2: a
// request budget per minute (token bucket, refilled continuously, burst =
// one minute's worth) and a cap on concurrent streams.
//
// Sources are client IPs; IPv6 clients are grouped by /64, since one
// device or home network usually owns a whole /64 and could otherwise
// rotate addresses to escape the limit.
type limiter struct {
	now        func() time.Time
	rate       float64 // tokens per second
	burst      float64
	maxStreams int

	mu        sync.Mutex
	sources   map[string]*bucket
	lastSweep time.Time
}

type bucket struct {
	tokens  float64
	last    time.Time
	streams int
}

// maxTrackedSources bounds the map; past it, idle entries are swept at
// once, and a source that still finds no room is let through untracked
// (failing open beats refusing every newcomer during a flood of addresses).
const maxTrackedSources = 1 << 16

func newLimiter(perMinute, maxStreams int, now func() time.Time) *limiter {
	return &limiter{
		now:        now,
		rate:       float64(perMinute) / 60,
		burst:      float64(perMinute),
		maxStreams: maxStreams,
		sources:    map[string]*bucket{},
		lastSweep:  now(),
	}
}

func sourceKey(ip string) string {
	addr, err := netip.ParseAddr(ip)
	if err != nil {
		if ip == "" {
			return "unknown"
		}
		return ip
	}
	addr = addr.Unmap()
	if addr.Is6() {
		p, _ := addr.Prefix(64)
		return p.String()
	}
	return addr.String()
}

// bucketLocked returns the refilled bucket for key, or nil if the table is
// full.
func (l *limiter) bucketLocked(key string, now time.Time) *bucket {
	if now.Sub(l.lastSweep) >= time.Minute || len(l.sources) >= maxTrackedSources {
		l.sweepLocked(now)
	}
	b := l.sources[key]
	if b == nil {
		if len(l.sources) >= maxTrackedSources {
			return nil
		}
		b = &bucket{tokens: l.burst, last: now}
		l.sources[key] = b
	}
	if el := now.Sub(b.last).Seconds(); el > 0 {
		b.tokens = min(l.burst, b.tokens+el*l.rate)
		b.last = now
	}
	return b
}

// sweepLocked forgets sources that are back to a full budget and hold no
// streams: they are indistinguishable from new ones.
func (l *limiter) sweepLocked(now time.Time) {
	l.lastSweep = now
	for k, b := range l.sources {
		full := b.tokens+now.Sub(b.last).Seconds()*l.rate >= l.burst
		if full && b.streams == 0 {
			delete(l.sources, k)
		}
	}
}

// allow spends one request from the source's budget.
func (l *limiter) allow(ip string) bool {
	now := l.now()
	l.mu.Lock()
	defer l.mu.Unlock()
	b := l.bucketLocked(sourceKey(ip), now)
	if b == nil {
		return true
	}
	if b.tokens < 1 {
		return false
	}
	b.tokens--
	return true
}

// acquireStream spends one request and takes a stream slot; release with
// releaseStream. Both checks happen under one lock so a refused stream
// costs nothing.
func (l *limiter) acquireStream(ip string) bool {
	now := l.now()
	l.mu.Lock()
	defer l.mu.Unlock()
	b := l.bucketLocked(sourceKey(ip), now)
	if b == nil {
		return true
	}
	if b.tokens < 1 || b.streams >= l.maxStreams {
		return false
	}
	b.tokens--
	b.streams++
	return true
}

func (l *limiter) releaseStream(ip string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if b := l.sources[sourceKey(ip)]; b != nil && b.streams > 0 {
		b.streams--
	}
}
