package sealed

import (
	"errors"
	"net/netip"
	"sync"
	"time"

	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// xSession is one "x" channel session (docs/transport.md 4.4). The cipher
// states are used with explicit nonces only, which is safe concurrently;
// the replay window is concurrency-safe on its own.
type xSession struct {
	sid      seal.SID
	key      noise.PublicKey
	src      string // sourceOf the handshake's address
	paired   bool   // the key belongs to a paired device; guarded by the table's mutex
	c2h, h2c *noise.CipherState
	window   noise.ReplayWindow
	expires  time.Time
	lastUsed time.Time // guarded by the table's mutex
}

// sessionTable holds the "x" sessions in memory only: a restart of home
// (or of this layer) forgets them, and the app handshakes again.
//
// Limits: each static key keeps at most perKey sessions, least recently
// used evicted first. Sessions of keys that belong to no paired device can
// only pair, live for a short time and are capped as a group, so a flood
// of throwaway keys cannot grow the table without bound. Within that group
// each source address keeps at most perSource sessions, and a full group
// evicts from the source holding the most, so a flood from a few sources
// does not push out the session of a phone that is about to pair. A
// session that pairs leaves the group.
type sessionTable struct {
	perKey      int
	maxUnpaired int
	perSource   int
	now         func() time.Time

	mu    sync.Mutex
	bySID map[seal.SID]*xSession
	byKey map[noise.PublicKey][]*xSession
}

func newSessionTable(perKey, maxUnpaired, perSource int, now func() time.Time) *sessionTable {
	return &sessionTable{
		perKey:      perKey,
		maxUnpaired: maxUnpaired,
		perSource:   perSource,
		now:         now,
		bySID:       map[seal.SID]*xSession{},
		byKey:       map[noise.PublicKey][]*xSession{},
	}
}

// errSIDTaken: a random 64-bit sid collided (practically never happens;
// the handshake simply fails and the app retries).
var errSIDTaken = errors.New("sealed: session id collision")

// add stores a complete session under its sid, evicting as needed.
func (t *sessionTable) add(s *xSession) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	now := t.now()
	t.sweepLocked(now)
	if _, taken := t.bySID[s.sid]; taken {
		return errSIDTaken
	}
	s.lastUsed = now
	if list := t.byKey[s.key]; len(list) >= t.perKey {
		t.removeLocked(lru(list))
	}
	if !s.paired {
		bySource := map[string][]*xSession{}
		unpaired := 0
		for _, x := range t.bySID {
			if !x.paired {
				bySource[x.src] = append(bySource[x.src], x)
				unpaired++
			}
		}
		switch {
		case len(bySource[s.src]) >= t.perSource:
			t.removeLocked(lru(bySource[s.src]))
		case unpaired >= t.maxUnpaired:
			t.removeLocked(lru(busiest(bySource)))
		}
	}
	t.bySID[s.sid] = s
	t.byKey[s.key] = append(t.byKey[s.key], s)
	return nil
}

func lru(list []*xSession) *xSession {
	oldest := list[0]
	for _, s := range list[1:] {
		if s.lastUsed.Before(oldest.lastUsed) {
			oldest = s
		}
	}
	return oldest
}

// busiest returns the sessions of the sources holding the most.
func busiest(bySource map[string][]*xSession) []*xSession {
	most := 0
	for _, list := range bySource {
		most = max(most, len(list))
	}
	var out []*xSession
	for _, list := range bySource {
		if len(list) == most {
			out = append(out, list...)
		}
	}
	return out
}

// sourceOf groups addresses as the edge's rate limiter does: an IPv4
// address alone, an IPv6 address by its /64.
func sourceOf(ip string) string {
	addr, err := netip.ParseAddr(ip)
	if err != nil {
		return ip
	}
	addr = addr.Unmap()
	if addr.Is6() {
		p, _ := addr.Prefix(64)
		return p.String()
	}
	return addr.String()
}

// isPaired reports whether s counts as a paired device's session.
func (t *sessionTable) isPaired(s *xSession) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return s.paired
}

// markPaired moves a session whose key has just been paired out of the
// group of pairing sessions.
func (t *sessionTable) markPaired(s *xSession) {
	t.mu.Lock()
	defer t.mu.Unlock()
	s.paired = true
}

// get returns the live session for sid and marks it used.
func (t *sessionTable) get(sid seal.SID) *xSession {
	t.mu.Lock()
	defer t.mu.Unlock()
	s := t.bySID[sid]
	if s == nil {
		return nil
	}
	now := t.now()
	if !now.Before(s.expires) {
		t.removeLocked(s)
		return nil
	}
	s.lastUsed = now
	return s
}

// dropKey forgets every session of a static key.
func (t *sessionTable) dropKey(key noise.PublicKey) int {
	t.mu.Lock()
	defer t.mu.Unlock()
	list := append([]*xSession(nil), t.byKey[key]...)
	for _, s := range list {
		t.removeLocked(s)
	}
	return len(list)
}

func (t *sessionTable) len() int {
	t.mu.Lock()
	defer t.mu.Unlock()
	return len(t.bySID)
}

func (t *sessionTable) sweepLocked(now time.Time) {
	for _, s := range t.bySID {
		if !now.Before(s.expires) {
			t.removeLocked(s)
		}
	}
}

func (t *sessionTable) removeLocked(s *xSession) {
	delete(t.bySID, s.sid)
	list := t.byKey[s.key]
	for i, x := range list {
		if x == s {
			list = append(list[:i], list[i+1:]...)
			break
		}
	}
	if len(list) == 0 {
		delete(t.byKey, s.key)
	} else {
		t.byKey[s.key] = list
	}
}
