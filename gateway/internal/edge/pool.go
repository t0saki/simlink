package edge

import (
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"simlink/gateway/internal/mux"
)

// accessRecord collects what the access log may contain: the entry, the
// status and byte counts. Never payloads.
type accessRecord struct {
	entry  string
	status int
	in     atomic.Int64
	out    atomic.Int64
}

// homeConn is one live connection from home.
type homeConn struct {
	sess *mux.Session
	seq  uint64 // arrival order; lower is older
}

// pool holds the home connections and implements the assignment rule of
// docs/transport.md section 3: requests and event streams go to the oldest
// connection, each call to a connection of its own, sharing only when
// nothing better exists.
type pool struct {
	now   func() time.Time
	fresh time.Duration // a connection silent for longer is suspect

	mu    sync.Mutex
	conns []*homeConn // in arrival order
	seq   uint64
}

func newPool(now func() time.Time, fresh time.Duration) *pool {
	return &pool{now: now, fresh: fresh}
}

func (p *pool) add(s *mux.Session) *homeConn {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.seq++
	hc := &homeConn{sess: s, seq: p.seq}
	p.conns = append(p.conns, hc)
	return hc
}

func (p *pool) remove(hc *homeConn) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for i, c := range p.conns {
		if c == hc {
			p.conns = append(p.conns[:i], p.conns[i+1:]...)
			return
		}
	}
}

func (p *pool) len() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	n := 0
	for _, c := range p.conns {
		if !ended(c.sess) {
			n++
		}
	}
	return n
}

func ended(s *mux.Session) bool {
	select {
	case <-s.Done():
		return true
	default:
		return false
	}
}

// candidate is a snapshot of one connection for picking.
type candidate struct {
	hc      *homeConn
	fresh   bool // a frame arrived recently: pings answer every 20 s
	streams int
	calls   int
}

func (p *pool) snapshot() []candidate {
	p.mu.Lock()
	conns := append([]*homeConn(nil), p.conns...)
	p.mu.Unlock()
	now := p.now()
	out := make([]candidate, 0, len(conns))
	for _, hc := range conns {
		if ended(hc.sess) {
			continue
		}
		out = append(out, candidate{
			hc:      hc,
			fresh:   now.Sub(hc.sess.LastReceived()) <= p.fresh,
			streams: hc.sess.NumStreams(),
			calls:   hc.sess.NumStreamsOf(mux.KindCall),
		})
	}
	return out
}

// requestConn picks the connection for "x" and "e" streams: the oldest
// one, preferring connections that are answering pings and carry no call.
// A connection that went silent (home lost its network and dialled again
// from elsewhere) would only time out, so a fresh newer one beats it.
func requestConn(cs []candidate) *homeConn {
	best := -1
	for i, c := range cs {
		if best < 0 || slices.Compare(requestRank(c), requestRank(cs[best])) > 0 {
			best = i
		}
	}
	if best < 0 {
		return nil
	}
	return cs[best].hc
}

func requestRank(c candidate) []int64 {
	return []int64{b2i(c.fresh), b2i(c.calls == 0), -int64(c.hc.seq)}
}

// callConn picks the connection for a "c" stream: a fresh idle one,
// preferably not the one requests use and preferably the newest (home
// dials a spare after a call takes a connection). Without an idle one it
// falls back to the least loaded connection rather than failing.
func callConn(cs []candidate) *homeConn {
	req := requestConn(cs)
	best := -1
	for i, c := range cs {
		if best < 0 || slices.Compare(callRank(c, req), callRank(cs[best], req)) > 0 {
			best = i
		}
	}
	if best < 0 {
		return nil
	}
	return cs[best].hc
}

func callRank(c candidate, req *homeConn) []int64 {
	return []int64{
		b2i(c.fresh),
		b2i(c.streams == 0),
		b2i(c.calls == 0),
		b2i(c.hc != req),
		-int64(c.streams),
		int64(c.hc.seq),
	}
}

func b2i(b bool) int64 {
	if b {
		return 1
	}
	return 0
}

func (p *pool) pickRequest() *mux.Session {
	if hc := requestConn(p.snapshot()); hc != nil {
		return hc.sess
	}
	return nil
}

func (p *pool) pickCall() *mux.Session {
	if hc := callConn(p.snapshot()); hc != nil {
		return hc.sess
	}
	return nil
}
