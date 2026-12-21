package httpapi_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/core/coretest"
	"simlink/gateway/internal/httpapi"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/pdu"
	"simlink/gateway/internal/store"
)

type fixture struct {
	t     *testing.T
	ctx   context.Context
	svc   *core.Service
	st    *store.Store
	mdm   *coretest.Modem
	srv   *httptest.Server
	admin *httptest.Server
	token string
	devID string
	calls *fakeCalls
}

type fakeCalls struct {
	mu      sync.Mutex
	readies []string
}

func (f *fakeCalls) Ready(ctx context.Context, dev, id string) (string, string, error) {
	f.mu.Lock()
	f.readies = append(f.readies, dev+"/"+id)
	f.mu.Unlock()
	return "ringing", "", nil
}
func (f *fakeCalls) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.readies)
}

func (f *fakeCalls) Reject(ctx context.Context, dev, id string) error { return nil }
func (f *fakeCalls) Hangup(ctx context.Context, dev, id string) error { return nil }

func newFixture(t *testing.T, cfg core.Config, opts httpapi.Options) *fixture {
	t.Helper()
	ctx := context.Background()
	st, err := store.Open(ctx, ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	mdm := coretest.NewModem()
	fc := &fakeCalls{}
	svc, err := core.New(ctx, core.Deps{Store: st, Modem: mdm, Calls: fc}, cfg)
	if err != nil {
		t.Fatal(err)
	}
	runCtx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() { svc.Run(runCtx); close(done) }()
	f := &fixture{t: t, ctx: ctx, svc: svc, st: st, mdm: mdm, calls: fc}
	f.srv = httptest.NewServer(httpapi.New(svc, opts))
	f.admin = httptest.NewServer(httpapi.NewAdmin(svc, nil))
	t.Cleanup(func() {
		f.srv.CloseClientConnections()
		f.srv.Close()
		f.admin.Close()
		cancel()
		<-done
		st.Close()
	})
	return f
}

// paired creates a fixture with one paired device, through the HTTP API.
func paired(t *testing.T) *fixture {
	f := newFixture(t, core.Config{}, httpapi.Options{})
	f.token, f.devID = f.pairHTTP("integration")
	return f
}

func (f *fixture) pairHTTP(name string) (string, string) {
	f.t.Helper()
	var code struct {
		Code      string `json:"code"`
		ExpiresTS int64  `json:"expires_ts"`
	}
	f.doURL(f.admin.URL, "POST", "/admin/pairing-code", "", nil, http.StatusCreated, &code)
	var res core.PairResult
	f.do("POST", "/v1/pair", "", map[string]any{"code": code.Code, "device_name": name}, http.StatusOK, &res)
	return res.Token, res.DeviceID
}

func (f *fixture) do(method, path, token string, body any, want int, out any) http.Header {
	f.t.Helper()
	return f.doURL(f.srv.URL, method, path, token, body, want, out)
}

func (f *fixture) doURL(base, method, path, token string, body any, want int, out any) http.Header {
	f.t.Helper()
	var rd io.Reader
	switch b := body.(type) {
	case nil:
	case string:
		rd = strings.NewReader(b)
	default:
		raw, _ := json.Marshal(b)
		rd = bytes.NewReader(raw)
	}
	req, _ := http.NewRequest(method, base+path, rd)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if rd != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		f.t.Fatal(err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != want {
		f.t.Fatalf("%s %s: status %d, want %d: %s", method, path, resp.StatusCode, want, raw)
	}
	if want == http.StatusNoContent && len(raw) != 0 {
		f.t.Errorf("%s %s: 204 with a body", method, path)
	}
	if out != nil {
		if err := json.Unmarshal(raw, out); err != nil {
			f.t.Fatalf("%s %s: decode %s: %v", method, path, raw, err)
		}
	}
	return resp.Header
}

type apiError struct {
	Error struct {
		Code    string         `json:"code"`
		Message string         `json:"message"`
		Call    map[string]any `json:"call"`
	} `json:"error"`
}

func (f *fixture) expectError(method, path, token string, body any, status int, code string) apiError {
	f.t.Helper()
	var e apiError
	h := f.do(method, path, token, body, status, &e)
	if e.Error.Code != code || e.Error.Message == "" {
		f.t.Errorf("%s %s: error %+v, want code %s", method, path, e, code)
	}
	if !strings.HasPrefix(h.Get("Content-Type"), "application/json") {
		f.t.Errorf("%s %s: content type %q", method, path, h.Get("Content-Type"))
	}
	return e
}

type syncPage struct {
	Events []struct {
		Seq  int64           `json:"seq"`
		Type string          `json:"type"`
		Data json.RawMessage `json:"data"`
	} `json:"events"`
	Next    string `json:"next"`
	HasMore bool   `json:"has_more"`
}

func (f *fixture) sync(since string, limit int) syncPage {
	f.t.Helper()
	var p syncPage
	f.do("GET", "/v1/sync?since="+url.QueryEscape(since)+"&limit="+itoa(limit), f.token, nil, http.StatusOK, &p)
	return p
}

func itoa(n int) string { b, _ := json.Marshal(n); return string(b) }

type wireMessage struct {
	ID        string  `json:"id"`
	Peer      string  `json:"peer"`
	Direction string  `json:"direction"`
	Body      string  `json:"body"`
	TS        int64   `json:"ts"`
	Status    string  `json:"status"`
	Error     *string `json:"error"`
	Read      bool    `json:"read"`
	ClientID  *string `json:"client_id"`
}

func (f *fixture) send(to, body, clientID string, want int) wireMessage {
	f.t.Helper()
	var m wireMessage
	f.do("POST", "/v1/messages", f.token, map[string]any{"to": to, "body": body, "client_id": clientID}, want, &m)
	return m
}

// inbound puts an SMS into the fake module and waits until it is a message.
func (f *fixture) inbound(from, text string, index int) {
	f.t.Helper()
	parts, err := pdu.EncodeDeliver(pdu.DeliverParams{From: from, Text: text, Time: time.Now(), Ref: uint8(index)})
	if err != nil {
		f.t.Fatal(err)
	}
	var sp []modem.SMSPart
	for i, p := range parts {
		sp = append(sp, f.mdm.StoreSMS("ME", index*10+i, p))
	}
	f.mdm.Emit(modem.SMSEvent{Parts: sp})
	deadline := time.Now().Add(5 * time.Second)
	for f.mdm.Slots() != 0 {
		if time.Now().After(deadline) {
			f.t.Fatal("sms not ingested")
		}
		time.Sleep(5 * time.Millisecond)
	}
	time.Sleep(10 * time.Millisecond)
}

// seed makes a history like the mock's: messages both ways, a failed send,
// calls of every kind.
func (f *fixture) seed() {
	f.inbound("+8613800138000", "新工作还习惯吗？", 1)
	f.inbound("95588", "【工商银行】验证码 482913，您正在登录手机银行，5分钟内有效。", 2)
	f.inbound("Apple", "Your Apple Account code is: 640271.", 3)
	f.inbound("106575001234567", strings.Repeat("【菜鸟驿站】您的包裹已到小区北门驿站。", 5), 4)
	f.inbound("+8613912345678", "周末回来吗？老地方吃个饭", 5)
	f.send("+8613912345678", "这周回不去，下个月初吧", "seed-1", http.StatusCreated)
	f.send("13800138000", "挺好的", "seed-2", http.StatusCreated)
	for _, c := range []store.Call{
		{Peer: "+8613800138000", Direction: store.DirIn, Result: store.ResultAnswered, AnswerTS: 1, EndTS: 2},
		{Peer: "+862158881234", Direction: store.DirIn, Result: store.ResultMissed, EndTS: 2},
		{Peer: "10086", Direction: store.DirOut, Result: store.ResultAnswered, AnswerTS: 1, EndTS: 2},
		{Peer: "", Direction: store.DirIn, Result: store.ResultRejected, EndTS: 2},
	} {
		if _, err := f.svc.CreateCall(f.ctx, c); err != nil {
			f.t.Fatal(err)
		}
	}
	deadline := time.Now().Add(5 * time.Second)
	for len(f.mdm.Sent()) < 2 {
		if time.Now().After(deadline) {
			f.t.Fatal("seed sends not done")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// ------------------------------------------------------------------ REST

// Port of MockGatewayIntegrationTests.restAPIs.
func TestRESTContract(t *testing.T) {
	f := paired(t)
	f.seed()

	var cfg map[string]any
	f.do("GET", "/v1/config", f.token, nil, http.StatusOK, &cfg)
	if _, ok := cfg["sip"]; ok {
		t.Error("config still has a sip block")
	}
	media, _ := cfg["media"].(map[string]any)
	if media == nil || media["ptime"].(float64) != 20 || media["codecs"].([]any)[0] != "pcmu" {
		t.Errorf("media %v", cfg["media"])
	}
	if cfg["limits"].(map[string]any)["sms_max_chars"].(float64) != 1000 {
		t.Errorf("limits %v", cfg["limits"])
	}
	feat := cfg["features"].(map[string]any)
	if feat["stream"] != true || feat["delivery_report"] != false {
		t.Errorf("features %v", feat)
	}

	var status struct {
		Modem      map[string]any `json:"modem"`
		SMSStorage map[string]any `json:"sms_storage"`
		ServerTS   int64          `json:"server_ts"`
		Version    *string        `json:"version"`
	}
	f.do("GET", "/v1/status", f.token, nil, http.StatusOK, &status)
	if status.Modem["online"] != true || status.Modem["ims_registered"] != true || status.ServerTS == 0 || status.Version == nil {
		t.Errorf("status %+v", status)
	}

	// Full sync in pages of 7; every event decodes, the cursor has an epoch.
	cursor := "0"
	var types []string
	var msgs []wireMessage
	for {
		p := f.sync(cursor, 7)
		if len(p.Events) > 7 {
			t.Fatalf("page of %d", len(p.Events))
		}
		for _, e := range p.Events {
			types = append(types, e.Type)
			if e.Type == "message.upsert" {
				var m wireMessage
				if err := json.Unmarshal(e.Data, &m); err != nil {
					t.Fatal(err)
				}
				msgs = append(msgs, m)
			}
		}
		cursor = p.Next
		if !p.HasMore {
			break
		}
	}
	if len(types) != 11 || !strings.Contains(cursor, ":") {
		t.Errorf("synced %v, cursor %q", types, cursor)
	}
	for _, typ := range types {
		if typ != "message.upsert" && typ != "call.upsert" {
			t.Errorf("unexpected type %s in a first sync", typ)
		}
	}

	// Idempotent send.
	a := f.send("10086", "CXYE", "it-1", http.StatusCreated)
	b := f.send("10086", "CXYE", "it-1", http.StatusOK)
	if a.ID != b.ID || a.Status != "queued" || a.ClientID == nil || *a.ClientID != "it-1" || a.Error != nil || !a.Read || a.Direction != "out" {
		t.Errorf("send %+v / %+v", a, b)
	}
	// Validation comes after the idempotency check.
	c := f.send("Apple", "", "it-1", http.StatusOK)
	if c.ID != a.ID {
		t.Error("retry with bad fields not answered with the original")
	}

	f.do("POST", "/v1/threads/read", f.token, map[string]any{"peer": "+8613800138000", "up_to_ts": time.Now().UnixMilli()}, http.StatusNoContent, nil)

	// Bounded thread delete: a message sent later survives.
	victim := "+8613912345678"
	var upTo int64
	for _, m := range msgs {
		if m.Peer == victim && m.TS > upTo {
			upTo = m.TS
		}
	}
	if upTo == 0 {
		t.Fatal("no messages for victim")
	}
	time.Sleep(2 * time.Millisecond)
	fresh := f.send(victim, "删除之后的新消息", "it-2", http.StatusCreated)
	if fresh.TS <= upTo {
		t.Fatalf("fresh ts %d ≤ %d", fresh.TS, upTo)
	}
	f.do("DELETE", "/v1/threads?peer="+url.QueryEscape(victim)+"&up_to_ts="+itoa(int(upTo)), f.token, nil, http.StatusNoContent, nil)
	tail := f.sync(cursor, 500)
	var sawDelete, freshKept bool
	for _, e := range tail.Events {
		if e.Type == "thread.delete" {
			var d struct {
				Peer string `json:"peer"`
				UpTo int64  `json:"up_to_ts"`
			}
			json.Unmarshal(e.Data, &d)
			sawDelete = d.Peer == victim && d.UpTo == upTo
		}
	}
	all := f.sync("0", 500)
	for _, e := range all.Events {
		if strings.Contains(string(e.Data), fresh.ID) {
			freshKept = true
		}
		if strings.Contains(string(e.Data), `"peer":"`+victim+`"`) && !strings.Contains(string(e.Data), fresh.ID) && e.Type == "message.upsert" {
			t.Errorf("deleted message still in the log: %s", e.Data)
		}
	}
	if !sawDelete || !freshKept {
		t.Errorf("thread delete: saw=%v freshKept=%v", sawDelete, freshKept)
	}

	f.do("POST", "/v1/calls/seen", f.token, map[string]any{"up_to_ts": time.Now().UnixMilli()}, http.StatusNoContent, nil)
	f.do("DELETE", "/v1/messages/m_does_not_exist", f.token, nil, http.StatusNoContent, nil)

	// Unknown and ahead-of-head cursors are 410; so is an old epoch.
	epoch := strings.Split(cursor, ":")[0]
	for _, bad := range []string{"999999", epoch + ":999999", "nope"} {
		f.expectError("GET", "/v1/sync?since="+url.QueryEscape(bad)+"&limit=10", f.token, nil, http.StatusGone, "cursor_expired")
	}
	f.st.Reset(f.ctx)
	f.expectError("GET", "/v1/sync?since="+url.QueryEscape(epoch+":1")+"&limit=10", f.token, nil, http.StatusGone, "cursor_expired")

	f.do("PUT", "/v1/device", f.token, map[string]any{"name": "it", "voip_token": "abcdef0123456789", "unknown_field": 1}, http.StatusNoContent, nil)
	devs, _ := f.svc.ListPairedDevices(f.ctx)
	if devs[0].Name != "it" || devs[0].VoIPToken != "abcdef0123456789" {
		t.Errorf("device %+v", devs[0])
	}

	// limit is clamped; junk is 400.
	f.do("GET", "/v1/sync?since=0&limit=100000", f.token, nil, http.StatusOK, nil)
	f.expectError("GET", "/v1/sync?since=0&limit=x", f.token, nil, http.StatusBadRequest, "bad_request")
}

// Port of hiddenPeerThreadOperations.
func TestHiddenPeerThreads(t *testing.T) {
	f := paired(t)
	f.inbound("anonymous", "无主叫短信", 1)
	page := f.sync("0", 500)
	var upTo int64
	for _, e := range page.Events {
		var m wireMessage
		json.Unmarshal(e.Data, &m)
		if e.Type == "message.upsert" && m.Peer == "" {
			upTo = max(upTo, m.TS)
		}
	}
	if upTo == 0 {
		t.Fatal("no hidden-number message")
	}
	f.do("POST", "/v1/threads/read", f.token, map[string]any{"peer": "", "up_to_ts": upTo}, http.StatusNoContent, nil)
	f.do("DELETE", "/v1/threads?peer=&up_to_ts="+itoa(int(upTo)), f.token, nil, http.StatusNoContent, nil)
	tail := f.sync(page.Next, 500)
	want := map[string]bool{"thread.read": false, "thread.delete": false}
	for _, e := range tail.Events {
		if _, ok := want[e.Type]; ok && strings.Contains(string(e.Data), `"peer":""`) && strings.Contains(string(e.Data), itoa(int(upTo))) {
			want[e.Type] = true
		}
	}
	if !want["thread.read"] || !want["thread.delete"] {
		t.Errorf("events %v", want)
	}
	// Missing parameters versus empty ones.
	f.expectError("DELETE", "/v1/threads?up_to_ts=1", f.token, nil, http.StatusBadRequest, "bad_request")
	f.expectError("DELETE", "/v1/threads?peer=", f.token, nil, http.StatusBadRequest, "bad_request")
	f.expectError("DELETE", "/v1/threads?peer=&up_to_ts=abc", f.token, nil, http.StatusBadRequest, "bad_request")
	f.expectError("POST", "/v1/threads/read", f.token, map[string]any{"up_to_ts": 1}, http.StatusBadRequest, "bad_request")
	f.expectError("POST", "/v1/threads/read", f.token, map[string]any{"peer": 5, "up_to_ts": 1}, http.StatusBadRequest, "bad_request")
	f.expectError("POST", "/v1/threads/read", f.token, map[string]any{"peer": "", "up_to_ts": 1.5}, http.StatusBadRequest, "bad_request")
	f.expectError("POST", "/v1/threads/read", f.token, map[string]any{"peer": "", "up_to_ts": "1"}, http.StatusBadRequest, "bad_request")
	f.expectError("POST", "/v1/calls/seen", f.token, map[string]any{}, http.StatusBadRequest, "bad_request")
}

// Port of numberRules.
func TestNumberRules(t *testing.T) {
	f := paired(t)
	for _, c := range []struct{ in, want string }{
		{"0065 9123 4567", "+6591234567"},
		{"+86 (0)10 6234 5678", "+861062345678"},
		{"１３８００１３８０００", "+8613800138000"},
	} {
		if got := f.send(c.in, "hi", "n-"+c.in, http.StatusCreated).Peer; got != c.want {
			t.Errorf("%q → %q, want %q", c.in, got, c.want)
		}
	}
	for _, bad := range []string{"Apple", "abc!!", "12"} {
		e := f.expectError("POST", "/v1/messages", f.token, map[string]any{"to": bad, "body": "x", "client_id": "bad-" + bad}, http.StatusBadRequest, "bad_request")
		if e.Error.Message != "号码不合法" {
			t.Errorf("message %q", e.Error.Message)
		}
	}
	f.expectError("POST", "/v1/messages", f.token, map[string]any{"to": "10086", "body": strings.Repeat("😀", 1001), "client_id": "long"}, http.StatusBadRequest, "too_long")
	f.send("10086", strings.Repeat("😀", 1000), "exactly-1000", http.StatusCreated)
	f.expectError("POST", "/v1/messages", f.token, map[string]any{"to": 10086, "body": "x"}, http.StatusBadRequest, "bad_request")
	f.expectError("POST", "/v1/messages", f.token, map[string]any{"to": "10086", "body": "x", "client_id": 7}, http.StatusBadRequest, "bad_request")
	f.expectError("POST", "/v1/messages", f.token, map[string]any{"to": "10086"}, http.StatusBadRequest, "bad_request")
}

// Port of unreadableModemFields.
func TestUnreadableModemFields(t *testing.T) {
	f := paired(t)
	f.mdm.SetStatus(modem.Status{Online: true, SignalBars: -1, SMSUsed: -1, SMSTotal: -1, IMSRegistered: true})
	deadline := time.Now().Add(5 * time.Second)
	for f.svc.ModemStatus().SignalBars != -1 {
		if time.Now().After(deadline) {
			t.Fatal("status not applied")
		}
		time.Sleep(5 * time.Millisecond)
	}
	var raw map[string]any
	f.do("GET", "/v1/config", f.token, nil, http.StatusOK, &raw)
	sim := raw["sim"].(map[string]any)
	if v, ok := sim["number"]; !ok || v != nil || sim["operator"] != nil {
		t.Errorf("sim %v", sim)
	}
	f.do("GET", "/v1/status", f.token, nil, http.StatusOK, &raw)
	m := raw["modem"].(map[string]any)
	for _, k := range []string{"operator", "rat", "signal_bars"} {
		if v, ok := m[k]; !ok || v != nil {
			t.Errorf("modem.%s = %v (present %v), want null", k, v, ok)
		}
	}
	if v, ok := raw["sms_storage"]; !ok || v != nil {
		t.Errorf("sms_storage %v", v)
	}
	// Offline: sending is refused, not queued.
	f.mdm.SetStatus(modem.Status{Online: false})
	for f.svc.ModemStatus().Online {
		time.Sleep(5 * time.Millisecond)
	}
	f.expectError("POST", "/v1/messages", f.token, map[string]any{"to": "10086", "body": "x", "client_id": "off"}, http.StatusServiceUnavailable, "modem_offline")
	if len(f.sync("0", 500).Events) != 0 {
		t.Error("offline send was queued")
	}
}

// ------------------------------------------------------------------ auth, errors

func TestAuthAndErrors(t *testing.T) {
	f := paired(t)
	f.expectError("GET", "/v1/config", "", nil, http.StatusUnauthorized, "unauthorized")
	f.expectError("GET", "/v1/config", "wrong", nil, http.StatusUnauthorized, "unauthorized")
	f.expectError("GET", "/v1/stream", "wrong", nil, http.StatusUnauthorized, "unauthorized")
	f.expectError("GET", "/v1/nope", f.token, nil, http.StatusNotFound, "not_found")
	f.expectError("PATCH", "/v1/config", f.token, nil, http.StatusNotFound, "not_found")
	f.expectError("POST", "/v1/messages", f.token, "{not json", http.StatusBadRequest, "bad_json")
	f.expectError("POST", "/v1/messages", f.token, "[1,2]", http.StatusBadRequest, "bad_json")
	f.expectError("POST", "/v1/messages", f.token, `{"to":"1"} {}`, http.StatusBadRequest, "bad_json")
	f.expectError("POST", "/v1/messages", f.token, `{"to":"10086","body":"`+strings.Repeat("x", 2<<20)+`"}`, http.StatusRequestEntityTooLarge, "bad_request")
	f.expectError("PUT", "/v1/device", f.token, map[string]any{"apns_token": 12}, http.StatusBadRequest, "bad_request")
	// Lowercase scheme is accepted.
	req, _ := http.NewRequest("GET", f.srv.URL+"/v1/status", nil)
	req.Header.Set("Authorization", "bearer "+f.token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil || resp.StatusCode != 200 {
		t.Errorf("lowercase bearer: %v %v", resp.StatusCode, err)
	}
	resp.Body.Close()

	// Unpair: the token stops working.
	f.do("DELETE", "/v1/device", f.token, nil, http.StatusNoContent, nil)
	f.expectError("GET", "/v1/status", f.token, nil, http.StatusUnauthorized, "unauthorized")
}

func TestPairing(t *testing.T) {
	f := newFixture(t, core.Config{}, httpapi.Options{})
	f.expectError("POST", "/v1/pair", "", map[string]any{"code": "nope", "device_name": "x"}, http.StatusBadRequest, "bad_code")
	f.expectError("POST", "/v1/pair", "", map[string]any{}, http.StatusBadRequest, "bad_request")
	tok, id := f.pairHTTP("我的 iPhone")
	if tok == "" || !strings.HasPrefix(id, "d_") {
		t.Fatal(tok, id)
	}
	// Five attempts a minute per address, failed ones included.
	f.expectError("POST", "/v1/pair", "", map[string]any{"code": "nope"}, http.StatusBadRequest, "bad_code")
	f.expectError("POST", "/v1/pair", "", map[string]any{"code": "nope"}, http.StatusBadRequest, "bad_code")
	f.expectError("POST", "/v1/pair", "", map[string]any{"code": "nope"}, http.StatusTooManyRequests, "rate_limited")

	var devs struct {
		Devices []map[string]any `json:"devices"`
	}
	f.doURL(f.admin.URL, "GET", "/admin/devices", "", nil, http.StatusOK, &devs)
	if len(devs.Devices) != 1 || devs.Devices[0]["name"] != "我的 iPhone" || devs.Devices[0]["sealed"] != false {
		t.Errorf("devices %+v", devs)
	}
	var health map[string]any
	f.doURL(f.admin.URL, "GET", "/admin/health", "", nil, http.StatusOK, &health)
	if health["devices"].(float64) != 1 || health["epoch"] == "" {
		t.Errorf("health %v", health)
	}
	f.doURL(f.admin.URL, "DELETE", "/admin/devices/"+id, "", nil, http.StatusNoContent, nil)
	f.doURL(f.admin.URL, "DELETE", "/admin/devices/"+id, "", nil, http.StatusNotFound, nil)
	f.expectError("GET", "/v1/status", tok, nil, http.StatusUnauthorized, "unauthorized")
}

func TestSealedPeer(t *testing.T) {
	f := newFixture(t, core.Config{}, httpapi.Options{})
	key := bytes.Repeat([]byte{0x42}, 32)
	inner := httpapi.New(f.svc, httpapi.Options{})
	sealed := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		inner.ServeHTTP(w, r.WithContext(core.WithSealedPeer(r.Context(), key)))
	}))
	defer sealed.Close()
	// A plaintext device exists, so a valid bearer token is at hand.
	plainTok, _ := f.pairHTTP("plain")

	// Unknown key: only /v1/pair, everything else 401 even with a valid token.
	f.doURL(sealed.URL, "GET", "/v1/status", plainTok, nil, http.StatusUnauthorized, nil)
	f.doURL(sealed.URL, "GET", "/v1/stream", plainTok, nil, http.StatusUnauthorized, nil)
	var code struct{ Code string }
	f.doURL(f.admin.URL, "POST", "/admin/pairing-code", "", nil, http.StatusCreated, &code)
	var res core.PairResult
	f.doURL(sealed.URL, "POST", "/v1/pair", "", map[string]any{"code": code.Code, "device_name": "sealed"}, http.StatusOK, &res)

	// Known key: that device, whatever the Authorization header says.
	f.doURL(sealed.URL, "GET", "/v1/status", "", nil, http.StatusOK, nil)
	f.doURL(sealed.URL, "GET", "/v1/status", "garbage", nil, http.StatusOK, nil)
	f.doURL(sealed.URL, "PUT", "/v1/device", plainTok, map[string]any{"locale": "en_US"}, http.StatusNoContent, nil)
	devs, _ := f.svc.ListPairedDevices(f.ctx)
	for _, d := range devs {
		if d.ID == res.DeviceID && (d.Locale != "en_US" || !bytes.Equal(d.StaticKey, key)) {
			t.Errorf("sealed device %+v", d)
		}
		if d.ID != res.DeviceID && d.Locale != "" {
			t.Error("Authorization header was honoured in sealed mode")
		}
	}
	// Pairing the same key again conflicts.
	f.doURL(f.admin.URL, "POST", "/admin/pairing-code", "", nil, http.StatusCreated, &code)
	f.doURL(sealed.URL, "POST", "/v1/pair", "", map[string]any{"code": code.Code}, http.StatusConflict, nil)
	// Revoking the device locks the key out again.
	f.doURL(sealed.URL, "DELETE", "/v1/device", "", nil, http.StatusNoContent, nil)
	f.doURL(sealed.URL, "GET", "/v1/status", "", nil, http.StatusUnauthorized, nil)
}

// ------------------------------------------------------------------ calls

func TestCallEndpoints(t *testing.T) {
	f := paired(t)
	c, _ := f.svc.CreateCall(f.ctx, store.Call{Peer: "+8613800138000", Direction: store.DirIn})
	var rec map[string]any
	f.do("GET", "/v1/calls/"+strings.ToUpper(c.ID), f.token, nil, http.StatusOK, &rec)
	if rec["id"] != c.ID || rec["result"] != nil || rec["answer_ts"] != nil || rec["seen"] != false {
		t.Errorf("record %v", rec)
	}
	var ready core.ReadyResponse
	f.do("POST", "/v1/calls/"+c.ID+"/ready", f.token, nil, http.StatusOK, &ready)
	var raw map[string]any
	if ready.State != "ringing" || f.calls.count() != 1 {
		t.Errorf("ready %+v %v", ready, f.calls.count())
	}
	f.svc.EndCall(f.ctx, c.ID, store.ResultMissed)
	f.do("POST", "/v1/calls/"+c.ID+"/ready", f.token, nil, http.StatusOK, &raw)
	if raw["state"] != "ended" || raw["result"] != "missed" {
		t.Errorf("ready ended %v", raw)
	}
	f.do("POST", "/v1/calls/"+c.ID+"/reject", f.token, nil, http.StatusNoContent, nil)
	f.do("POST", "/v1/calls/"+c.ID+"/hangup", f.token, nil, http.StatusNoContent, nil)
	f.do("POST", "/v1/calls/00000000-0000-4000-8000-000000000000/hangup", f.token, nil, http.StatusNoContent, nil)
	f.expectError("GET", "/v1/calls/00000000-0000-4000-8000-000000000000", f.token, nil, http.StatusNotFound, "not_found")
	f.expectError("POST", "/v1/calls/00000000-0000-4000-8000-000000000000/ready", f.token, nil, http.StatusNotFound, "not_found")
	f.expectError("POST", "/v1/calls/00000000-0000-4000-8000-000000000000/reject", f.token, nil, http.StatusNotFound, "not_found")
	// Held by another paired device: 403 not_owner.
	_, other := f.pairHTTP("other")
	out, _ := f.svc.CreateCall(f.ctx, store.Call{Peer: "10086", Direction: store.DirOut, Owner: other})
	f.expectError("POST", "/v1/calls/"+out.ID+"/hangup", f.token, nil, http.StatusForbidden, "not_owner")
}

// ------------------------------------------------------------------ stream

type sse struct {
	resp *http.Response
	r    *bufio.Reader
}

func (f *fixture) openStream(token string) *sse {
	f.t.Helper()
	req, _ := http.NewRequest("GET", f.srv.URL+"/v1/stream", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		f.t.Fatal(err)
	}
	if resp.StatusCode != 200 {
		f.t.Fatalf("stream status %d", resp.StatusCode)
	}
	f.t.Cleanup(func() { resp.Body.Close() })
	return &sse{resp: resp, r: bufio.NewReader(resp.Body)}
}

// next reads one SSE block (lines up to a blank line).
func (s *sse) next(t *testing.T) []string {
	t.Helper()
	type res struct {
		lines []string
		err   error
	}
	ch := make(chan res, 1)
	go func() {
		var lines []string
		for {
			l, err := s.r.ReadString('\n')
			if err != nil {
				ch <- res{lines, err}
				return
			}
			l = strings.TrimSuffix(l, "\n")
			if l == "" {
				ch <- res{lines, nil}
				return
			}
			lines = append(lines, l)
		}
	}()
	select {
	case r := <-ch:
		if r.err != nil {
			t.Fatalf("stream read: %v (got %q)", r.err, r.lines)
		}
		return r.lines
	case <-time.After(5 * time.Second):
		t.Fatal("stream: no event")
		return nil
	}
}

// until reads blocks until one starts with "event: name".
func (s *sse) until(t *testing.T, name string) string {
	t.Helper()
	for {
		b := s.next(t)
		if len(b) == 2 && b[0] == "event: "+name {
			if !strings.HasPrefix(b[1], "data: ") {
				t.Fatalf("bad data line %q", b[1])
			}
			return strings.TrimPrefix(b[1], "data: ")
		}
	}
}

func TestStreamFraming(t *testing.T) {
	f := newFixture(t, core.Config{}, httpapi.Options{Keepalive: 150 * time.Millisecond})
	f.token, f.devID = f.pairHTTP("s")
	s := f.openStream(f.token)
	h := s.resp.Header
	if h.Get("Content-Type") != "text/event-stream" || h.Get("Cache-Control") != "no-cache" || h.Get("X-Accel-Buffering") != "no" {
		t.Errorf("headers %v", h)
	}
	if b := s.next(t); len(b) != 1 || b[0] != ": connected" {
		t.Fatalf("first block %q", b)
	}
	if b := s.next(t); len(b) != 1 || b[0] != ": keepalive" {
		t.Fatalf("keepalive %q", b)
	}

	// Several changes within the coalescing window: one sync with the last seq.
	for i := 0; i < 5; i++ {
		f.send("10086", "x", "c"+itoa(i), http.StatusCreated)
	}
	data := s.until(t, "sync")
	var ev struct{ Seq int64 }
	json.Unmarshal([]byte(data), &ev)
	if ev.Seq < 5 {
		t.Errorf("sync %s", data)
	}

	// Call events carry the full record.
	c, _ := f.svc.CreateCall(f.ctx, store.Call{Peer: "+8613800138000", Direction: store.DirIn})
	data = s.until(t, "call")
	var rec map[string]any
	json.Unmarshal([]byte(data), &rec)
	if rec["id"] != c.ID || rec["direction"] != "in" || rec["result"] != nil {
		t.Errorf("call event %s", data)
	}
	f.svc.EndCall(f.ctx, c.ID, "")
	data = s.until(t, "call")
	if !strings.Contains(data, `"result":"missed"`) {
		t.Errorf("end event %s", data)
	}
	// Status event.
	f.mdm.SetStatus(modem.Status{Online: false, SignalBars: -1})
	data = s.until(t, "status")
	if !strings.HasPrefix(data, `{"modem":{"online":false`) {
		t.Errorf("status event %s", data)
	}
	// Unpairing ends the stream.
	f.do("DELETE", "/v1/device", f.token, nil, http.StatusNoContent, nil)
	done := make(chan error, 1)
	go func() {
		_, err := io.ReadAll(s.r)
		done <- err
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Error("stream still open after unpair")
	}
}

// Port of incomingCallFlow, minus the SIP part: the call event arrives on the
// stream, ready answers ringing, the end is published and ready then says
// ended.
func TestIncomingCallFlow(t *testing.T) {
	f := paired(t)
	s := f.openStream(f.token)
	if b := s.next(t); b[0] != ": connected" {
		t.Fatal(b)
	}
	c, _ := f.svc.CreateCall(f.ctx, store.Call{Peer: "+8613800138000", Direction: store.DirIn})
	var live map[string]any
	json.Unmarshal([]byte(s.until(t, "call")), &live)
	if live["id"] != c.ID || live["end_ts"] != nil {
		t.Fatalf("live %v", live)
	}
	var ready core.ReadyResponse
	f.do("POST", "/v1/calls/"+c.ID+"/ready", f.token, nil, http.StatusOK, &ready)
	if ready.State != "ringing" {
		t.Fatal(ready)
	}
	f.svc.MarkCallAnswered(f.ctx, c.ID, f.devID)
	s.until(t, "call")
	f.svc.EndCall(f.ctx, c.ID, "")
	var final map[string]any
	json.Unmarshal([]byte(s.until(t, "call")), &final)
	if final["result"] != "answered" {
		t.Errorf("final %v", final)
	}
	var raw map[string]any
	f.do("POST", "/v1/calls/"+c.ID+"/ready", f.token, nil, http.StatusOK, &raw)
	if raw["state"] != "ended" || raw["result"] != "answered" {
		t.Errorf("ready after end %v", raw)
	}
}
