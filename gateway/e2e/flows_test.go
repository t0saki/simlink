package e2e

import (
	"encoding/base64"
	"net/http"
	"strings"
	"testing"
	"time"

	"simlink/gateway/internal/phoneclient"
	"simlink/gateway/internal/store"
)

// The flows below run unchanged in sealed mode (through the edge) and in
// plaintext LAN mode.

const peer = "+8613800138000"

// flowMessages: send an SMS (queued → sent, seen by the module and
// announced on the event stream), then receive a long message whose parts
// arrive in reverse order.
func flowMessages(t *testing.T, e *env, a *phone, ev *events) {
	body := "e2e outgoing " + randomHex(t, 4)
	e.forbid(body)
	var sent store.Message
	if err := a.do("POST", "/v1/messages", map[string]any{"to": "138 0013 8000", "body": body, "client_id": randomHex(t, 8)},
		http.StatusCreated).JSON(&sent); err != nil {
		t.Fatal(err)
	}
	if sent.Status != store.StatusQueued || sent.Peer != peer {
		t.Fatalf("new message: %+v", sent)
	}
	ev.next(t, "sync", 5*time.Second)
	eventually(t, 5*time.Second, "the module to send the message", func() bool {
		var st struct {
			Sent []struct{ To, Text string } `json:"sent"`
		}
		e.control("GET", "/admin/sim", nil, &st)
		for _, s := range st.Sent {
			if s.To == peer && s.Text == body {
				return true
			}
		}
		return false
	})
	eventually(t, 5*time.Second, "status sent", func() bool {
		return a.sync().messages[sent.ID].Status == store.StatusSent
	})

	// Three UCS-2 parts, delivered last part first.
	long := strings.Repeat("长短信重组测试，", 20) + randomHex(t, 4)
	e.forbid(long[len(long)-8:])
	var inj struct {
		Parts int `json:"parts"`
	}
	if code := e.control("POST", "/admin/sms", map[string]any{"from": peer, "body": long, "reverse": true}, &inj); code != 200 || inj.Parts < 3 {
		t.Fatalf("inject: %d, %d parts", code, inj.Parts)
	}
	ev.next(t, "sync", 5*time.Second)
	var got store.Message
	eventually(t, 5*time.Second, "the long message", func() bool {
		for _, m := range a.sync().messages {
			if m.Direction == store.DirIn && m.Peer == peer && strings.HasSuffix(m.Body, long[len(long)-8:]) {
				got = m
				return true
			}
		}
		return false
	})
	if got.Body != long {
		t.Fatalf("reassembled %q\nwant %q", got.Body, long)
	}
	e.waitPush("sms", got.ID, a.id())
}

// flowOutgoingCall: dial over the call channel, early states, echo audio,
// DTMF, then the far end hangs up.
func flowOutgoingCall(t *testing.T, e *env, a *phone) {
	c := a.call()
	id := newCallID(t)
	c.send(map[string]any{"t": "dial", "call_id": id, "to": peer, "codecs": []string{"pcmu"}})
	c.state("dialing", 5*time.Second)
	active := c.state("active", 10*time.Second)
	if active["codec"] != "pcmu" || active["call_id"] != id {
		t.Fatalf("active: %v", active)
	}
	c.checkEcho()
	c.send(map[string]any{"t": "dtmf", "digits": "12#"})
	eventually(t, 5*time.Second, "DTMF at the module", func() bool {
		var st struct {
			DTMF string `json:"dtmf"`
		}
		e.control("GET", "/admin/sim", nil, &st)
		return strings.Contains(st.DTMF, "12#")
	})
	var rec store.Call
	if code := e.control("POST", "/admin/calls/"+id+"/end", nil, &rec); code != 200 || rec.Result != store.ResultAnswered {
		t.Fatalf("remote hangup: %d %+v", code, rec)
	}
	if end := c.state("ended", 5*time.Second); end["result"] != store.ResultAnswered {
		t.Fatalf("ended: %v", end)
	}
	if code := c.waitClosed(5 * time.Second); code != 1000 {
		t.Fatalf("channel closed with %d, want 1000", code)
	}
	c.stopUplink()
	var got store.Call
	if err := a.do("GET", "/v1/calls/"+id, nil, 200).JSON(&got); err != nil {
		t.Fatal(err)
	}
	if got.Direction != store.DirOut || got.Result != store.ResultAnswered || got.AnswerTS == 0 {
		t.Fatalf("call record: %+v", got)
	}
	waitIdle(t, e)
}

// waitIdle waits until the module is free for the next call.
func waitIdle(t *testing.T, e *env) {
	t.Helper()
	eventually(t, 15*time.Second, "the module to be released", func() bool {
		var st statusJSON
		code, err := e.adminDo("GET", "/admin/status", nil, &st)
		return err == nil && code == 200 && st.CurrentCall == ""
	})
}

// ring starts an incoming call on the simulated module.
func ring(t *testing.T, e *env, seconds float64) store.Call {
	t.Helper()
	var rec store.Call
	if code := e.control("POST", "/admin/call", map[string]any{"from": peer, "ring_seconds": seconds}, &rec); code != 200 || rec.ID == "" {
		t.Fatalf("POST /admin/call: %d %+v", code, rec)
	}
	if rec.Direction != store.DirIn || rec.Peer != peer || !rec.Live() {
		t.Fatalf("incoming record: %+v", rec)
	}
	return rec
}

// flowIncomingCall: the VoIP push is attempted for every phone, each
// phone attaches; the first answers and talks (echo), the others are told
// answered_elsewhere, and the one that answered hangs up.
func flowIncomingCall(t *testing.T, e *env, answerer *phone, others ...*phone) {
	rec := ring(t, e, 30)
	for _, p := range append([]*phone{answerer}, others...) {
		if got := e.waitPush("call", rec.ID, p.id()); got["kind"] != "voip" {
			t.Fatalf("call push: %v", got)
		}
		var ready struct{ State string }
		if err := p.do("POST", "/v1/calls/"+rec.ID+"/ready", nil, 200).JSON(&ready); err != nil || ready.State != "ringing" {
			t.Fatalf("%s ready: %+v %v", p.name, ready, err)
		}
	}
	attach := func(p *phone) *call {
		c := p.call()
		c.send(map[string]any{"t": "attach", "call_id": rec.ID, "codecs": []string{"pcmu"}})
		c.state("ringing", 5*time.Second)
		return c
	}
	ca := attach(answerer)
	var co []*call
	for _, p := range others {
		co = append(co, attach(p))
	}
	ca.send(map[string]any{"t": "answer"})
	ca.state("active", 10*time.Second)
	for _, c := range co {
		if m := c.state("ended", 5*time.Second); m["result"] != "answered_elsewhere" {
			t.Fatalf("%s: %v, want answered_elsewhere", c.p.name, m)
		}
		c.waitClosed(5 * time.Second)
	}
	ca.checkEcho()
	ca.send(map[string]any{"t": "hangup", "reason": "normal"})
	ca.waitClosed(5 * time.Second)
	ca.stopUplink()
	var got store.Call
	if err := answerer.do("GET", "/v1/calls/"+rec.ID, nil, 200).JSON(&got); err != nil {
		t.Fatal(err)
	}
	if got.Result != store.ResultAnswered || got.AnswerTS == 0 {
		t.Fatalf("call record: %+v", got)
	}
	if st := e.sim(t); st.InCall {
		t.Fatal("the module still has a call")
	}
	waitIdle(t, e)
}

// flowMissedCall: nobody answers; the record ends missed and the
// missed-call alert goes out.
func flowMissedCall(t *testing.T, e *env, a *phone) {
	rec := ring(t, e, 0.5)
	eventually(t, 5*time.Second, "the call to end missed", func() bool {
		return a.sync().calls[rec.ID].Result == store.ResultMissed
	})
	e.waitPush("call_missed", rec.ID, a.id())
	waitIdle(t, e)
}

type simStatus struct {
	InCall bool `json:"in_call"`
	Online bool `json:"online"`
}

func (e *env) sim(t *testing.T) simStatus {
	t.Helper()
	var st simStatus
	if code := e.control("POST", "/admin/modem", map[string]any{}, &st); code != 200 {
		t.Fatalf("POST /admin/modem: %d", code)
	}
	return st
}

// checkLink verifies the parsed pairing link against the gateway.
func checkLink(t *testing.T, e *env, raw string, l phoneclient.PairingLink, sealed bool) {
	t.Helper()
	// One "=" per parameter: no base64 padding anywhere.
	want := 2
	if sealed {
		want = 3
	}
	if n := strings.Count(raw, "="); n != want || !strings.HasPrefix(raw, "simlink://pair?u=") {
		t.Fatalf("link shape: %d '=' in %s", n, raw)
	}
	var st statusJSON
	if _, err := e.adminDo("GET", "/admin/status", nil, &st); err != nil {
		t.Fatal(err)
	}
	if sealed {
		if l.HomeKey == nil || base64.RawURLEncoding.EncodeToString(l.HomeKey[:]) != st.HomeKey {
			t.Fatalf("k is not home's static key: %v vs %s", l.HomeKey, st.HomeKey)
		}
		if l.Root != "http://"+e.edgeAddr+"/a/"+e.phoneSecret {
			t.Fatal("u is not the phone root")
		}
		return
	}
	if l.HomeKey != nil || l.Root != e.lanURL {
		t.Fatalf("plaintext link: %+v", l)
	}
}
