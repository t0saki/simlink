package push

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"
)

// memClaims is an in-memory VoIPClaimer; sharing one between two senders
// stands in for the durable store surviving a restart.
type memClaims struct {
	mu     sync.Mutex
	claims map[string]bool
	err    error
	calls  int
}

func (m *memClaims) ClaimVoIP(_ context.Context, callID, deviceID string) (bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.calls++
	if m.err != nil {
		return false, m.err
	}
	if m.claims == nil {
		m.claims = map[string]bool{}
	}
	k := callID + "/" + deviceID
	if m.claims[k] {
		return false, nil
	}
	m.claims[k] = true
	return true, nil
}

type removal struct {
	Device string
	Kind   Kind
	Token  string
}

type memTokens struct {
	mu      sync.Mutex
	removed []removal
}

func (m *memTokens) RemoveToken(_ context.Context, deviceID string, kind Kind, token string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.removed = append(m.removed, removal{deviceID, kind, token})
	return nil
}

func (m *memTokens) list() []removal {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]removal(nil), m.removed...)
}

// deliveries collects OnDelivery reports.
type deliveries struct {
	mu   sync.Mutex
	list []Delivery
}

func (d *deliveries) add(x Delivery) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.list = append(d.list, x)
}

func (d *deliveries) all() []Delivery {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]Delivery(nil), d.list...)
}

func (d *deliveries) byDevice() map[string]Delivery {
	m := map[string]Delivery{}
	for _, x := range d.all() {
		m[x.DeviceID] = x
	}
	return m
}

type senderEnv struct {
	srv    *fakeAPNs
	sender *Sender
	claims *memClaims
	tokens *memTokens
	got    *deliveries
	logs   *logBuffer
}

func newSenderEnv(t *testing.T, mutate func(*SenderConfig), script ...response) *senderEnv {
	t.Helper()
	e := &senderEnv{srv: newFakeAPNs(t, script...), claims: &memClaims{}, tokens: &memTokens{}, got: &deliveries{}, logs: &logBuffer{}}
	client, _ := newTestClient(t, e.srv, func(cfg *ClientConfig) { cfg.Logger = e.logs.logger() })
	cfg := SenderConfig{Client: client, Tokens: e.tokens, Claims: e.claims, Logger: e.logs.logger(), OnDelivery: e.got.add}
	if mutate != nil {
		mutate(&cfg)
	}
	s, err := NewSender(cfg)
	if err != nil {
		t.Fatal(err)
	}
	e.sender = s
	t.Cleanup(func() { _ = s.Close(context.Background()) })
	return e
}

func (e *senderEnv) close(t *testing.T) {
	t.Helper()
	if err := e.sender.Close(context.Background()); err != nil {
		t.Fatal(err)
	}
}

var testCall = IncomingCall{CallID: "c26eaee3-2404-4c2c-be39-a44bc0f511a8", From: "+8613800138000", TS: 1797741308023}

func device(id, apns, voip string) Device {
	return Device{ID: id, APNsToken: apns, VoIPToken: voip, PushEnv: "sandbox", BundleID: "com.example.simlink", PushKey: vectorKey()}
}

func TestSendIncomingCall(t *testing.T) {
	e := newSenderEnv(t, nil)
	devices := []Device{device("d1", "", tokA), device("d2", tokB, ""), device("d3", "", tokC)}
	devices[2].PushEnv = "production"
	if err := e.sender.SendIncomingCall(context.Background(), testCall, devices); err != nil {
		t.Fatal(err)
	}
	e.close(t)

	reqs := e.srv.requests()
	if len(reqs) != 2 {
		t.Fatalf("%d requests, want 2 (d2 has no VoIP token)", len(reqs))
	}
	paths := map[string]bool{}
	for _, r := range reqs {
		paths[r.Path] = true
		if r.Header.Get("apns-push-type") != "voip" || r.Header.Get("apns-collapse-id") != testCall.CallID ||
			r.Header.Get("apns-expiration") != "0" || r.Header.Get("apns-topic") != "com.example.simlink.voip" {
			t.Errorf("headers %v", r.Header)
		}
		want, _ := VoIPPayload(testCall)
		if string(r.Body) != string(want) {
			t.Errorf("body %s", r.Body)
		}
	}
	if !paths["/3/device/"+tokA] || !paths["/3/device/"+tokC] {
		t.Fatalf("paths %v", paths)
	}
	got := e.got.byDevice()
	if got["d2"].Skipped != "no voip_token" || got["d1"].Result.Outcome != OutcomeSent || got["d3"].Env != Production {
		t.Fatalf("deliveries %+v", got)
	}
	assertNoSecrets(t, e.logs.String(), tokA, tokB, tokC, testCall.From)
}

func TestVoIPAtMostOnceAcrossRestart(t *testing.T) {
	e := newSenderEnv(t, nil)
	devs := []Device{device("d1", "", tokA)}
	ctx := context.Background()
	for range 3 {
		if err := e.sender.SendIncomingCall(ctx, testCall, devs); err != nil {
			t.Fatal(err)
		}
	}
	e.close(t)

	// "Restart": a new sender and client, same durable claims.
	e2 := newSenderEnv(t, nil)
	e2.claims = e.claims
	client, _ := newTestClient(t, e2.srv)
	s2, err := NewSender(SenderConfig{Client: client, Tokens: e2.tokens, Claims: e.claims, OnDelivery: e2.got.add})
	if err != nil {
		t.Fatal(err)
	}
	if err := s2.SendIncomingCall(ctx, testCall, devs); err != nil {
		t.Fatal(err)
	}
	if err := s2.Close(ctx); err != nil {
		t.Fatal(err)
	}
	if n := len(e.srv.requests()) + len(e2.srv.requests()); n != 1 {
		t.Fatalf("%d VoIP pushes for one call and device, want 1", n)
	}
	var dupes int
	for _, d := range append(e.got.all(), e2.got.all()...) {
		if d.Skipped == "already pushed for this call" {
			dupes++
		}
	}
	if dupes != 3 {
		t.Fatalf("%d duplicates reported, want 3", dupes)
	}
}

func TestVoIPNeverRetried(t *testing.T) {
	for _, r := range []response{{Status: 503, Reason: "ServiceUnavailable"}, {Status: 429, Reason: "TooManyRequests"}, {Abort: true}} {
		e := newSenderEnv(t, nil, r)
		if err := e.sender.SendIncomingCall(context.Background(), testCall, []Device{device("d1", "", tokA)}); err != nil {
			t.Fatal(err)
		}
		e.close(t)
		d := e.got.byDevice()["d1"]
		if len(e.srv.requests()) != 1 || d.Result.Attempts != 1 || d.Result.Outcome != OutcomeTransient {
			t.Fatalf("%+v: %d requests, delivery %+v", r, len(e.srv.requests()), d)
		}
	}
}

func TestVoIPDedupeStoreFailureSendsNothing(t *testing.T) {
	e := newSenderEnv(t, nil)
	e.claims.err = errors.New("disk full")
	if err := e.sender.SendIncomingCall(context.Background(), testCall, []Device{device("d1", "", tokA)}); err != nil {
		t.Fatal(err)
	}
	e.close(t)
	if len(e.srv.requests()) != 0 || !strings.HasPrefix(e.got.byDevice()["d1"].Skipped, "dedupe store failed") {
		t.Fatalf("requests %d, delivery %+v", len(e.srv.requests()), e.got.byDevice()["d1"])
	}
}

func TestVoIPInvalidDeviceNotClaimed(t *testing.T) {
	e := newSenderEnv(t, nil)
	bad := device("d1", "", "NOT-HEX-TOKEN-0000000000")
	noBundle := device("d2", "", tokB)
	noBundle.BundleID = ""
	if err := e.sender.SendIncomingCall(context.Background(), testCall, []Device{bad, noBundle}); err != nil {
		t.Fatal(err)
	}
	e.close(t)
	if e.claims.calls != 0 || len(e.srv.requests()) != 0 {
		t.Fatalf("claims %d requests %d", e.claims.calls, len(e.srv.requests()))
	}
	for id, d := range e.got.byDevice() {
		if d.Skipped == "" {
			t.Errorf("%s not skipped: %+v", id, d)
		}
	}
}

func TestDefaultBundleAndEnvOverride(t *testing.T) {
	e := newSenderEnv(t, func(c *SenderConfig) {
		c.DefaultBundleID = "com.example.fallback"
		c.EnvOverride = Production
	})
	d := device("d1", tokA, "")
	d.BundleID = ""
	if err := e.sender.SendSMS(context.Background(), vectorMessage, d, 1); err != nil {
		t.Fatal(err)
	}
	e.close(t)
	reqs := e.srv.requests()
	if len(reqs) != 1 || reqs[0].Header.Get("apns-topic") != "com.example.fallback" || e.got.byDevice()["d1"].Env != Production {
		t.Fatalf("requests %v deliveries %+v", reqs, e.got.all())
	}
}

func TestStaleVoIPDropped(t *testing.T) {
	// Every reading of this clock is 20s after the previous one, so the job
	// looks as if it waited 20s in the queue.
	var mu sync.Mutex
	now := time.Unix(1797741308, 0)
	clock := func() time.Time {
		mu.Lock()
		defer mu.Unlock()
		now = now.Add(20 * time.Second)
		return now
	}
	e := newSenderEnv(t, func(c *SenderConfig) { c.Clock = clock })
	if err := e.sender.SendIncomingCall(context.Background(), testCall, []Device{device("d1", "", tokA)}); err != nil {
		t.Fatal(err)
	}
	e.close(t)
	d := e.got.byDevice()["d1"]
	if len(e.srv.requests()) != 0 || e.claims.calls != 0 || !strings.Contains(d.Skipped, "in queue") {
		t.Fatalf("stale push: requests %d claims %d delivery %+v", len(e.srv.requests()), e.claims.calls, d)
	}
}

func TestSendSMSEndToEnd(t *testing.T) {
	e := newSenderEnv(t, nil)
	msg := SMS{ID: "m_27ad30b935f857ee", Peer: "+8613800138000", Body: "验证码 482913 <&>", TS: 1797741312987}
	if err := e.sender.SendSMS(context.Background(), msg, device("d1", tokA, tokB), 7); err != nil {
		t.Fatal(err)
	}
	e.close(t)
	reqs := e.srv.requests()
	if len(reqs) != 1 {
		t.Fatalf("%d requests", len(reqs))
	}
	r := reqs[0]
	if r.Path != "/3/device/"+tokA || r.Header.Get("apns-push-type") != "alert" || r.Header.Get("apns-topic") != "com.example.simlink" ||
		r.Header.Get("apns-collapse-id") != "" || r.Header.Get("apns-priority") != "10" {
		t.Fatalf("request %s %v", r.Path, r.Header)
	}
	var p struct {
		APS struct {
			Alert          map[string]string `json:"alert"`
			MutableContent int               `json:"mutable-content"`
			Sound          string            `json:"sound"`
			Badge          int               `json:"badge"`
			ThreadID       string            `json:"thread-id"`
		} `json:"aps"`
		V    int    `json:"v"`
		Type string `json:"type"`
		ID   string `json:"id"`
		Enc  string `json:"enc"`
	}
	if err := json.Unmarshal(r.Body, &p); err != nil {
		t.Fatal(err)
	}
	if p.APS.Alert["title-loc-key"] != "PUSH_SMS_TITLE" || p.APS.Alert["loc-key"] != "PUSH_SMS_BODY" || len(p.APS.Alert) != 2 ||
		p.APS.MutableContent != 1 || p.APS.Sound != "default" || p.APS.Badge != 7 || p.APS.ThreadID != "eee9810e7b839a5c" ||
		p.V != 1 || p.Type != "sms" || p.ID != msg.ID {
		t.Fatalf("payload %s", r.Body)
	}
	var plain map[string]any
	if err := json.Unmarshal(openEnc(t, vectorKey(), p.Enc), &plain); err != nil {
		t.Fatal(err)
	}
	if plain["title"] != msg.Peer || plain["body"] != msg.Body || plain["peer"] != msg.Peer || plain["id"] != msg.ID ||
		plain["ts"] != float64(msg.TS) {
		t.Fatalf("plaintext %v", plain)
	}
	assertNoSecrets(t, e.logs.String(), tokA, tokB, msg.Peer, "482913")
}

func TestSendMissedCallEndToEnd(t *testing.T) {
	e := newSenderEnv(t, nil)
	call := MissedCall{CallID: "dc8ea890-9f25-46c2-bb8c-ee4b9e75f833", Peer: "+862158881234", StartTS: 1797741300000}
	if err := e.sender.SendMissedCall(context.Background(), call, device("d1", tokA, ""), 4); err != nil {
		t.Fatal(err)
	}
	e.close(t)
	reqs := e.srv.requests()
	if len(reqs) != 1 || reqs[0].Header.Get("apns-push-type") != "alert" {
		t.Fatalf("requests %v", reqs)
	}
	var p struct {
		Type, CallID, Enc string
	}
	_ = json.Unmarshal(reqs[0].Body, &struct {
		Type   *string `json:"type"`
		CallID *string `json:"call_id"`
		Enc    *string `json:"enc"`
	}{&p.Type, &p.CallID, &p.Enc})
	if p.Type != "call_missed" || p.CallID != call.CallID {
		t.Fatalf("payload %s", reqs[0].Body)
	}
	var plain map[string]any
	_ = json.Unmarshal(openEnc(t, vectorKey(), p.Enc), &plain)
	if plain["body"] != call.Peer || plain["id"] != call.CallID {
		t.Fatalf("plaintext %v", plain)
	}
	assertNoSecrets(t, e.logs.String(), tokA, call.Peer)
}

func TestDeadTokensRemoved(t *testing.T) {
	tests := []struct {
		name   string
		resp   response
		send   func(*Sender) error
		want   removal
		remove bool
	}{
		{"alert 410", response{Status: 410, Reason: "Unregistered"},
			func(s *Sender) error {
				return s.SendSMS(context.Background(), vectorMessage, device("d1", tokA, tokB), 1)
			},
			removal{"d1", KindAlert, tokA}, true},
		{"voip BadDeviceToken", response{Status: 400, Reason: "BadDeviceToken"},
			func(s *Sender) error {
				return s.SendIncomingCall(context.Background(), testCall, []Device{device("d1", tokA, tokB)})
			},
			removal{"d1", KindVoIP, tokB}, true},
		{"topic error keeps token", response{Status: 400, Reason: "DeviceTokenNotForTopic"},
			func(s *Sender) error {
				return s.SendSMS(context.Background(), vectorMessage, device("d1", tokA, ""), 1)
			},
			removal{}, false},
		{"server error keeps token", response{Status: 500},
			func(s *Sender) error {
				return s.SendMissedCall(context.Background(), MissedCall{CallID: "c1", Peer: "10086"}, device("d1", tokA, ""), 1)
			},
			removal{}, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			// Every attempt gets the same answer.
			e := newSenderEnv(t, nil, tt.resp, tt.resp, tt.resp)
			if err := tt.send(e.sender); err != nil {
				t.Fatal(err)
			}
			e.close(t)
			got := e.tokens.list()
			if !tt.remove {
				if len(got) != 0 {
					t.Fatalf("removed %v", got)
				}
				return
			}
			if len(got) != 1 || got[0] != tt.want || !e.got.byDevice()["d1"].TokenRemoved {
				t.Fatalf("removed %v, want %v", got, tt.want)
			}
			assertNoSecrets(t, e.logs.String(), tokA, tokB)
		})
	}
}

func TestSenderInputErrors(t *testing.T) {
	e := newSenderEnv(t, nil)
	ctx := context.Background()
	if err := e.sender.SendIncomingCall(ctx, IncomingCall{}, []Device{device("d1", "", tokA)}); err == nil {
		t.Error("empty call id accepted")
	}
	if err := e.sender.SendSMS(ctx, SMS{Peer: "1"}, device("d1", tokA, ""), 1); err == nil {
		t.Error("empty message id accepted")
	}
	short := device("d1", tokA, "")
	short.PushKey = short.PushKey[:8]
	if err := e.sender.SendSMS(ctx, vectorMessage, short, 1); err == nil {
		t.Error("short push key accepted")
	}
	if err := e.sender.SendMissedCall(ctx, MissedCall{}, device("d1", tokA, ""), 1); err == nil {
		t.Error("empty call id accepted")
	}
	// No token is a skip, not an error.
	if err := e.sender.SendSMS(ctx, vectorMessage, device("d1", "", ""), 1); err != nil {
		t.Error(err)
	}
	if _, err := NewSender(SenderConfig{}); err == nil {
		t.Error("NewSender without dependencies accepted")
	}
}

func TestVoIPNotBlockedByAlerts(t *testing.T) {
	release := make(chan struct{})
	// The single general worker is stuck on an alert; the dedicated VoIP
	// worker must still get the call push out.
	e := newSenderEnv(t, func(c *SenderConfig) { c.Workers = 1 }, response{Wait: release})
	e.srv.mu.Lock()
	e.srv.reachedC = make(chan struct{}, 10)
	e.srv.mu.Unlock()
	ctx := context.Background()
	if err := e.sender.SendSMS(ctx, vectorMessage, device("d1", tokA, ""), 1); err != nil {
		t.Fatal(err)
	}
	<-e.srv.reachedC // the alert is in flight and held
	if err := e.sender.SendIncomingCall(ctx, testCall, []Device{device("d2", "", tokB)}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-e.srv.reachedC:
	case <-time.After(5 * time.Second):
		t.Fatal("VoIP push waited behind a stuck alert")
	}
	close(release)
	e.close(t)
}

func TestQueueFullAndClosed(t *testing.T) {
	release := make(chan struct{})
	e := newSenderEnv(t, func(c *SenderConfig) {
		c.Workers, c.QueueSize, c.EnqueueTimeout = 1, 1, 20*time.Millisecond
	}, response{Wait: release})
	e.srv.mu.Lock()
	e.srv.reachedC = make(chan struct{}, 10)
	e.srv.mu.Unlock()
	ctx := context.Background()
	dev := device("d1", tokA, "")
	if err := e.sender.SendSMS(ctx, vectorMessage, dev, 1); err != nil {
		t.Fatal(err)
	}
	<-e.srv.reachedC // worker busy
	if err := e.sender.SendSMS(ctx, vectorMessage, dev, 1); err != nil {
		t.Fatal(err) // fills the queue
	}
	start := time.Now()
	if err := e.sender.SendSMS(ctx, vectorMessage, dev, 1); !errors.Is(err, ErrQueueFull) {
		t.Fatalf("err = %v, want ErrQueueFull", err)
	}
	if time.Since(start) > 2*time.Second {
		t.Fatal("enqueue blocked too long")
	}
	cctx, cancel := context.WithCancel(ctx)
	cancel()
	if err := e.sender.SendSMS(cctx, vectorMessage, dev, 1); !errors.Is(err, context.Canceled) && !errors.Is(err, ErrQueueFull) {
		t.Fatalf("cancelled ctx: err = %v", err)
	}
	close(release)
	e.close(t)
	if got := len(e.srv.requests()); got != 2 {
		t.Fatalf("%d requests, want the 2 queued ones drained", got)
	}
	if err := e.sender.SendSMS(ctx, vectorMessage, dev, 1); !errors.Is(err, ErrClosed) {
		t.Fatalf("after close: err = %v", err)
	}
	if err := e.sender.SendIncomingCall(ctx, testCall, []Device{device("d1", "", tokA)}); !errors.Is(err, ErrClosed) {
		t.Fatalf("after close: err = %v", err)
	}
}

func TestCloseDeadlineCancelsInFlight(t *testing.T) {
	block := make(chan struct{}) // never released: the request only ends by cancellation
	e := newSenderEnv(t, func(c *SenderConfig) { c.Workers = 1 }, response{Wait: block})
	e.srv.mu.Lock()
	e.srv.reachedC = make(chan struct{}, 10)
	e.srv.mu.Unlock()
	ctx := context.Background()
	dev := device("d1", tokA, "")
	for range 3 {
		if err := e.sender.SendSMS(ctx, vectorMessage, dev, 1); err != nil {
			t.Fatal(err)
		}
	}
	<-e.srv.reachedC
	cctx, cancel := context.WithTimeout(ctx, 50*time.Millisecond)
	defer cancel()
	start := time.Now()
	if err := e.sender.Close(cctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("Close = %v", err)
	}
	if time.Since(start) > 5*time.Second {
		t.Fatal("Close did not cancel the in-flight request")
	}
	var skipped int
	for _, d := range e.got.all() {
		if d.Skipped == "sender closed" {
			skipped++
		}
	}
	if len(e.got.all()) != 3 || skipped != 2 {
		t.Fatalf("deliveries %+v", e.got.all())
	}
}

func TestSenderDryRun(t *testing.T) {
	srv := newFakeAPNs(t)
	var logs logBuffer
	client, err := NewClient(ClientConfig{DryRun: true, SandboxURL: srv.URL, ProductionURL: srv.URL, Logger: logs.logger()})
	if err != nil {
		t.Fatal(err)
	}
	got := &deliveries{}
	s, err := NewSender(SenderConfig{Client: client, Tokens: &memTokens{}, Claims: &memClaims{}, Logger: logs.logger(), OnDelivery: got.add})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	_ = s.SendIncomingCall(ctx, testCall, []Device{device("d1", tokA, tokB)})
	_ = s.SendSMS(ctx, vectorMessage, device("d1", tokA, tokB), 2)
	_ = s.SendMissedCall(ctx, MissedCall{CallID: "c1", Peer: "+862158881234"}, device("d1", tokA, tokB), 3)
	if err := s.Close(ctx); err != nil {
		t.Fatal(err)
	}
	if len(srv.requests()) != 0 {
		t.Fatal("dry-run sent requests")
	}
	all := got.all()
	if len(all) != 3 {
		t.Fatalf("deliveries %+v", all)
	}
	for _, d := range all {
		if d.Result.Outcome != OutcomeDryRun {
			t.Fatalf("delivery %+v", d)
		}
	}
	assertNoSecrets(t, logs.String(), tokA, tokB, testCall.From, "+862158881234", "95588\"", "482913")
}

// An alert that is retried must not land after a newer alert for the same
// device: the newer one carries the current badge.
func TestAlertsForOneDeviceStayInOrder(t *testing.T) {
	srv := newFakeAPNs(t, response{Status: 503, Reason: "ServiceUnavailable"})
	srv.mu.Lock()
	srv.reachedC = make(chan struct{}, 10)
	srv.mu.Unlock()
	client, _ := newTestClient(t, srv, func(c *ClientConfig) { c.RetryBaseDelay = 200 * time.Millisecond })
	s, err := NewSender(SenderConfig{Client: client, Tokens: &memTokens{}, Claims: &memClaims{}, Workers: 4})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	dev := device("d1", tokA, "")
	if err := s.SendSMS(ctx, vectorMessage, dev, 1); err != nil {
		t.Fatal(err)
	}
	<-srv.reachedC // badge 1 got the 503 and will be retried
	if err := s.SendSMS(ctx, vectorMessage, dev, 2); err != nil {
		t.Fatal(err)
	}
	if err := s.Close(ctx); err != nil {
		t.Fatal(err)
	}
	var badges []int
	for _, r := range srv.requests() {
		var p struct {
			APS struct {
				Badge int `json:"badge"`
			} `json:"aps"`
		}
		if err := json.Unmarshal(r.Body, &p); err != nil {
			t.Fatal(err)
		}
		badges = append(badges, p.APS.Badge)
	}
	if len(badges) != 3 || badges[len(badges)-1] != 2 {
		t.Errorf("badges in request order %v: the last one must be 2", badges)
	}
}
