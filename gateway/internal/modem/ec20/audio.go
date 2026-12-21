package ec20

import (
	"context"
	"errors"
	"log/slog"
	"math"
	"os"
	"sync"
	"time"

	"simlink/gateway/internal/modem"
)

// Serial PCM format after AT+QPCMV=1,0: 8 kHz, 16-bit little-endian, mono.
const (
	frameBytes  = 320
	framePeriod = 20 * time.Millisecond

	downBuffer  = 50                     // downlink frames kept for a slow reader (1 s)
	upTarget    = 3                      // uplink queue depth the controller aims for
	upMax       = 50                     // hard cap on the uplink queue
	shedAfter   = 50                     // ticks (1 s) above target before shedding
	maxLag      = 200 * time.Millisecond // behind schedule by more than this: resync
	silentPeak  = 64                     // a frame whose peak stays below this counts as silence
	readBufSize = 4096
)

// AudioStats describes one call's audio stream, for diagnostics.
type AudioStats struct {
	RxBytes     int64 // bytes read from the module; about 16000 per second is right
	Reads       int64
	OddReads    int64 // reads of odd length, after which sample alignment can slip
	Realigned   int64 // times the aligner dropped a byte to repair alignment
	DownFrames  int64
	DownDropped int64 // frames dropped because the reader was slow
	TxFrames    int64 // frames written in full
	TxSilence   int64 // silence written because the uplink queue was empty
	TxSkipped   int64 // frames the device did not take
	TxPartial   int64 // writes the device took only partly (the rest follows)
	TxShed      int64 // frames shed by the depth controller
	TxOverflow  int64 // frames dropped because the queue hit its cap
	Resyncs     int64 // times the writer fell too far behind and restarted its clock
	MaxReadGap  time.Duration
}

// audioPump moves one call's audio between the PCM port and the caller.
type audioPump struct {
	port Port
	log  *slog.Logger

	down   chan modem.Frame
	up     uplinkQueue
	stopCh chan struct{}
	rxDone chan struct{}
	txDone chan struct{}
	once   sync.Once

	// failed is closed when the reader or the writer gave up on a port
	// error while nobody had asked the pump to stop: the call's audio is
	// dead although the call may still be up.
	failed   chan struct{}
	failOnce sync.Once

	mu    sync.Mutex
	stats AudioStats
}

func newAudioPump(port Port, log *slog.Logger) *audioPump {
	p := &audioPump{
		port:   port,
		log:    log,
		down:   make(chan modem.Frame, downBuffer),
		stopCh: make(chan struct{}),
		rxDone: make(chan struct{}),
		txDone: make(chan struct{}),
		failed: make(chan struct{}),
	}
	go p.reader()
	go p.writer()
	return p
}

// stop ends both goroutines without closing the port, so the driver can
// still switch the module's PCM off before closing it.
func (p *audioPump) stop() {
	p.once.Do(func() {
		close(p.stopCh)
		p.port.SetReadDeadline(time.Now())
	})
	<-p.rxDone
	<-p.txDone
}

func (p *audioPump) stopping() bool {
	select {
	case <-p.stopCh:
		return true
	default:
		return false
	}
}

// fail reports a port error that ended the reader or the writer.
func (p *audioPump) fail() {
	p.failOnce.Do(func() { close(p.failed) })
}

func (p *audioPump) Stats() AudioStats {
	p.mu.Lock()
	defer p.mu.Unlock()
	s := p.stats
	s.TxShed, s.TxOverflow = p.up.counters()
	return s
}

// read returns the next downlink frame, or ErrNoCall once the pump stopped.
func (p *audioPump) read(ctx context.Context) (modem.Frame, error) {
	select {
	case f := <-p.down:
		return f, nil
	case <-p.rxDone:
		return modem.Frame{}, modem.ErrNoCall
	case <-ctx.Done():
		return modem.Frame{}, ctx.Err()
	}
}

func (p *audioPump) reader() {
	defer close(p.rxDone)
	buf := make([]byte, readBufSize)
	pending := make([]byte, 0, 2*readBufSize)
	var al aligner
	last := time.Now()
	for !p.stopping() {
		n, err := p.port.Read(buf)
		if n > 0 {
			now := time.Now()
			p.mu.Lock()
			p.stats.RxBytes += int64(n)
			p.stats.Reads++
			if n%2 == 1 {
				p.stats.OddReads++
			}
			if gap := now.Sub(last); gap > p.stats.MaxReadGap {
				p.stats.MaxReadGap = gap
			}
			p.mu.Unlock()
			last = now
			// An odd trailing byte simply stays in pending for the next read.
			pending = append(pending, buf[:n]...)
			off := 0
			for len(pending)-off >= frameBytes {
				if len(pending)-off > frameBytes && al.slipped(pending[off:]) {
					off++
					p.mu.Lock()
					p.stats.Realigned++
					count := p.stats.Realigned
					p.mu.Unlock()
					p.log.Info("ec20: downlink realigned by one byte", "times", count)
					continue
				}
				p.deliver(bytesToFrame(pending[off : off+frameBytes]))
				off += frameBytes
			}
			pending = append(pending[:0], pending[off:]...)
		}
		if err != nil {
			if p.stopping() {
				return
			}
			if errors.Is(err, os.ErrDeadlineExceeded) {
				continue
			}
			p.log.Warn("ec20: PCM read failed", "err", err)
			p.fail()
			return
		}
	}
}

// deliver queues a frame for ReadAudio, dropping the oldest when the
// reader has fallen a second behind: late audio is worse than lost audio.
func (p *audioPump) deliver(f modem.Frame) {
	p.mu.Lock()
	p.stats.DownFrames++
	p.mu.Unlock()
	for {
		select {
		case p.down <- f:
			return
		default:
		}
		select {
		case <-p.down:
			p.mu.Lock()
			p.stats.DownDropped++
			p.mu.Unlock()
		default:
		}
	}
}

// writer sends exactly one frame every 20 ms. The module's downlink stalls
// without a steady uplink, so silence goes out whenever the queue is empty.
func (p *audioPump) writer() {
	defer close(p.txDone)
	var sched pacer
	sched.reset(time.Now())
	timer := time.NewTimer(0)
	defer timer.Stop()
	<-timer.C
	var rem [frameBytes]byte // unwritten tail of a frame the device took only partly
	remLen := 0
	out := make([]byte, 0, 2*frameBytes)
	for {
		if wait := sched.wait(time.Now()); wait > 0 {
			timer.Reset(wait)
			select {
			case <-timer.C:
			case <-p.stopCh:
				return
			}
		} else if p.stopping() {
			return
		}
		f, ok := p.up.next()
		out = append(out[:0], rem[:remLen]...)
		out = appendFrame(out, &f)
		n, err := p.port.TryWrite(out)
		if err != nil && !errors.Is(err, ErrWouldBlock) {
			if !p.stopping() {
				p.log.Warn("ec20: PCM write failed", "err", err)
				p.fail()
			}
			return
		}
		p.mu.Lock()
		switch {
		case n >= len(out):
			remLen = 0
			if ok {
				p.stats.TxFrames++
			} else {
				p.stats.TxSilence++
			}
		case n <= 0:
			// Nothing taken: keep any earlier tail, drop this frame.
			p.stats.TxSkipped++
		default:
			tail := out[n:]
			if len(tail) > frameBytes {
				// Even the earlier tail was not finished: drop the new frame
				// whole so the byte stream stays sample-aligned.
				tail = tail[:len(tail)-frameBytes]
				p.stats.TxSkipped++
			}
			remLen = copy(rem[:], tail)
			p.stats.TxPartial++
		}
		if sched.advance(time.Now()) {
			p.stats.Resyncs++
		}
		p.mu.Unlock()
	}
}

func bytesToFrame(b []byte) modem.Frame {
	var f modem.Frame
	for i := range f {
		f[i] = int16(uint16(b[2*i]) | uint16(b[2*i+1])<<8)
	}
	return f
}

func appendFrame(b []byte, f *modem.Frame) []byte {
	for _, s := range f {
		b = append(b, byte(s), byte(uint16(s)>>8))
	}
	return b
}

// pacer keeps a monotonic 20 ms schedule. A writer that falls behind
// catches up by writing back to back, but only up to maxLag: beyond that
// it restarts the schedule instead of bursting a backlog into the module.
type pacer struct{ next time.Time }

func (p *pacer) reset(now time.Time) { p.next = now }

// wait is how long until the next write is due.
func (p *pacer) wait(now time.Time) time.Duration { return p.next.Sub(now) }

// advance moves to the next slot after a write; it reports a resync.
func (p *pacer) advance(now time.Time) bool {
	p.next = p.next.Add(framePeriod)
	if now.Sub(p.next) > maxLag {
		p.next = now.Add(framePeriod)
		return true
	}
	return false
}

// uplinkQueue holds frames from the network until their 20 ms slot. A
// target-depth controller keeps latency low: when the depth has stayed
// above target for a second, frames are shed down to the target, silent
// ones first, so a burst after a network stall does not become permanent
// delay.
type uplinkQueue struct {
	mu       sync.Mutex
	frames   []modem.Frame
	above    int // consecutive ticks with depth above target
	shed     int64
	overflow int64
}

func (q *uplinkQueue) push(f modem.Frame) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.frames) >= upMax {
		q.frames = q.frames[1:]
		q.overflow++
	}
	q.frames = append(q.frames, f)
}

// next is called once per slot and returns the frame to write; ok is false
// when the queue is empty and silence should go out.
// The depth that counts is what stays queued after this slot's frame left.
func (q *uplinkQueue) next() (f modem.Frame, ok bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.frames) > 0 {
		f, ok = q.frames[0], true
		q.frames = q.frames[1:]
	}
	if len(q.frames) > upTarget {
		q.above++
	} else {
		q.above = 0
	}
	if q.above >= shedAfter {
		q.shedTo(upTarget)
		q.above = 0
	}
	return f, ok
}

func (q *uplinkQueue) shedTo(target int) {
	excess := len(q.frames) - target
	if excess <= 0 {
		return
	}
	kept := make([]modem.Frame, 0, len(q.frames))
	for _, f := range q.frames {
		if excess > 0 && isSilent(&f) {
			excess--
			q.shed++
			continue
		}
		kept = append(kept, f)
	}
	if excess > 0 { // not enough silence: drop the oldest speech
		kept = kept[excess:]
		q.shed += int64(excess)
	}
	q.frames = kept
}

func (q *uplinkQueue) depth() int {
	q.mu.Lock()
	defer q.mu.Unlock()
	return len(q.frames)
}

func (q *uplinkQueue) counters() (shed, overflow int64) {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.shed, q.overflow
}

func isSilent(f *modem.Frame) bool {
	for _, s := range f {
		if s > silentPeak || s < -silentPeak {
			return false
		}
	}
	return true
}

// aligner repairs the downlink's 16-bit sample alignment.
//
// The module has been seen to deliver an odd number of bytes now and then
// (haobot's report: once in a 15 s call). Odd reads are harmless as long as
// the stream itself has no missing byte, because the reader carries a
// trailing odd byte over to the next read. But if the module ever drops a
// byte, every later sample is built from the high byte of one sample and
// the low byte of the next, and speech turns into loud noise.
//
// The heuristic: real audio is smooth from sample to sample, while
// byte-split audio is not. Roughness is the mean absolute step between
// neighbouring samples divided by the RMS level: speech scores about
// 0.1–0.4, a 1 kHz tone about 0.7, white noise about 1.1, and byte-split
// audio about 1 or more. When a frame is rough (> 0.7) and the same bytes
// read one byte later are clearly smooth (< 0.45) with a real signal in
// them (RMS ≥ 100, about -50 dBFS), that is evidence of a slip; three
// frames of evidence in a row (60 ms) drop one byte. Tones, noise and
// silence never look smooth one byte later, so they never trigger it.
type aligner struct{ streak int }

const (
	alignRough   = 0.7
	alignSmooth  = 0.45
	alignMinRMS  = 100
	alignConfirm = 3
)

// slipped reports whether one byte should be dropped before the next frame.
// p holds at least one frame and one byte.
func (a *aligner) slipped(p []byte) bool {
	cur, _ := roughness(p[:frameBytes])
	alt, rms := roughness(p[1 : frameBytes+1])
	if cur <= alignRough || alt >= alignSmooth || rms < alignMinRMS {
		a.streak = 0
		return false
	}
	a.streak++
	if a.streak < alignConfirm {
		return false
	}
	a.streak = 0
	return true
}

// roughness returns the mean absolute sample-to-sample step relative to the
// RMS level, and the RMS level.
func roughness(b []byte) (ratio, rms float64) {
	n := len(b) / 2
	if n < 2 {
		return 0, 0
	}
	var sum, steps, prev float64
	for i := 0; i < n; i++ {
		v := float64(int16(uint16(b[2*i]) | uint16(b[2*i+1])<<8))
		sum += v * v
		if i > 0 {
			steps += math.Abs(v - prev)
		}
		prev = v
	}
	rms = math.Sqrt(sum / float64(n))
	if rms == 0 {
		return 0, 0
	}
	return steps / float64(n-1) / rms, rms
}
