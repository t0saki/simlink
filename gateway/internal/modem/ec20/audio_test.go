package ec20

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"math"
	"math/rand/v2"
	"sync"
	"testing"
	"time"

	"simlink/gateway/internal/modem"
)

func TestPacerSchedule(t *testing.T) {
	t0 := time.Unix(1000, 0)
	var p pacer
	p.reset(t0)
	if w := p.wait(t0); w != 0 {
		t.Fatalf("first slot wait %v", w)
	}
	// On time: each slot exactly 20 ms after the last, independent of when
	// the write actually finished.
	now := t0
	for i := 1; i <= 5; i++ {
		now = now.Add(3 * time.Millisecond) // write took 3 ms
		if p.advance(now) {
			t.Fatal("unexpected resync")
		}
		if want := t0.Add(time.Duration(i) * framePeriod); !p.next.Equal(want) {
			t.Fatalf("slot %d at %v, want %v", i, p.next.Sub(t0), want.Sub(t0))
		}
		now = p.next
	}
	// 150 ms late: catch up back to back (wait <= 0) without a resync.
	now = p.next.Add(150 * time.Millisecond)
	if p.advance(now) {
		t.Fatal("resynced within the lag budget")
	}
	if p.wait(now) >= 0 {
		t.Error("should be writing immediately to catch up")
	}
	// 250 ms late: resync instead of bursting 12 frames.
	now = p.next.Add(250 * time.Millisecond)
	if !p.advance(now) {
		t.Fatal("no resync after falling 250 ms behind")
	}
	if w := p.wait(now); w != framePeriod {
		t.Errorf("after resync next slot in %v", w)
	}
}

func loud(v int16) modem.Frame {
	var f modem.Frame
	for i := range f {
		f[i] = v
	}
	return f
}

func TestUplinkTargetDepthShedsSilenceFirst(t *testing.T) {
	var q uplinkQueue
	frame := func(i int) modem.Frame {
		if i%2 == 0 {
			return modem.Frame{}
		}
		return loud(int16(1000 + i))
	}
	// A burst after a network stall: 12 extra frames queued.
	for i := 0; i < 12; i++ {
		q.push(frame(i))
	}
	// Steady state afterwards: one frame in, one frame out per slot, half
	// of them silence.
	for tick := 0; tick < shedAfter-1; tick++ {
		q.push(frame(tick))
		q.next()
		if q.depth() != 12 {
			t.Fatalf("tick %d: depth %d changed before a second above target", tick, q.depth())
		}
	}
	q.push(frame(shedAfter - 1))
	q.next() // the 50th slot above target sheds
	shed, _ := q.counters()
	if q.depth() != upTarget || shed != 12-upTarget {
		t.Fatalf("after shedding depth %d (want %d), shed %d", q.depth(), upTarget, shed)
	}
	// Silent frames went first, then the oldest speech: the newest speech is left.
	for i, f := range q.frames {
		if isSilent(&f) {
			t.Error("a silent frame survived while speech was shed")
		}
		if want := int16(1000 + shedAfter - 1 - 2*(len(q.frames)-1-i)); f[0] != want {
			t.Errorf("kept frame %d = %d, want %d", i, f[0], want)
		}
	}
}

func TestUplinkShedsOldestSpeechWhenNoSilence(t *testing.T) {
	var q uplinkQueue
	for i := 0; i < 10; i++ {
		q.push(loud(int16(100 * (i + 1))))
	}
	for i := 0; i < shedAfter; i++ {
		q.push(loud(int16(2000 + i)))
		q.next()
	}
	if q.depth() != upTarget {
		t.Fatalf("depth %d", q.depth())
	}
	// The newest frames are kept.
	if last := q.frames[len(q.frames)-1][0]; last != 2000+shedAfter-1 {
		t.Errorf("newest frame lost: %d", last)
	}
}

func TestUplinkNoSheddingAtTarget(t *testing.T) {
	var q uplinkQueue
	for i := 0; i < upTarget; i++ {
		q.push(loud(1000))
	}
	for i := 0; i < 5*shedAfter; i++ {
		q.push(loud(1000))
		if _, ok := q.next(); !ok {
			t.Fatal("ran dry")
		}
	}
	if shed, _ := q.counters(); shed != 0 {
		t.Errorf("shed %d frames at target depth", shed)
	}
	if q.depth() != upTarget {
		t.Errorf("depth %d", q.depth())
	}
	// Overflow cap.
	for i := 0; i < upMax+10; i++ {
		q.push(loud(1))
	}
	if _, over := q.counters(); q.depth() != upMax || over != 10+upTarget {
		t.Errorf("depth %d overflow %d", q.depth(), over)
	}
}

// pcmSink records the writer's output.
type pcmSink struct {
	mu     sync.Mutex
	writes []pcmWrite
	block  func(n int, b []byte) (int, error) // per-write override
}

func (s *pcmSink) write(b []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	n, err := len(b), error(nil)
	if s.block != nil {
		n, err = s.block(len(s.writes), b)
	}
	if n > 0 {
		s.writes = append(s.writes, pcmWrite{time.Now(), b[:n]})
	} else {
		s.writes = append(s.writes, pcmWrite{time.Now(), nil})
	}
	return n, err
}

func TestWriterCadence(t *testing.T) {
	sink := &pcmSink{}
	port := newFakePort(sink.write)
	p := newAudioPump(port, slog.New(slog.DiscardHandler))
	time.Sleep(500 * time.Millisecond)
	p.stop()
	sink.mu.Lock()
	defer sink.mu.Unlock()
	n := len(sink.writes)
	// 25 slots in 500 ms; generous bounds keep this stable on a loaded CI.
	if n < 18 || n > 28 {
		t.Errorf("%d writes in 500 ms, want about 25", n)
	}
	for i, w := range sink.writes {
		if len(w.b) != frameBytes {
			t.Fatalf("write %d is %d bytes", i, len(w.b))
		}
	}
	span := sink.writes[n-1].at.Sub(sink.writes[0].at)
	if avg := span / time.Duration(n-1); avg < 17*time.Millisecond || avg > 24*time.Millisecond {
		t.Errorf("average interval %v", avg)
	}
	if st := p.Stats(); st.TxSilence != int64(n) {
		t.Errorf("silence frames %d, writes %d", st.TxSilence, n)
	}
}

// Frames the device does not take are skipped, and a partly written frame
// is finished before the next, so the byte stream keeps its alignment.
func TestWriterWouldBlockAndPartialWrites(t *testing.T) {
	sink := &pcmSink{block: func(i int, b []byte) (int, error) {
		switch i {
		case 2:
			return 0, ErrWouldBlock
		case 4:
			return 101, nil // odd, mid-frame
		}
		return len(b), nil
	}}
	port := newFakePort(sink.write)
	p := newAudioPump(port, slog.New(slog.DiscardHandler))
	for i := 0; i < 8; i++ {
		p.up.push(loud(int16(i + 1)))
	}
	time.Sleep(220 * time.Millisecond)
	p.stop()
	sink.mu.Lock()
	var stream []byte
	for _, w := range sink.writes {
		stream = append(stream, w.b...)
	}
	sink.mu.Unlock()
	st := p.Stats()
	if st.TxSkipped != 1 || st.TxPartial != 1 {
		t.Errorf("skipped %d partial %d", st.TxSkipped, st.TxPartial)
	}
	if len(stream)%frameBytes != 0 {
		t.Fatalf("stream of %d bytes is not whole frames", len(stream))
	}
	// Expected: frames 1, 2, (3 skipped), 4, 5 (split over two writes), 6, 7, 8.
	var want []byte
	for _, v := range []int16{1, 2, 4, 5, 6, 7, 8} {
		f := loud(v)
		want = appendFrame(want, &f)
	}
	if !bytes.HasPrefix(stream, want) {
		t.Errorf("stream does not carry the frames in order")
	}
}

func speechLike(n int, phase float64) []int16 {
	out := make([]int16, n)
	for i := range out {
		x := float64(i) + phase
		out[i] = int16(6000*math.Sin(2*math.Pi*230*x/8000) + 3000*math.Sin(2*math.Pi*610*x/8000) + 1500*math.Sin(2*math.Pi*1270*x/8000))
	}
	return out
}

func samplesToBytes(s []int16) []byte {
	b := make([]byte, 0, 2*len(s))
	for _, v := range s {
		b = append(b, byte(v), byte(uint16(v)>>8))
	}
	return b
}

// readAll runs a pump over data fed in chunks and returns its frames.
func pumpFrames(t *testing.T, data []byte, chunk int) ([]modem.Frame, AudioStats) {
	t.Helper()
	port := newFakePort(func(b []byte) (int, error) { return len(b), nil })
	p := newAudioPump(port, slog.New(slog.DiscardHandler))
	var frames []modem.Frame
	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
			f, err := p.read(ctx)
			cancel()
			if err != nil {
				return
			}
			frames = append(frames, f)
		}
	}()
	for off := 0; off < len(data); off += chunk {
		port.feed(data[off:min(off+chunk, len(data))])
		time.Sleep(time.Millisecond)
	}
	<-done
	p.stop()
	return frames, p.Stats()
}

func TestReaderOddChunksKeepAlignment(t *testing.T) {
	samples := speechLike(160*20, 0)
	data := samplesToBytes(samples)
	frames, st := pumpFrames(t, data, 333) // odd-sized reads
	if st.OddReads == 0 {
		t.Fatal("test did not produce odd reads")
	}
	if st.Realigned != 0 {
		t.Errorf("realigned %d times on a clean stream", st.Realigned)
	}
	if len(frames) != 20 {
		t.Fatalf("%d frames", len(frames))
	}
	for i, f := range frames {
		if f[0] != samples[i*160] || f[159] != samples[i*160+159] {
			t.Fatalf("frame %d corrupted", i)
		}
	}
}

func TestAlignerRepairsDroppedByte(t *testing.T) {
	samples := speechLike(160*40, 0)
	data := samplesToBytes(samples)
	// The module loses one byte in frame 10.
	cut := 10*frameBytes + 37
	data = append(data[:cut:cut], data[cut+1:]...)
	frames, st := pumpFrames(t, data, 512)
	if st.Realigned != 1 {
		t.Fatalf("realigned %d times, want 1", st.Realigned)
	}
	// Within a few frames the audio is smooth again.
	last := frames[len(frames)-5]
	if r, _ := roughness(appendFrame(nil, &last)); r > alignSmooth {
		t.Errorf("audio still rough after realignment: %.2f", r)
	}
}

func TestAlignerLeavesTonesAndNoiseAlone(t *testing.T) {
	gen := map[string]func(i int) int16{
		"1 kHz tone":   func(i int) int16 { return int16(12000 * math.Sin(2*math.Pi*1000*float64(i)/8000)) },
		"3.4 kHz tone": func(i int) int16 { return int16(12000 * math.Sin(2*math.Pi*3400*float64(i)/8000)) },
		"white noise":  func(i int) int16 { return int16(rand.NormFloat64() * 5000) },
		"quiet hiss":   func(i int) int16 { return int16(rand.NormFloat64() * 30) },
		"square wave": func(i int) int16 {
			if (i/20)%2 == 0 {
				return 9000
			}
			return -9000
		},
	}
	for name, g := range gen {
		s := make([]int16, 160*50)
		for i := range s {
			s[i] = g(i)
		}
		var a aligner
		data := samplesToBytes(s)
		for off := 0; off+frameBytes < len(data); off += frameBytes {
			if a.slipped(data[off:]) {
				t.Errorf("%s: false realignment at frame %d", name, off/frameBytes)
				break
			}
		}
	}
}

func TestReadAudioAfterStop(t *testing.T) {
	port := newFakePort(func(b []byte) (int, error) { return len(b), nil })
	p := newAudioPump(port, slog.New(slog.DiscardHandler))
	p.stop()
	if _, err := p.read(context.Background()); err != modem.ErrNoCall {
		t.Errorf("read after stop: %v", err)
	}
	p.stop() // idempotent
}

// A port error ends the pump as failed; stopping it on purpose does not.
func TestPumpFailedOnPortErrorOnly(t *testing.T) {
	isFailed := func(p *audioPump) bool {
		select {
		case <-p.failed:
			return true
		default:
			return false
		}
	}
	waitFailed := func(t *testing.T, p *audioPump) {
		t.Helper()
		select {
		case <-p.failed:
		case <-time.After(time.Second):
			t.Fatal("pump not marked failed after a port error")
		}
	}

	t.Run("stop", func(t *testing.T) {
		port := newFakePort(func(b []byte) (int, error) { return len(b), nil })
		p := newAudioPump(port, slog.New(slog.DiscardHandler))
		time.Sleep(50 * time.Millisecond)
		p.stop()
		port.Close() // the driver closes the port after stopping the pump
		if isFailed(p) {
			t.Error("a pump stopped on purpose counts as failed")
		}
	})
	t.Run("read error", func(t *testing.T) {
		port := newFakePort(func(b []byte) (int, error) { return len(b), nil })
		p := newAudioPump(port, slog.New(slog.DiscardHandler))
		defer p.stop()
		port.fail(errors.New("fake: device gone"))
		waitFailed(t, p)
	})
	t.Run("write error", func(t *testing.T) {
		port := newFakePort(func(b []byte) (int, error) { return 0, errors.New("fake: write failed") })
		p := newAudioPump(port, slog.New(slog.DiscardHandler))
		defer p.stop()
		waitFailed(t, p)
	})
}

func TestSlowReaderDropsOldest(t *testing.T) {
	port := newFakePort(func(b []byte) (int, error) { return len(b), nil })
	p := newAudioPump(port, slog.New(slog.DiscardHandler))
	defer p.stop()
	var data []byte
	for i := 0; i < downBuffer+10; i++ {
		f := loud(int16(i))
		data = appendFrame(data, &f)
	}
	port.feed(data)
	deadline := time.Now().Add(time.Second)
	for p.Stats().DownFrames < int64(downBuffer+10) && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	f, err := p.read(context.Background())
	if err != nil || f[0] != 10 {
		t.Errorf("oldest kept frame = %d, %v; want 10", f[0], err)
	}
	if st := p.Stats(); st.DownDropped != 10 {
		t.Errorf("dropped %d", st.DownDropped)
	}
}
