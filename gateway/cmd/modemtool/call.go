package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"time"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/modem/ec20"
)

// setupGrace bounds how long a call may take to be answered.
const setupGrace = 90 * time.Second

// cmdCall places (o.number set) or answers a call, stays o.secs once it is
// active, then hangs up, printing a timeline. Downlink audio can be
// recorded to a WAV file and a 1 kHz tone sent uplink.
func cmdCall(ctx context.Context, d *ec20.Driver, out io.Writer, o callOpts) error {
	defer d.Close()
	st, ok := waitOnline(ctx, d, 30*time.Second)
	if !ok {
		return errors.New("module not online")
	}
	if !st.IMSRegistered {
		return errors.New("IMS not registered: no voice calls")
	}
	start := time.Now()
	logf := func(format string, args ...any) {
		fmt.Fprintf(out, "%8.3f "+format+"\n", append([]any{time.Since(start).Seconds()}, args...)...)
	}
	var wav *wavWriter
	if o.wav != "" {
		w, err := createWAV(o.wav)
		if err != nil {
			return err
		}
		wav = w
		defer func() {
			if err := wav.Close(); err != nil {
				logf("closing %s: %v", o.wav, err)
			}
		}()
	}

	events := d.Events()
	if o.number != "" {
		if err := d.Dial(ctx, o.number); err != nil {
			return fmt.Errorf("dial: %w", err)
		}
		logf("dialled %s", ec20.MaskNumber(o.number))
	} else {
		logf("waiting up to %v for a call", o.wait)
		if err := waitRinging(ctx, events, o.wait, logf); err != nil {
			return err
		}
		if err := d.Answer(ctx); err != nil {
			return fmt.Errorf("answer: %w", err)
		}
		logf("answered")
	}

	audioCtx, stopAudio := context.WithCancel(ctx)
	defer stopAudio()
	recDone := make(chan int64, 1)
	go func() { recDone <- record(audioCtx, d, wav) }()
	if o.tone {
		go sendTone(audioCtx, d)
	}

	var (
		activeAt time.Time
		hangupC  <-chan time.Time
		dtmfC    <-chan time.Time
		dtmfNext int
		stats    ec20.AudioStats
		ended    modem.Call
	)
	setup := time.After(setupGrace)
	statsTick := time.NewTicker(time.Second)
	defer statsTick.Stop()
loop:
	for {
		select {
		case ev, ok := <-events:
			if !ok {
				return errors.New("driver closed")
			}
			ce, isCall := ev.(modem.CallEvent)
			if !isCall {
				logf("%s", describe(ev))
				continue
			}
			logf("call %s", describeCall(ce.Call))
			switch ce.Call.State {
			case modem.CallActive:
				if activeAt.IsZero() {
					activeAt = time.Now()
					hangupC = time.After(o.secs)
					if len(o.dtmf) > 0 {
						dtmfC = time.After(2 * time.Second)
					}
				}
			case modem.CallEnded:
				ended = ce.Call
				break loop
			}
		case <-statsTick.C:
			if s, ok := d.AudioStats(); ok {
				stats = s
			}
		case <-dtmfC:
			group := o.dtmf[dtmfNext]
			dtmfNext++
			// The digits are not printed: real IVR input is often a PIN.
			if err := d.SendDTMF(ctx, group); err != nil {
				logf("dtmf group %d failed: %v", dtmfNext, err)
			} else {
				logf("dtmf group %d sent (%d digit(s))", dtmfNext, len(group))
			}
			dtmfC = nil
			if dtmfNext < len(o.dtmf) {
				dtmfC = time.After(1500 * time.Millisecond)
			}
		case <-hangupC:
			hangupC = nil
			logf("hanging up after %v", o.secs)
			if err := d.Hangup(ctx); err != nil {
				logf("hangup: %v", err)
			}
		case <-setup:
			if activeAt.IsZero() {
				logf("not answered within %v, hanging up", setupGrace)
				d.Hangup(context.WithoutCancel(ctx))
			}
		case <-ctx.Done():
			logf("interrupted, hanging up")
			d.Hangup(context.WithoutCancel(ctx))
			giveUp := time.After(5 * time.Second)
			for {
				select {
				case ev, ok := <-events:
					if ce, isCall := ev.(modem.CallEvent); !ok || (isCall && ce.Call.State == modem.CallEnded) {
						return ctx.Err()
					}
				case <-giveUp:
					return ctx.Err()
				}
			}
		}
	}
	stopAudio()
	frames := <-recDone
	active := 0.0
	if !activeAt.IsZero() {
		active = time.Since(activeAt).Seconds()
	}
	logf("ended: reason=%s answered=%v active=%.1fs detail=%q", ended.Reason, ended.WasActive, active, ended.Detail)
	logf("audio: rx=%d B (%.0f B/s) odd_reads=%d realigned=%d max_gap=%v tx=%d silence=%d skipped=%d partial=%d shed=%d resyncs=%d",
		stats.RxBytes, float64(stats.RxBytes)/math.Max(time.Since(start).Seconds(), 1), stats.OddReads, stats.Realigned,
		stats.MaxReadGap, stats.TxFrames, stats.TxSilence, stats.TxSkipped, stats.TxPartial, stats.TxShed, stats.Resyncs)
	if wav != nil {
		logf("recorded %d frames (%.1f s) to %s", frames, float64(frames)/50, o.wav)
	}
	return nil
}

func waitRinging(ctx context.Context, events <-chan modem.Event, wait time.Duration, logf func(string, ...any)) error {
	timeout := time.After(wait)
	for {
		select {
		case ev, ok := <-events:
			if !ok {
				return errors.New("driver closed")
			}
			if ce, isCall := ev.(modem.CallEvent); isCall {
				logf("call %s", describeCall(ce.Call))
				if ce.Call.State == modem.CallRinging {
					return nil
				}
			}
		case <-timeout:
			return fmt.Errorf("no incoming call within %v", wait)
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}

// record copies downlink frames to wav (if any) until the call's audio
// closes, and returns the number of frames read.
func record(ctx context.Context, d *ec20.Driver, wav *wavWriter) int64 {
	var n int64
	for {
		f, err := d.ReadAudio(ctx)
		if err != nil {
			return n
		}
		n++
		if wav != nil {
			if err := wav.WriteFrame(&f); err != nil {
				return n
			}
		}
	}
}

// sendTone queues a 1 kHz tone at -12 dBFS every 20 ms; the driver paces
// the actual writes.
func sendTone(ctx context.Context, d *ec20.Driver) {
	t := time.NewTicker(20 * time.Millisecond)
	defer t.Stop()
	phase := 0
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		var f modem.Frame
		for i := range f {
			f[i] = int16(8000 * math.Sin(2*math.Pi*1000*float64(phase+i)/8000))
		}
		phase += len(f)
		d.WriteAudio(f)
	}
}
