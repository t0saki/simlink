package e2e

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"simlink/gateway/internal/audio"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/phoneclient"
	"simlink/gateway/internal/seal"
	"simlink/gateway/internal/store"
)

// phone is one paired app instance.
type phone struct {
	t    *testing.T
	e    *env
	c    *phoneclient.Client
	name string
	voip string
	apns string
}

func randomHex(t *testing.T, n int) string {
	t.Helper()
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(b)
}

// newPhone pairs a new device through "simlink-gateway pair".
func (e *env) newPhone(name string, extra ...string) *phone {
	e.t.Helper()
	_, l := e.pairingLink(extra...)
	return e.phoneFromLink(name, l)
}

// phoneFromLink pairs with a link and reports push tokens as the app does.
func (e *env) phoneFromLink(name string, l phoneclient.PairingLink) *phone {
	e.t.Helper()
	c, err := phoneclient.Pair(e.ctx, l, name, e.opts)
	if err != nil {
		e.t.Fatalf("pair %s: %v", name, err)
	}
	e.forbid(c.Credentials().Token)
	p := &phone{t: e.t, e: e, c: c, name: name, voip: randomHex(e.t, 32), apns: randomHex(e.t, 32)}
	e.forbid(p.voip, p.apns)
	// What the app reports after pairing (docs/api.md 2.3).
	p.do("PUT", "/v1/device", map[string]any{
		"name": name, "voip_token": p.voip, "apns_token": p.apns,
		"bundle_id": "com.example.simlink", "push_env": "sandbox", "app_version": "1.0",
	}, http.StatusNoContent)
	return p
}

func (p *phone) id() string { return p.c.Credentials().DeviceID }

// try sends one request and returns the (inner) response.
func (p *phone) try(method, path string, body any) (*phoneclient.Response, error) {
	var b []byte
	if body != nil {
		var err error
		if b, err = json.Marshal(body); err != nil {
			return nil, err
		}
	}
	return p.c.Do(p.e.ctx, method, path, b)
}

func (p *phone) do(method, path string, body any, want int) *phoneclient.Response {
	p.t.Helper()
	resp, err := p.try(method, path, body)
	if err != nil {
		p.t.Fatalf("%s: %s %s: %v", p.name, method, path, err)
	}
	if resp.Status != want {
		p.t.Fatalf("%s: %s %s: status %d, want %d: %s", p.name, method, path, resp.Status, want, resp.Body)
	}
	return resp
}

// db is what a full sync from "0" rebuilds.
type db struct {
	messages map[string]store.Message
	calls    map[string]store.Call
	next     string
}

func (p *phone) sync() db {
	p.t.Helper()
	d := db{messages: map[string]store.Message{}, calls: map[string]store.Call{}}
	since := "0"
	for {
		var page struct {
			Events []store.Change `json:"events"`
			Next   string         `json:"next"`
			More   bool           `json:"has_more"`
		}
		if err := p.do("GET", "/v1/sync?since="+since+"&limit=500", nil, 200).JSON(&page); err != nil {
			p.t.Fatal(err)
		}
		for _, ch := range page.Events {
			switch ch.Type {
			case store.ChangeMessageUpsert:
				var m store.Message
				if err := json.Unmarshal(ch.Data, &m); err != nil {
					p.t.Fatal(err)
				}
				d.messages[m.ID] = m
			case store.ChangeCallUpsert:
				var c store.Call
				if err := json.Unmarshal(ch.Data, &c); err != nil {
					p.t.Fatal(err)
				}
				d.calls[c.ID] = c
			}
		}
		d.next, since = page.Next, page.Next
		if !page.More {
			return d
		}
	}
}

// eventually retries cond until it holds.
func eventually(t *testing.T, d time.Duration, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(d)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

// events is an open event stream pumped into a channel.
type events struct {
	s    *phoneclient.EventStream
	ch   chan phoneclient.Event
	done chan error
}

func (p *phone) events() *events {
	p.t.Helper()
	s, err := p.c.Events(p.e.ctx)
	if err != nil {
		p.t.Fatalf("%s: events: %v", p.name, err)
	}
	ev := &events{s: s, ch: make(chan phoneclient.Event, 256), done: make(chan error, 1)}
	go func() {
		for {
			e, err := s.Next()
			if err != nil {
				ev.done <- err
				return
			}
			select {
			case ev.ch <- e:
			default: // a test that stopped reading
			}
		}
	}()
	p.t.Cleanup(func() { s.Close() })
	return ev
}

// next returns the next named event (skipping comments) within d.
func (ev *events) next(t *testing.T, name string, d time.Duration) phoneclient.Event {
	t.Helper()
	timeout := time.After(d)
	for {
		select {
		case e := <-ev.ch:
			if e.Name == name {
				return e
			}
		case err := <-ev.done:
			t.Fatalf("event stream ended while waiting for %q: %v", name, err)
		case <-timeout:
			t.Fatalf("no %q event within %v", name, d)
		}
	}
}

// ended waits for the stream to end.
func (ev *events) ended(t *testing.T, d time.Duration) {
	t.Helper()
	select {
	case <-ev.done:
	case <-time.After(d):
		t.Fatalf("event stream still open after %v", d)
	}
}

// --- call channel ---

// call is one call channel from the phone's side. A reader goroutine
// sorts incoming messages into control messages and timestamped audio.
type call struct {
	t      *testing.T
	p      *phone
	cc     *phoneclient.CallConn
	ctl    chan map[string]any
	audio  chan rxFrame
	closed chan struct{}
	err    error

	sendMu sync.Mutex
	seq    uint32
	stop   chan struct{}
	upDone chan struct{}
}

type rxFrame struct {
	at  time.Time
	rms float64
}

func (p *phone) call() *call {
	p.t.Helper()
	ctx, cancel := context.WithTimeout(p.e.ctx, 10*time.Second)
	defer cancel()
	cc, err := p.c.Call(ctx)
	if err != nil {
		p.t.Fatalf("%s: call channel: %v", p.name, err)
	}
	c := &call{t: p.t, p: p, cc: cc, ctl: make(chan map[string]any, 64), audio: make(chan rxFrame, 2048),
		closed: make(chan struct{})}
	go c.read()
	p.t.Cleanup(func() {
		c.stopUplink()
		_ = cc.Close(1000, "")
	})
	return c
}

func (c *call) read() {
	defer close(c.closed)
	for {
		b, err := c.cc.Recv(c.p.e.ctx)
		if err != nil {
			c.err = err
			return
		}
		m, err := seal.DecodeCallMessage(b)
		if err != nil {
			c.err = err
			return
		}
		switch m.Type {
		case seal.CallControl:
			var v map[string]any
			if err := json.Unmarshal(m.Control, &v); err != nil {
				c.err = err
				return
			}
			c.ctl <- v
		case seal.CallAudio:
			select {
			case c.audio <- rxFrame{at: time.Now(), rms: rms(m.Audio)}:
			default:
			}
		}
	}
}

func rms(pcmu []byte) float64 {
	var sum float64
	for _, b := range pcmu {
		v := float64(audio.Decode(b))
		sum += v * v
	}
	return math.Sqrt(sum / float64(max(len(pcmu), 1)))
}

func (c *call) send(v map[string]any) {
	c.t.Helper()
	b, err := seal.MarshalControl(v)
	if err != nil {
		c.t.Fatal(err)
	}
	c.sendMu.Lock()
	defer c.sendMu.Unlock()
	if err := c.cc.Send(c.p.e.ctx, b); err != nil {
		c.t.Fatalf("%s: send %v: %v", c.p.name, v["t"], err)
	}
}

// state waits for a state message with the given state, failing on an
// error message or a closed channel.
func (c *call) state(want string, d time.Duration) map[string]any {
	c.t.Helper()
	timeout := time.After(d)
	var seen []string
	for {
		select {
		case m := <-c.ctl:
			switch m["t"] {
			case "state":
				seen = append(seen, fmt.Sprint(m["state"]))
				if m["state"] == want {
					return m
				}
			case "error":
				c.t.Fatalf("%s: got error %v waiting for state %s", c.p.name, m["code"], want)
			}
		case <-c.closed:
			// The reader queues every control message before it closes.
			select {
			case m := <-c.ctl:
				c.ctl <- m
				continue
			default:
			}
			c.t.Fatalf("%s: channel closed (%v, code %d) waiting for state %s; saw %v",
				c.p.name, c.err, phoneclient.CloseCode(c.err), want, seen)
		case <-timeout:
			c.t.Fatalf("%s: no state %s within %v; saw %v", c.p.name, want, d, seen)
		}
	}
}

// waitClosed waits for home to close the channel and returns the code.
func (c *call) waitClosed(d time.Duration) int {
	c.t.Helper()
	select {
	case <-c.closed:
		return phoneclient.CloseCode(c.err)
	case <-time.After(d):
		c.t.Fatalf("%s: call channel still open after %v", c.p.name, d)
		return 0
	}
}

func silenceFrame() []byte {
	b := make([]byte, audio.FrameBytes)
	for i := range b {
		b[i] = audio.Silence
	}
	return b
}

func toneFrame(n int) []byte {
	var f modem.Frame
	for i := range f {
		f[i] = int16(8000 * math.Sin(2*math.Pi*1000*float64(n*len(f)+i)/8000))
	}
	return audio.EncodeFrame(nil, &f)
}

// startUplink sends one frame every 20 ms, as the app's audio unit does:
// frames [toneFrom, toneTo) carry a 1 kHz tone, the rest is silence. It
// returns the time the first tone frame went out.
func (c *call) startUplink(toneFrom, toneTo int) <-chan time.Time {
	c.stop, c.upDone = make(chan struct{}), make(chan struct{})
	first := make(chan time.Time, 1)
	go func() {
		defer close(c.upDone)
		tick := time.NewTicker(20 * time.Millisecond)
		defer tick.Stop()
		for n := 0; ; n++ {
			frame := silenceFrame()
			if n >= toneFrom && n < toneTo {
				frame = toneFrame(n)
			}
			c.sendMu.Lock()
			err := c.cc.Send(c.p.e.ctx, seal.EncodeAudio(c.seq, frame))
			c.seq++
			c.sendMu.Unlock()
			if err != nil {
				return
			}
			if n == toneFrom {
				first <- time.Now()
			}
			select {
			case <-c.stop:
				return
			case <-tick.C:
			}
		}
	}()
	return first
}

func (c *call) stopUplink() {
	if c.stop == nil {
		return
	}
	select {
	case <-c.stop:
	default:
		close(c.stop)
	}
	<-c.upDone
}

// drainAudio discards downlink frames received so far.
func (c *call) drainAudio() {
	for {
		select {
		case <-c.audio:
		default:
			return
		}
	}
}

// checkEcho sends a one-second tone and requires it back from the
// simulated far end (echo mode, one second later) with real energy, and
// silence before it.
func (c *call) checkEcho() {
	c.t.Helper()
	c.drainAudio()
	const toneFrom, toneTo = 15, 65 // 300 ms of silence, then 1 s of tone
	firstTone := c.startUplink(toneFrom, toneTo)
	var t0 time.Time
	select {
	case t0 = <-firstTone:
	case <-time.After(5 * time.Second):
		c.t.Fatal("uplink did not start")
	}
	var firstLoud time.Time
	loud := 0
	deadline := time.After(4 * time.Second)
	for loud < 40 {
		select {
		case f := <-c.audio:
			if f.rms < 2000 {
				continue
			}
			if f.at.Before(t0.Add(500 * time.Millisecond)) {
				c.t.Fatalf("loud downlink %v after the tone started: not an echo", f.at.Sub(t0))
			}
			if loud == 0 {
				firstLoud = f.at
			}
			loud++
		case <-c.closed:
			c.t.Fatalf("channel closed during the echo check: %v", c.err)
		case <-deadline:
			c.t.Fatalf("only %d loud downlink frames came back", loud)
		}
	}
	delay := firstLoud.Sub(t0)
	if delay < 700*time.Millisecond || delay > 2500*time.Millisecond {
		c.t.Fatalf("echo came back after %v, want about 1 s", delay)
	}
	c.t.Logf("%s: echo after %v, %d loud frames", c.p.name, delay.Round(time.Millisecond), loud)
}

// pushes returns the push results recorded by the gateway for a ref.
func (e *env) pushes(typ, ref string) []map[string]any {
	e.t.Helper()
	var res struct {
		APNs   string           `json:"apns"`
		Pushes []map[string]any `json:"pushes"`
	}
	if code := e.control("GET", "/admin/pushes", nil, &res); code != 200 {
		e.t.Fatalf("GET /admin/pushes: %d", code)
	}
	var out []map[string]any
	for _, p := range res.Pushes {
		if p["type"] == typ && p["ref"] == ref {
			out = append(out, p)
		}
	}
	return out
}

// waitPush waits for a dry-run push of a type to a device.
func (e *env) waitPush(typ, ref, deviceID string) map[string]any {
	e.t.Helper()
	var found map[string]any
	eventually(e.t, 5*time.Second, fmt.Sprintf("%s push for %s", typ, deviceID), func() bool {
		for _, p := range e.pushes(typ, ref) {
			if p["device_id"] == deviceID {
				found = p
				return true
			}
		}
		return false
	})
	if found["outcome"] != "dry-run" {
		e.t.Fatalf("%s push to %s: %v", typ, deviceID, found)
	}
	if tok, _ := found["token"].(string); len(tok) > 16 || !strings.Contains(tok, "…") {
		e.t.Fatalf("push record token not masked: %q", tok)
	}
	return found
}

func newCallID(t *testing.T) string {
	b := randomHex(t, 16)
	return b[0:8] + "-" + b[8:12] + "-4" + b[13:16] + "-a" + b[17:20] + "-" + b[20:32]
}
