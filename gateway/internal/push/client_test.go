package push

import (
	"bufio"
	"context"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

var (
	voipPayload  = []byte(`{"v":1,"type":"call","call_id":"c26eaee3-2404-4c2c-be39-a44bc0f511a8","from":"+8613800138000","ts":1}`)
	alertPayload = []byte(`{"aps":{"alert":{"title-loc-key":"PUSH_SMS_TITLE","loc-key":"PUSH_SMS_BODY"}},"v":1,"type":"sms","id":"m_1","enc":"AAAA"}`)
)

func voipNote(token string) Notification {
	return Notification{Kind: KindVoIP, Token: token, Env: Sandbox, BundleID: "com.example.simlink",
		CollapseID: "c26eaee3-2404-4c2c-be39-a44bc0f511a8", Payload: voipPayload}
}

func alertNote(token string) Notification {
	return Notification{Kind: KindAlert, Token: token, Env: Production, BundleID: "com.example.simlink", Payload: alertPayload}
}

func TestClientHeaders(t *testing.T) {
	clock := newFakeClock()
	tests := []struct {
		name string
		n    Notification
		want map[string]string // "" value means the header must be absent
	}{
		{"voip", voipNote(tokA), map[string]string{
			"apns-push-type":   "voip",
			"apns-topic":       "com.example.simlink.voip",
			"apns-priority":    "10",
			"apns-expiration":  "0",
			"apns-collapse-id": "c26eaee3-2404-4c2c-be39-a44bc0f511a8",
			"content-type":     "application/json",
		}},
		{"alert", alertNote(tokB), map[string]string{
			"apns-push-type":   "alert",
			"apns-topic":       "com.example.simlink",
			"apns-priority":    "10",
			"apns-expiration":  strconv.FormatInt(clock.Now().Add(24*time.Hour).Unix(), 10),
			"apns-collapse-id": "",
			"content-type":     "application/json",
		}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			srv := newFakeAPNs(t)
			c, key := newTestClient(t, srv, func(cfg *ClientConfig) { cfg.Clock = clock.Now })
			res := c.Send(context.Background(), tt.n)
			if res.Outcome != OutcomeSent || res.Status != 200 || res.Attempts != 1 {
				t.Fatalf("result = %+v", res)
			}
			if res.APNsID == "" || res.UniqueID == "" {
				t.Errorf("apns-id / apns-unique-id not captured: %+v", res)
			}
			reqs := srv.requests()
			if len(reqs) != 1 {
				t.Fatalf("%d requests", len(reqs))
			}
			r := reqs[0]
			if r.Method != http.MethodPost || r.Path != "/3/device/"+tt.n.Token || r.Proto != 2 {
				t.Errorf("request line: %s %s HTTP/%d", r.Method, r.Path, r.Proto)
			}
			for k, v := range tt.want {
				if got := r.Header.Get(k); got != v {
					t.Errorf("%s = %q, want %q", k, got, v)
				}
			}
			if string(r.Body) != string(tt.n.Payload) {
				t.Errorf("body = %s", r.Body)
			}
			auth := r.Header.Get("authorization")
			jwt, ok := strings.CutPrefix(auth, "bearer ")
			if !ok {
				t.Fatalf("authorization = %q", auth)
			}
			header, claims := verifyJWT(t, jwt, &key.PublicKey)
			if header["kid"] != "KEYID12345" || claims["iss"] != "TEAMID6789" || claims["iat"] != float64(clock.Now().Unix()) {
				t.Errorf("jwt header %v claims %v", header, claims)
			}
		})
	}
}

func TestClientEnvironmentHosts(t *testing.T) {
	sandbox, production := newFakeAPNs(t), newFakeAPNs(t)
	c, _ := newTestClient(t, sandbox, func(cfg *ClientConfig) { cfg.ProductionURL = production.URL })
	// Both servers share httptest's certificate, so one root pool trusts both.
	c.Send(context.Background(), Notification{Kind: KindAlert, Token: tokA, Env: Sandbox, BundleID: "com.example.simlink", Payload: alertPayload})
	c.Send(context.Background(), Notification{Kind: KindAlert, Token: tokB, Env: Production, BundleID: "com.example.simlink", Payload: alertPayload})
	if s, p := sandbox.requests(), production.requests(); len(s) != 1 || len(p) != 1 ||
		s[0].Path != "/3/device/"+tokA || p[0].Path != "/3/device/"+tokB {
		t.Fatalf("sandbox %v production %v", s, p)
	}
}

func TestDefaultHosts(t *testing.T) {
	c, err := NewClient(ClientConfig{DryRun: true})
	if err != nil {
		t.Fatal(err)
	}
	if c.baseURL[Sandbox] != "https://api.sandbox.push.apple.com" || c.baseURL[Production] != "https://api.push.apple.com" {
		t.Fatalf("hosts = %v", c.baseURL)
	}
	if ParseEnvironment("") != Sandbox || ParseEnvironment("bogus") != Sandbox || ParseEnvironment("production") != Production {
		t.Fatal("ParseEnvironment")
	}
}

func TestClientResponses(t *testing.T) {
	tests := []struct {
		name         string
		kind         Kind
		script       []response
		wantOutcome  Outcome
		wantStatus   int
		wantReason   string
		wantRequests int
	}{
		{"200", KindAlert, nil, OutcomeSent, 200, "", 1},
		{"410 unregistered", KindAlert, []response{{Status: 410, Reason: "Unregistered"}}, OutcomeTokenDead, 410, "Unregistered", 1},
		{"410 expired token voip", KindVoIP, []response{{Status: 410, Reason: "ExpiredToken"}}, OutcomeTokenDead, 410, "ExpiredToken", 1},
		{"400 bad device token", KindVoIP, []response{{Status: 400, Reason: "BadDeviceToken"}}, OutcomeTokenDead, 400, "BadDeviceToken", 1},
		{"400 not for topic", KindAlert, []response{{Status: 400, Reason: "DeviceTokenNotForTopic"}}, OutcomeBadTopic, 400, "DeviceTokenNotForTopic", 1},
		{"400 topic disallowed", KindVoIP, []response{{Status: 400, Reason: "TopicDisallowed"}}, OutcomeBadTopic, 400, "TopicDisallowed", 1},
		{"400 other not retried", KindAlert, []response{{Status: 400, Reason: "PayloadTooLarge"}}, OutcomeRejected, 400, "PayloadTooLarge", 1},
		{"403 invalid provider token", KindAlert, []response{{Status: 403, Reason: "InvalidProviderToken"}}, OutcomeAuth, 403, "InvalidProviderToken", 1},
		{"429 alert retried then ok", KindAlert, []response{{Status: 429, Reason: "TooManyRequests"}}, OutcomeSent, 200, "", 2},
		{"500 alert retried to the bound", KindAlert, []response{{Status: 500, Reason: "InternalServerError"},
			{Status: 503, Reason: "ServiceUnavailable"}, {Status: 500, Reason: "InternalServerError"}, {}}, OutcomeTransient, 500, "InternalServerError", 3},
		{"network error alert retried", KindAlert, []response{{Abort: true}, {Abort: true}}, OutcomeSent, 200, "", 3},
		{"429 voip not retried", KindVoIP, []response{{Status: 429, Reason: "TooManyRequests"}}, OutcomeTransient, 429, "TooManyRequests", 1},
		{"503 voip not retried", KindVoIP, []response{{Status: 503, Reason: "ServiceUnavailable"}}, OutcomeTransient, 503, "ServiceUnavailable", 1},
		{"network error voip not retried", KindVoIP, []response{{Abort: true}}, OutcomeTransient, 0, "", 1},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			srv := newFakeAPNs(t, tt.script...)
			var logs logBuffer
			c, _ := newTestClient(t, srv, func(cfg *ClientConfig) { cfg.Logger = logs.logger() })
			n := alertNote(tokA)
			if tt.kind == KindVoIP {
				n = voipNote(tokA)
			}
			res := c.Send(context.Background(), n)
			if res.Outcome != tt.wantOutcome || res.Status != tt.wantStatus {
				t.Fatalf("result = %+v (%v), want %v status %d", res, res.Outcome, tt.wantOutcome, tt.wantStatus)
			}
			if tt.wantReason != "" && res.Reason != tt.wantReason {
				t.Errorf("reason = %q", res.Reason)
			}
			if got := len(srv.requests()); got != tt.wantRequests || res.Attempts != tt.wantRequests {
				t.Errorf("requests = %d, attempts = %d, want %d", got, res.Attempts, tt.wantRequests)
			}
			if res.Outcome == OutcomeTransient && res.Status == 0 && res.Err == nil {
				t.Error("network error without Err")
			}
			assertNoSecrets(t, logs.String()+res.Reason, tokA)
		})
	}
}

func TestClientConnectionRefusedRedacted(t *testing.T) {
	srv := newFakeAPNs(t)
	c, _ := newTestClient(t, srv)
	srv.Close() // nothing listens any more
	for _, n := range []Notification{voipNote(tokA), alertNote(tokA)} {
		res := c.Send(context.Background(), n)
		if res.Outcome != OutcomeTransient || res.Err == nil {
			t.Fatalf("%v: result = %+v", n.Kind, res)
		}
		want := 1
		if n.Kind == KindAlert {
			want = 3
		}
		if res.Attempts != want {
			t.Errorf("%v: attempts = %d, want %d", n.Kind, res.Attempts, want)
		}
		assertNoSecrets(t, res.Reason+res.Err.Error(), tokA)
	}
}

func TestRedactURLError(t *testing.T) {
	err := &url.Error{Op: "Post", URL: "https://example.com/3/device/" + tokA, Err: errors.New("dial " + tokA + " failed")}
	got := redact(err, tokA)
	if strings.Contains(got.Error(), tokA) || !strings.Contains(got.Error(), MaskToken(tokA)) {
		t.Fatalf("redacted = %q", got)
	}
	if !errors.Is(got, err.Err) {
		t.Fatal("cause lost")
	}
}

func TestClientExpiredProviderToken(t *testing.T) {
	expired := response{Status: 403, Reason: "ExpiredProviderToken"}
	tests := []struct {
		name         string
		kind         Kind
		age          time.Duration
		wantOutcome  Outcome
		wantRequests int
		wantRefresh  bool // the second request (or the next send) uses a new token
	}{
		{"alert, old token: refresh and retry at once", KindAlert, 25 * time.Minute, OutcomeSent, 2, true},
		{"alert, young token: no refresh, no retry", KindAlert, 5 * time.Minute, OutcomeAuth, 1, false},
		{"voip, old token: refresh but never retry", KindVoIP, 25 * time.Minute, OutcomeAuth, 1, true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			clock := newFakeClock()
			srv := newFakeAPNs(t, expired)
			c, _ := newTestClient(t, srv, func(cfg *ClientConfig) { cfg.Clock = clock.Now })
			clock.Advance(tt.age)
			n := alertNote(tokA)
			if tt.kind == KindVoIP {
				n = voipNote(tokA)
			}
			res := c.Send(context.Background(), n)
			if res.Outcome != tt.wantOutcome || len(srv.requests()) != tt.wantRequests {
				t.Fatalf("result %+v, %d requests", res, len(srv.requests()))
			}
			// One more send shows which token is current now.
			if r := c.Send(context.Background(), alertNote(tokA)); r.Outcome != OutcomeSent {
				t.Fatalf("follow-up send: %+v", r)
			}
			reqs := srv.requests()
			first, last := reqs[0].Header.Get("authorization"), reqs[len(reqs)-1].Header.Get("authorization")
			if (first != last) != tt.wantRefresh {
				t.Fatalf("token refreshed = %v, want %v", first != last, tt.wantRefresh)
			}
			wantSigned := 1
			if tt.wantRefresh {
				wantSigned = 2
			}
			if got := c.tokens.signedCount(); got != wantSigned {
				t.Fatalf("signed %d tokens, want %d", got, wantSigned)
			}
		})
	}
}

func TestClientReusesJWTAcrossSends(t *testing.T) {
	clock := newFakeClock()
	srv := newFakeAPNs(t)
	c, key := newTestClient(t, srv, func(cfg *ClientConfig) { cfg.Clock = clock.Now })
	t0 := clock.Now()
	for _, d := range []time.Duration{0, 10 * time.Minute, 49 * time.Minute, 50 * time.Minute, 70 * time.Minute} {
		clock.mu.Lock()
		clock.now = t0.Add(d)
		clock.mu.Unlock()
		if r := c.Send(context.Background(), alertNote(tokA)); r.Outcome != OutcomeSent {
			t.Fatal(r)
		}
	}
	var iats []int64
	for _, r := range srv.requests() {
		_, claims := verifyJWT(t, strings.TrimPrefix(r.Header.Get("authorization"), "bearer "), &key.PublicKey)
		iats = append(iats, int64(claims["iat"].(float64)))
	}
	want := []int64{t0.Unix(), t0.Unix(), t0.Unix(), t0.Add(50 * time.Minute).Unix(), t0.Add(50 * time.Minute).Unix()}
	for i := range want {
		if iats[i] != want[i] {
			t.Fatalf("iat sequence %v, want %v", iats, want)
		}
	}
}

func TestClientReusesConnection(t *testing.T) {
	srv := newFakeAPNs(t)
	c, _ := newTestClient(t, srv)
	var wg sync.WaitGroup
	for i := range 20 {
		wg.Go(func() {
			n := alertNote(tokA)
			if i%2 == 0 {
				n = voipNote(tokB)
			}
			if r := c.Send(context.Background(), n); r.Outcome != OutcomeSent {
				t.Error(r)
			}
		})
	}
	wg.Wait()
	for range 5 {
		c.Send(context.Background(), alertNote(tokA))
	}
	if got := srv.conns.Load(); got != 1 {
		t.Fatalf("%d TCP connections for 25 pushes, want 1", got)
	}
}

func TestClientRejectsHTTP1Server(t *testing.T) {
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	srv.Config.ErrorLog = log.New(io.Discard, "", 0) // the refused handshakes are expected
	srv.StartTLS()
	defer srv.Close()
	f := &fakeAPNs{Server: srv}
	c, _ := newTestClient(t, f)
	res := c.Send(context.Background(), alertNote(tokA))
	if res.Outcome != OutcomeTransient || res.Status != 0 {
		t.Fatalf("HTTP/1.1-only server accepted: %+v", res)
	}
}

// connectProxy is a minimal HTTP CONNECT proxy that counts tunnels.
func connectProxy(t *testing.T) (*httptest.Server, *atomic.Int32) {
	var tunnels atomic.Int32
	p := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect {
			http.Error(w, "CONNECT only", http.StatusMethodNotAllowed)
			return
		}
		upstream, err := net.Dial("tcp", r.Host)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		tunnels.Add(1)
		conn, buf, err := http.NewResponseController(w).Hijack()
		if err != nil {
			upstream.Close()
			return
		}
		_, _ = conn.Write([]byte("HTTP/1.1 200 Connection established\r\n\r\n"))
		go func() {
			defer upstream.Close()
			defer conn.Close()
			go func() { _, _ = io.Copy(upstream, bufio.NewReader(buf)) }()
			_, _ = io.Copy(conn, upstream)
		}()
	}))
	t.Cleanup(p.Close)
	return p, &tunnels
}

func TestClientThroughProxyAndCustomDialer(t *testing.T) {
	t.Run("http connect proxy", func(t *testing.T) {
		srv := newFakeAPNs(t)
		proxy, tunnels := connectProxy(t)
		proxyURL, _ := url.Parse(proxy.URL)
		c, _ := newTestClient(t, srv, func(cfg *ClientConfig) {
			cfg.Transport.Proxy = http.ProxyURL(proxyURL)
		})
		for range 3 {
			if r := c.Send(context.Background(), voipNote(tokA)); r.Outcome != OutcomeSent {
				t.Fatal(r)
			}
		}
		reqs := srv.requests()
		if tunnels.Load() != 1 || len(reqs) != 3 || reqs[0].Proto != 2 {
			t.Fatalf("tunnels %d, requests %d", tunnels.Load(), len(reqs))
		}
	})
	t.Run("custom dialer", func(t *testing.T) {
		srv := newFakeAPNs(t)
		var dials atomic.Int32
		c, _ := newTestClient(t, srv, func(cfg *ClientConfig) {
			cfg.Transport.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
				dials.Add(1)
				var d net.Dialer
				return d.DialContext(ctx, network, addr)
			}
		})
		for range 3 {
			if r := c.Send(context.Background(), alertNote(tokA)); r.Outcome != OutcomeSent {
				t.Fatal(r)
			}
		}
		if dials.Load() != 1 {
			t.Fatalf("dialer used %d times, want 1", dials.Load())
		}
	})
}

func TestClientDryRun(t *testing.T) {
	srv := newFakeAPNs(t)
	var logs logBuffer
	c, err := NewClient(ClientConfig{DryRun: true, SandboxURL: srv.URL, Logger: logs.logger()})
	if err != nil {
		t.Fatal(err)
	}
	for _, n := range []Notification{voipNote(tokA), alertNote(tokB)} {
		if r := c.Send(context.Background(), n); r.Outcome != OutcomeDryRun {
			t.Fatalf("result %+v", r)
		}
	}
	if len(srv.requests()) != 0 {
		t.Fatal("dry-run reached the server")
	}
	out := logs.String()
	for _, want := range []string{"apns-push-type=voip", "apns-expiration=0", "apns-collapse-id=c26eaee3",
		"apns-topic=com.example.simlink.voip", "apns-push-type=alert", MaskToken(tokA), "authorization=\"bearer <redacted>\"", "+86…00", "base64 chars"} {
		if !strings.Contains(out, want) {
			t.Errorf("dry-run log lacks %q:\n%s", want, out)
		}
	}
	assertNoSecrets(t, out, tokA, tokB, "+8613800138000", c.tokens.jwt)
}

func TestClientValidation(t *testing.T) {
	srv := newFakeAPNs(t)
	c, _ := newTestClient(t, srv)
	mod := func(f func(*Notification)) Notification {
		n := voipNote(tokA)
		f(&n)
		return n
	}
	tests := map[string]Notification{
		"uppercase token":      mod(func(n *Notification) { n.Token = strings.ToUpper(tokA) }),
		"path in token":        mod(func(n *Notification) { n.Token = "../../3/device/" + tokA }),
		"short token":          mod(func(n *Notification) { n.Token = "abcd" }),
		"no bundle":            mod(func(n *Notification) { n.BundleID = "" }),
		"bundle with newline":  mod(func(n *Notification) { n.BundleID = "com.example\r\nx: y" }),
		"unknown env":          mod(func(n *Notification) { n.Env = "staging" }),
		"voip without collaps": mod(func(n *Notification) { n.CollapseID = "" }),
		"alert with collapse":  mod(func(n *Notification) { n.Kind = KindAlert }),
		"no kind":              mod(func(n *Notification) { n.Kind = 0 }),
		"empty payload":        mod(func(n *Notification) { n.Payload = nil }),
		"oversized voip":       mod(func(n *Notification) { n.Payload = make([]byte, MaxVoIPPayloadBytes+1) }),
	}
	for name, n := range tests {
		t.Run(name, func(t *testing.T) {
			if r := c.Send(context.Background(), n); r.Outcome != OutcomeRejected || r.Attempts != 0 {
				t.Fatalf("result %+v", r)
			}
		})
	}
	if len(srv.requests()) != 0 {
		t.Fatal("invalid notification reached the server")
	}
}

func TestClientContextCancelStopsRetries(t *testing.T) {
	srv := newFakeAPNs(t, response{Status: 503}, response{Status: 503}, response{Status: 503})
	c, _ := newTestClient(t, srv, func(cfg *ClientConfig) { cfg.RetryBaseDelay = time.Hour })
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	start := time.Now()
	res := c.Send(ctx, alertNote(tokA))
	if res.Outcome != OutcomeTransient || res.Attempts != 1 || time.Since(start) > 5*time.Second {
		t.Fatalf("result %+v after %v", res, time.Since(start))
	}
}

func TestNewClientConfigErrors(t *testing.T) {
	_, p8 := testKey(t)
	tests := map[string]ClientConfig{
		"no key":          {KeyID: "K", TeamID: "T"},
		"no key id":       {KeyP8: p8, TeamID: "T"},
		"no team id":      {KeyP8: p8, KeyID: "K"},
		"bad key":         {KeyP8: []byte("x"), KeyID: "K", TeamID: "T"},
		"http base url":   {KeyP8: p8, KeyID: "K", TeamID: "T", SandboxURL: "http://example.com"},
		"base url w/path": {KeyP8: p8, KeyID: "K", TeamID: "T", ProductionURL: "https://example.com/3/device"},
	}
	for name, cfg := range tests {
		if _, err := NewClient(cfg); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}
