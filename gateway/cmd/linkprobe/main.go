// Command linkprobe measures how a call's audio would fare on the path
// phone -> edge -> gateway -> edge -> phone, without a real call: it plays
// the phone, dials a number on a gateway that runs the SIMULATED modem in
// echo mode, sends numbered 20 ms frames and times each one's return.
//
//	linkprobe -link 'simlink://pair?...' -creds probe.json   # pair once
//	linkprobe -creds probe.json -secs 600 -csv out.csv
//
// The echo adds a fixed delay, so the interesting numbers are the spread
// above the fastest frame and the gaps between arrivals.
package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"sort"
	"sync"
	"time"

	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/phoneclient"
	"simlink/gateway/internal/seal"
)

type savedCreds struct {
	Root, DeviceID, Token string
	HomeKey, DeviceKey    string // base64
}

func main() {
	link := flag.String("link", "", "pairing link (pairs and writes -creds)")
	credsPath := flag.String("creds", "linkprobe.json", "credentials file")
	secs := flag.Int("secs", 60, "seconds of audio to send")
	to := flag.String("to", "13800138000", "number to dial on the simulated modem")
	csvPath := flag.String("csv", "", "write per-second rows to this file")
	flag.Parse()
	ctx := context.Background()

	if *link != "" {
		l, err := phoneclient.ParsePairingLink(*link)
		check(err)
		c, err := phoneclient.Pair(ctx, l, "linkprobe", phoneclient.Options{})
		check(err)
		cr := c.Credentials()
		s := savedCreds{Root: cr.Root, DeviceID: cr.DeviceID, Token: cr.Token}
		if cr.HomeKey != nil {
			s.HomeKey = base64.StdEncoding.EncodeToString(cr.HomeKey[:])
			s.DeviceKey = base64.StdEncoding.EncodeToString(cr.DeviceKey.Private[:])
		}
		b, _ := json.Marshal(s)
		check(os.WriteFile(*credsPath, b, 0o600))
		fmt.Println("paired; credentials saved to", *credsPath)
		return
	}

	b, err := os.ReadFile(*credsPath)
	check(err)
	var s savedCreds
	check(json.Unmarshal(b, &s))
	cr := phoneclient.Credentials{Root: s.Root, DeviceID: s.DeviceID, Token: s.Token}
	if s.HomeKey != "" {
		hk, err := base64.StdEncoding.DecodeString(s.HomeKey)
		check(err)
		pk, err := noise.ParsePublicKey(hk)
		check(err)
		dk, err := base64.StdEncoding.DecodeString(s.DeviceKey)
		check(err)
		kp, err := noise.NewKeyPair(dk)
		check(err)
		cr.HomeKey, cr.DeviceKey = &pk, &kp
	}
	client, err := phoneclient.New(cr, phoneclient.Options{})
	check(err)

	t0 := time.Now()
	conn, err := client.Call(ctx)
	check(err)
	defer conn.Close(1000, "")
	fmt.Printf("channel up in %d ms\n", time.Since(t0).Milliseconds())
	callID := newUUID()
	dial, err := seal.MarshalControl(map[string]any{"t": "dial", "call_id": callID, "to": *to, "codecs": []string{"pcmu"}})
	check(err)
	check(conn.Send(ctx, dial))

	var mu sync.Mutex
	sent := map[uint32]time.Time{}
	var delays []time.Duration
	var gaps []time.Duration
	type row struct {
		recv, over100, over200 int
		maxGap, maxDelay       time.Duration
	}
	rows := map[int]*row{}
	active := make(chan struct{})
	ended := make(chan string, 1)
	var start time.Time

	go func() {
		var last time.Time
		activeOnce := false
		for {
			msg, err := conn.Recv(ctx)
			if err != nil {
				ended <- "recv: " + err.Error()
				return
			}
			m, err := seal.DecodeCallMessage(msg)
			if err != nil {
				continue
			}
			if m.Type == seal.CallControl {
				var c struct{ T, State, Result, Code string }
				json.Unmarshal(m.Control, &c)
				fmt.Printf("%7.3f control %s %s %s%s\n", time.Since(t0).Seconds(), c.T, c.State, c.Result, c.Code)
				if c.State == "active" && !activeOnce {
					activeOnce = true
					close(active)
				}
				if c.State == "ended" || c.T == "error" {
					ended <- "call ended: " + c.Result + c.Code
					return
				}
				continue
			}
			seq, ok := unstamp(m.Audio)
			if !ok {
				continue // tone/silence before our frames come back
			}
			now := time.Now()
			mu.Lock()
			if ts, found := sent[seq]; found {
				d := now.Sub(ts)
				delays = append(delays, d)
				delete(sent, seq)
				sec := int(now.Sub(start).Seconds())
				r := rows[sec]
				if r == nil {
					r = &row{}
					rows[sec] = r
				}
				r.recv++
				if d > r.maxDelay {
					r.maxDelay = d
				}
				if !last.IsZero() {
					g := now.Sub(last)
					gaps = append(gaps, g)
					if g > r.maxGap {
						r.maxGap = g
					}
					if g > 100*time.Millisecond {
						r.over100++
					}
					if g > 200*time.Millisecond {
						r.over200++
					}
				}
				last = now
			}
			mu.Unlock()
		}
	}()

	select {
	case <-active:
	case why := <-ended:
		fmt.Println(why)
		os.Exit(1)
	case <-time.After(60 * time.Second):
		fmt.Println("call did not become active")
		os.Exit(1)
	}
	start = time.Now()
	total := *secs * 50
	next := time.Now()
	sendErr := ""
loop:
	for i := 0; i < total; i++ {
		if d := time.Until(next); d > 0 {
			time.Sleep(d)
		}
		next = next.Add(20 * time.Millisecond)
		seq := uint32(i)
		mu.Lock()
		sent[seq] = time.Now()
		mu.Unlock()
		if err := conn.Send(ctx, seal.EncodeAudio(seq, stamp(seq))); err != nil {
			sendErr = err.Error()
			break loop
		}
		select {
		case why := <-ended:
			sendErr = why
			break loop
		default:
		}
	}
	time.Sleep(3 * time.Second) // let the echo tail arrive
	hang, _ := seal.MarshalControl(map[string]any{"t": "hangup", "reason": "normal"})
	conn.Send(ctx, hang)
	time.Sleep(300 * time.Millisecond)

	mu.Lock()
	defer mu.Unlock()
	if sendErr != "" {
		fmt.Println("stopped early:", sendErr)
	}
	if len(delays) == 0 {
		fmt.Println("no stamped frame came back (is the gateway's modem the simulator in echo mode?)")
		os.Exit(1)
	}
	sort.Slice(delays, func(i, j int) bool { return delays[i] < delays[j] })
	sort.Slice(gaps, func(i, j int) bool { return gaps[i] < gaps[j] })
	base := delays[0]
	q := func(d []time.Duration, p float64) time.Duration { return d[int(float64(len(d)-1)*p)] }
	fmt.Printf("frames: sent %d, returned %d (%.2f%% missing)\n", total, len(delays), 100*float64(total-len(delays))/float64(total))
	fmt.Printf("round trip incl. echo delay: min %d ms\n", base.Milliseconds())
	fmt.Printf("extra delay over the fastest frame: p50 %d  p90 %d  p99 %d  p99.9 %d  max %d ms\n",
		(q(delays, .5) - base).Milliseconds(), (q(delays, .9) - base).Milliseconds(), (q(delays, .99) - base).Milliseconds(),
		(q(delays, .999) - base).Milliseconds(), (delays[len(delays)-1] - base).Milliseconds())
	count := func(over time.Duration) int {
		return len(gaps) - sort.Search(len(gaps), func(i int) bool { return gaps[i] > over })
	}
	fmt.Printf("gaps between arrivals: >60 ms %d, >100 ms %d, >200 ms %d, >500 ms %d, max %d ms (over %d s)\n",
		count(60*time.Millisecond), count(100*time.Millisecond), count(200*time.Millisecond), count(500*time.Millisecond),
		gaps[len(gaps)-1].Milliseconds(), *secs)
	if *csvPath != "" {
		f, err := os.Create(*csvPath)
		check(err)
		fmt.Fprintln(f, "second,received,gaps_over_100ms,gaps_over_200ms,max_gap_ms,max_extra_delay_ms")
		for sec := 0; sec <= *secs+3; sec++ {
			r := rows[sec]
			if r == nil {
				r = &row{}
			}
			extra := time.Duration(0)
			if r.maxDelay > 0 {
				extra = r.maxDelay - base
			}
			fmt.Fprintf(f, "%d,%d,%d,%d,%d,%d\n", sec, r.recv, r.over100, r.over200, r.maxGap.Milliseconds(), extra.Milliseconds())
		}
		f.Close()
	}
}

// stamp makes a 160-byte mu-law payload carrying seq. Every byte is a code
// that survives a decode/encode round trip unchanged (anything but 0x7F).
func stamp(seq uint32) []byte {
	p := make([]byte, 160)
	for i := range p {
		p[i] = 0x55 // marker
	}
	for i := 0; i < 8; i++ {
		p[4+i] = 0x10 + byte(seq>>(28-4*i))&0x0F
	}
	return p
}

func unstamp(p []byte) (uint32, bool) {
	if len(p) != 160 || p[0] != 0x55 || p[3] != 0x55 || p[12] != 0x55 || p[159] != 0x55 {
		return 0, false
	}
	var seq uint32
	for i := 0; i < 8; i++ {
		b := p[4+i]
		if b < 0x10 || b > 0x1F {
			return 0, false
		}
		seq = seq<<4 | uint32(b-0x10)
	}
	return seq, true
}

func newUUID() string {
	b := make([]byte, 16)
	f, err := os.Open("/dev/urandom")
	check(err)
	defer f.Close()
	if _, err := f.Read(b); err != nil {
		check(err)
	}
	b[6] = b[6]&0x0F | 0x40
	b[8] = b[8]&0x3F | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func check(err error) {
	if err != nil {
		var re *phoneclient.RelayError
		if errors.As(err, &re) {
			fmt.Fprintln(os.Stderr, "relay error:", re)
		} else {
			fmt.Fprintln(os.Stderr, "error:", err)
		}
		os.Exit(1)
	}
}
