package sealed

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/mux"
	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// devices is a settable DeviceLookup.
type devices struct {
	mu   sync.Mutex
	keys map[string]string // key -> device id
	// afterLookup, if set, runs after each lookup has read the table.
	afterLookup func(key []byte)
}

func (d *devices) DeviceIDByStaticKey(ctx context.Context, key []byte) (string, bool, error) {
	d.mu.Lock()
	id, ok := d.keys[string(key)]
	after := d.afterLookup
	d.mu.Unlock()
	if after != nil {
		after(key)
	}
	return id, ok, nil
}

func (d *devices) remove(key []byte) {
	d.mu.Lock()
	defer d.mu.Unlock()
	delete(d.keys, string(key))
}

func (d *devices) add(key noise.PublicKey, id string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.keys == nil {
		d.keys = map[string]string{}
	}
	d.keys[string(key[:])] = id
}

type phone struct {
	t    *testing.T
	key  noise.KeyPair
	home noise.PublicKey
}

func newPhone(t *testing.T, home noise.PublicKey) *phone {
	kp, err := noise.GenerateKeyPair()
	if err != nil {
		t.Fatal(err)
	}
	return &phone{t: t, key: kp, home: home}
}

func (p *phone) initiator(channel string) *noise.HandshakeState {
	hs, err := noise.NewHandshake(noise.Initiator, noise.Config{Prologue: prologue(channel), Static: p.key, RemoteStatic: p.home})
	if err != nil {
		p.t.Fatal(err)
	}
	return hs
}

type xs struct {
	sid      seal.SID
	ttl      int
	c2h, h2c *noise.CipherState
}

func (p *phone) handshakeX(s *Server) xs {
	p.t.Helper()
	return p.handshakeXFrom(s, "192.0.2.7")
}

func (p *phone) handshakeXFrom(s *Server, ip string) xs {
	p.t.Helper()
	hs := p.initiator("x")
	msg1, _ := hs.WriteMessage(nil)
	msg2, ok := s.ServeUnary(context.Background(), ip, seal.EncodeHandshakeRequest(msg1))
	if !ok {
		p.t.Fatal("handshake refused")
	}
	payload, err := hs.ReadMessage(msg2)
	if err != nil {
		p.t.Fatal(err)
	}
	info, err := seal.ParseSessionInfo(payload)
	if err != nil {
		p.t.Fatal(err)
	}
	c2h, h2c, _ := hs.Split()
	return xs{sid: info.SID, ttl: info.TTL, c2h: c2h, h2c: h2c}
}

func (p *phone) request(x xs, n uint64, method, path string, body []byte) []byte {
	env, err := seal.EncodeRequestEnvelope(seal.RequestHeader{Method: method, Path: path}, body)
	if err != nil {
		p.t.Fatal(err)
	}
	req, err := seal.SealRequest(x.c2h, x.sid, n, env)
	if err != nil {
		p.t.Fatal(err)
	}
	return req
}

func (p *phone) open(x xs, n uint64, resp []byte) (seal.ResponseHeader, []byte, error) {
	content, err := seal.OpenResponse(x.h2c, x.sid, n, resp)
	if err != nil {
		return seal.ResponseHeader{}, nil, err
	}
	return seal.DecodeResponseEnvelope(content)
}

type fixture struct {
	srv   *Server
	home  noise.KeyPair
	devs  *devices
	now   time.Time
	nowMu sync.Mutex
}

func (f *fixture) clock() time.Time {
	f.nowMu.Lock()
	defer f.nowMu.Unlock()
	return f.now
}

func (f *fixture) advance(d time.Duration) {
	f.nowMu.Lock()
	f.now = f.now.Add(d)
	f.nowMu.Unlock()
}

func newFixture(t *testing.T, h http.Handler, calls callconn.Handler, tweak func(*Config)) *fixture {
	t.Helper()
	home, _ := noise.GenerateKeyPair()
	f := &fixture{home: home, devs: &devices{}, now: time.Unix(1_800_000_000, 0)}
	cfg := Config{Static: home, Handler: h, Devices: f.devs, Calls: calls, Now: f.clock}
	if tweak != nil {
		tweak(&cfg)
	}
	srv, err := New(cfg)
	if err != nil {
		t.Fatal(err)
	}
	f.srv = srv
	return f
}

// echoAPI answers with what it saw.
func echoAPI() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		key, sealed := core.SealedPeer(r.Context())
		body, _ := io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.Header().Add("X-Multi", "a")
		w.Header().Add("X-Multi", "b")
		json.NewEncoder(w).Encode(map[string]any{
			"method": r.Method, "uri": r.URL.RequestURI(), "remote": r.RemoteAddr,
			"sealed": sealed, "key": key, "body": string(body), "ct": r.Header.Get("Content-Type"),
		})
	})
}

func TestXRequestRoundTrip(t *testing.T) {
	f := newFixture(t, echoAPI(), nil, nil)
	p := newPhone(t, f.home.Public)
	f.devs.add(p.key.Public, "d_1")
	x := p.handshakeX(f.srv)
	if x.ttl != 43200 {
		t.Errorf("ttl %d", x.ttl)
	}
	env, _ := seal.EncodeRequestEnvelope(seal.RequestHeader{Method: "POST", Path: "/v1/messages?x=1",
		Header: map[string]string{"content-type": "application/json", "host": "evil.example.com"}}, []byte(`{"a":1}`))
	req, _ := seal.SealRequest(x.c2h, x.sid, 5, env)
	resp, ok := f.srv.ServeUnary(context.Background(), "2001:db8::7", req)
	if !ok {
		t.Fatal("no answer")
	}
	hdr, body, err := p.open(x, 5, resp)
	if err != nil {
		t.Fatal(err)
	}
	if hdr.Status != 200 || hdr.Header["content-type"] != "application/json; charset=utf-8" || hdr.Header["x-multi"] != "a, b" {
		t.Errorf("header %+v", hdr)
	}
	var got map[string]any
	json.Unmarshal(body, &got)
	if got["method"] != "POST" || got["uri"] != "/v1/messages?x=1" || got["remote"] != "[2001:db8::7]:0" ||
		got["sealed"] != true || got["body"] != `{"a":1}` || got["ct"] != "application/json" {
		t.Errorf("handler saw %v", got)
	}
	// Replaying the same body is refused, and n below the window too.
	if resp, ok := f.srv.ServeUnary(context.Background(), "", req); !ok || !seal.IsSessionUnknown(resp) {
		t.Errorf("replay: %x %v", resp, ok)
	}
}

func TestXRejections(t *testing.T) {
	var calls int
	var mu sync.Mutex
	api := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		calls++
		mu.Unlock()
	})
	f := newFixture(t, api, nil, nil)
	p := newPhone(t, f.home.Public)
	f.devs.add(p.key.Public, "d_1")
	x := p.handshakeX(f.srv)
	ctx := context.Background()

	cases := []struct {
		name     string
		body     []byte
		wantOK   bool
		unknown  bool
		mutateID bool
	}{
		{name: "empty", body: nil},
		{name: "unknown type", body: []byte{0x07, 1, 2}},
		{name: "garbage handshake", body: append([]byte{seal.XHandshake}, bytes.Repeat([]byte{1}, 96)...)},
		{name: "unknown sid", body: p.request(xs{sid: seal.SID{1, 2, 3}, c2h: x.c2h}, 0, "GET", "/v1/status", nil), wantOK: true, unknown: true},
	}
	tampered := p.request(x, 9, "GET", "/v1/status", nil)
	tampered[len(tampered)-1] ^= 1
	cases = append(cases, struct {
		name     string
		body     []byte
		wantOK   bool
		unknown  bool
		mutateID bool
	}{name: "tampered", body: tampered})
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			resp, ok := f.srv.ServeUnary(ctx, "", c.body)
			if ok != c.wantOK || (c.unknown && !seal.IsSessionUnknown(resp)) {
				t.Fatalf("got %x %v", resp, ok)
			}
		})
	}
	// The tampered request did not burn n = 9.
	if resp, ok := f.srv.ServeUnary(ctx, "", p.request(x, 9, "GET", "/v1/status", nil)); !ok || seal.IsSessionUnknown(resp) {
		t.Fatalf("n=9 after forgery: %x", resp)
	}
	if calls != 1 {
		t.Errorf("handler ran %d times", calls)
	}
}

func TestSessionLimitsAndExpiry(t *testing.T) {
	f := newFixture(t, echoAPI(), nil, func(c *Config) { c.MaxPairingSessions = 3 })
	ctx := context.Background()
	p := newPhone(t, f.home.Public)
	f.devs.add(p.key.Public, "d_1")

	var sessions []xs
	for i := 0; i < 9; i++ {
		sessions = append(sessions, p.handshakeX(f.srv))
		f.advance(time.Second)
	}
	if n := f.srv.Sessions(); n != 8 {
		t.Fatalf("%d sessions for one device", n)
	}
	// The least recently used (the first) went.
	if resp, _ := f.srv.ServeUnary(ctx, "", p.request(sessions[0], 0, "GET", "/", nil)); !seal.IsSessionUnknown(resp) {
		t.Error("oldest session survived")
	}
	if resp, _ := f.srv.ServeUnary(ctx, "", p.request(sessions[1], 0, "GET", "/", nil)); seal.IsSessionUnknown(resp) {
		t.Error("second session evicted")
	}

	// Unknown keys get short sessions, capped as a group.
	var strangers []xs
	for i := 0; i < 4; i++ {
		s := newPhone(t, f.home.Public)
		x := s.handshakeX(f.srv)
		if x.ttl != 600 {
			t.Fatalf("pairing ttl %d", x.ttl)
		}
		strangers = append(strangers, x)
		f.advance(time.Second)
	}
	if n := f.srv.Sessions(); n != 8+3 {
		t.Fatalf("%d sessions", n)
	}

	// Expiry: pairing sessions after 10 min, device sessions after 12 h.
	f.advance(11 * time.Minute)
	if resp, _ := f.srv.ServeUnary(ctx, "", p.request(sessions[2], 0, "GET", "/", nil)); seal.IsSessionUnknown(resp) {
		t.Error("device session expired early")
	}
	f.advance(12 * time.Hour)
	if resp, _ := f.srv.ServeUnary(ctx, "", p.request(sessions[3], 0, "GET", "/", nil)); !seal.IsSessionUnknown(resp) {
		t.Error("device session outlived its ttl")
	}
}

// Pairing sessions are capped per source address (IPv6 by /64), and a
// full group evicts from the busiest source: a flood of handshakes from a
// few sources does not push out the session of a phone about to pair.
func TestPairingSessionsCappedPerSource(t *testing.T) {
	f := newFixture(t, echoAPI(), nil, func(c *Config) { c.MaxPairingSessions = 6 })
	ctx := context.Background()
	victim := newPhone(t, f.home.Public)
	vx := victim.handshakeXFrom(f.srv, "198.51.100.1")
	f.advance(time.Second)
	for i := 0; i < 20; i++ {
		newPhone(t, f.home.Public).handshakeXFrom(f.srv, fmt.Sprintf("2001:db8:1:2::%x", i+1))
		f.advance(time.Second)
	}
	if n := f.srv.Sessions(); n != 1+4 {
		t.Fatalf("%d sessions after a flood from one /64", n)
	}
	// Another source fills the group: the busiest source pays.
	for i := 0; i < 2; i++ {
		newPhone(t, f.home.Public).handshakeXFrom(f.srv, "203.0.113.9")
		f.advance(time.Second)
	}
	if n := f.srv.Sessions(); n != 6 {
		t.Fatalf("%d sessions", n)
	}
	if resp, _ := f.srv.ServeUnary(ctx, "198.51.100.1", victim.request(vx, 0, "POST", "/v1/pair", []byte(`{}`))); seal.IsSessionUnknown(resp) {
		t.Fatal("the flood evicted another source's pairing session")
	}
}

// A session that pairs leaves the group of pairing sessions, so later
// strangers cannot evict it.
func TestPairedSessionLeavesPairingGroup(t *testing.T) {
	var devs *devices
	api := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		key, _ := core.SealedPeer(r.Context())
		if r.URL.Path == "/v1/pair" {
			var pk noise.PublicKey
			copy(pk[:], key)
			devs.add(pk, "d_new")
			w.WriteHeader(http.StatusCreated)
			return
		}
		w.WriteHeader(http.StatusOK)
	})
	f := newFixture(t, api, nil, func(c *Config) { c.MaxPairingSessions = 3 })
	devs = f.devs
	ctx := context.Background()
	p := newPhone(t, f.home.Public)
	x := p.handshakeXFrom(f.srv, "198.51.100.1")
	resp, _ := f.srv.ServeUnary(ctx, "198.51.100.1", p.request(x, 0, "POST", "/v1/pair", []byte(`{}`)))
	if hdr, _, err := p.open(x, 0, resp); err != nil || hdr.Status != http.StatusCreated {
		t.Fatalf("pair: %+v %v", hdr, err)
	}
	f.advance(time.Second)
	for i := 0; i < 5; i++ {
		newPhone(t, f.home.Public).handshakeXFrom(f.srv, fmt.Sprintf("192.0.2.%d", i+1))
		f.advance(time.Second)
	}
	resp, _ = f.srv.ServeUnary(ctx, "198.51.100.1", p.request(x, 1, "GET", "/v1/status", nil))
	if seal.IsSessionUnknown(resp) {
		t.Fatal("the newly paired device's session was evicted as a pairing session")
	}
	if n := f.srv.Sessions(); n != 1+3 {
		t.Fatalf("%d sessions", n)
	}
}

func TestUnknownKeyIsMarkedSealed(t *testing.T) {
	// An unknown key may handshake on x; the handler gets the key in the
	// context and decides (httpapi only lets it pair).
	f := newFixture(t, echoAPI(), nil, nil)
	p := newPhone(t, f.home.Public)
	x := p.handshakeX(f.srv)
	resp, ok := f.srv.ServeUnary(context.Background(), "192.0.2.9", p.request(x, 0, "POST", "/v1/pair", []byte(`{}`)))
	if !ok {
		t.Fatal("refused")
	}
	_, body, err := p.open(x, 0, resp)
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	json.Unmarshal(body, &got)
	if got["sealed"] != true || got["remote"] != "192.0.2.9:0" {
		t.Errorf("%v", got)
	}
}

func TestDispatchFailures(t *testing.T) {
	api := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/panic":
			panic("boom")
		case "/big":
			w.Write(bytes.Repeat([]byte("x"), 2048))
		}
	})
	f := newFixture(t, api, nil, func(c *Config) { c.MaxResponse = 1024 })
	p := newPhone(t, f.home.Public)
	f.devs.add(p.key.Public, "d")
	x := p.handshakeX(f.srv)
	for i, path := range []string{"/panic", "/big"} {
		resp, ok := f.srv.ServeUnary(context.Background(), "", p.request(x, uint64(i), "GET", path, nil))
		if !ok {
			t.Fatal("no answer")
		}
		hdr, body, err := p.open(x, uint64(i), resp)
		if err != nil || hdr.Status != 500 || !strings.Contains(string(body), `"internal"`) {
			t.Errorf("%s: %+v %s %v", path, hdr, body, err)
		}
	}
	// A bad target inside an authenticated request is a sealed 400.
	env := []byte{0, 2, '{', '}'}
	req, _ := seal.SealRequest(x.c2h, x.sid, 7, env)
	resp, _ := f.srv.ServeUnary(context.Background(), "", req)
	if hdr, _, err := p.open(x, 7, resp); err != nil || hdr.Status != 400 {
		t.Errorf("bad envelope: %+v %v", hdr, err)
	}
}

// openEvents runs the e handshake as the phone over a mux stream.
func (p *phone) openEvents(t *testing.T, s *Server) (es *mux.Stream, h2c *noise.CipherState, done chan struct{}) {
	t.Helper()
	es, hs := edgeStream(t, mux.KindEvents)
	done = make(chan struct{})
	go func() { s.ServeEvents(context.Background(), hs); close(done) }()
	ini := p.initiator("e")
	msg1, _ := ini.WriteMessage(nil)
	es.Write(context.Background(), msg1)
	first, err := es.Read(context.Background())
	if err != nil {
		return es, nil, done
	}
	msg2, err := seal.NewChunkReader(bytes.NewReader(first), 0).ReadChunk()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := ini.ReadMessage(msg2); err != nil {
		t.Fatal(err)
	}
	_, h2c, _ = ini.Split()
	return es, h2c, done
}

func readEvent(t *testing.T, es *mux.Stream, h2c *noise.CipherState) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	b, err := es.Read(ctx)
	if err != nil {
		t.Fatal(err)
	}
	ct, err := seal.NewChunkReader(bytes.NewReader(b), 0).ReadChunk()
	if err != nil {
		t.Fatal(err)
	}
	text, err := seal.OpenEvent(h2c, ct)
	if err != nil {
		t.Fatal(err)
	}
	return string(text)
}

func TestEventsUnknownDeviceIsClosed(t *testing.T) {
	f := newFixture(t, echoAPI(), nil, nil)
	p := newPhone(t, f.home.Public)
	es, h2c, done := p.openEvents(t, f.srv)
	<-done
	if h2c != nil {
		t.Fatal("unknown device got a handshake answer")
	}
	if _, err := es.Read(context.Background()); err != io.EOF {
		t.Fatalf("got %v", err)
	}
}

func TestEventsRefusedHandlerEndsStream(t *testing.T) {
	api := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		w.Write([]byte(`{"error":{}}` + "\n\n"))
	})
	f := newFixture(t, api, nil, nil)
	p := newPhone(t, f.home.Public)
	f.devs.add(p.key.Public, "d")
	es, h2c, done := p.openEvents(t, f.srv)
	<-done
	if h2c == nil {
		t.Fatal("no handshake")
	}
	if _, err := es.Read(context.Background()); err != io.EOF {
		t.Fatalf("a refused stream leaked data: %v", err)
	}
}

func TestDropKeyEndsEverything(t *testing.T) {
	// The handler streams until its context ends.
	api := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(200)
		w.Write([]byte(": connected\n\n"))
		<-r.Context().Done()
	})
	callStarted := make(chan callconn.Conn, 1)
	calls := callconn.HandlerFunc(func(ctx context.Context, c callconn.Conn) {
		callStarted <- c
		for {
			if _, err := c.Recv(ctx); err != nil {
				return
			}
		}
	})
	f := newFixture(t, api, calls, nil)
	p := newPhone(t, f.home.Public)
	f.devs.add(p.key.Public, "d_gone")
	x := p.handshakeX(f.srv)
	es, h2c, done := p.openEvents(t, f.srv)
	if got := readEvent(t, es, h2c); got != ": connected" {
		t.Fatalf("event %q", got)
	}
	ces, chs := edgeStream(t, mux.KindCall)
	go f.srv.ServeCallStream(context.Background(), chs)
	ini := p.initiator("c")
	msg1, _ := ini.WriteMessage(nil)
	ces.Write(context.Background(), msg1)
	ces.Read(context.Background())
	<-callStarted

	f.srv.UnpairHook()("d_gone", p.key.Public[:])
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("event stream survived the unpair")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := ces.Read(ctx); err != io.EOF {
		t.Fatalf("call stream: %v", err)
	}
	if code, _ := ces.RemoteCloseCode(); code != CloseUnknownDevice {
		t.Errorf("call close code %d", code)
	}
	if resp, _ := f.srv.ServeUnary(context.Background(), "", p.request(x, 0, "GET", "/", nil)); !seal.IsSessionUnknown(resp) {
		t.Error("x session survived the unpair")
	}
}

// Any further DATA on an event stream after message 1 ends the stream: the
// phone never sends any, and unread data must not pile up at home.
func TestEventsDataAfterHandshakeEndsStream(t *testing.T) {
	api := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(200)
		w.Write([]byte(": connected\n\n"))
		<-r.Context().Done()
	})
	f := newFixture(t, api, nil, nil)
	p := newPhone(t, f.home.Public)
	f.devs.add(p.key.Public, "d")
	es, h2c, done := p.openEvents(t, f.srv)
	if got := readEvent(t, es, h2c); got != ": connected" {
		t.Fatalf("event %q", got)
	}
	es.Write(context.Background(), []byte("unexpected"))
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("event stream kept running with data queued")
	}
}

// A device unpaired while its call channel is between the paired check and
// the start of the call must still lose the channel.
func TestCallUnpairedDuringHandshakeIsClosed(t *testing.T) {
	calls := callconn.HandlerFunc(func(ctx context.Context, c callconn.Conn) {
		for {
			if _, err := c.Recv(ctx); err != nil {
				return
			}
		}
	})
	f := newFixture(t, echoAPI(), calls, nil)
	p := newPhone(t, f.home.Public)
	f.devs.add(p.key.Public, "d_lost")
	var once sync.Once
	// The lookup has seen the device; the unpair commits and its hook runs
	// before the handshake finishes.
	f.devs.afterLookup = func(key []byte) {
		once.Do(func() {
			f.devs.remove(key)
			f.srv.UnpairHook()("d_lost", key)
		})
	}
	es, hs := edgeStream(t, mux.KindCall)
	go f.srv.ServeCallStream(context.Background(), hs)
	msg1, _ := p.initiator("c").WriteMessage(nil)
	es.Write(context.Background(), msg1)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for {
		if _, err := es.Read(ctx); err != nil {
			if err != io.EOF {
				t.Fatalf("call channel of an unpaired device survived: %v", err)
			}
			break
		}
	}
	if code, _ := es.RemoteCloseCode(); code != CloseUnknownDevice {
		t.Errorf("close code %d", code)
	}
}

func TestCallUnknownDeviceAndNoHandler(t *testing.T) {
	for _, withHandler := range []bool{true, false} {
		var calls callconn.Handler
		if withHandler {
			calls = callconn.HandlerFunc(func(ctx context.Context, c callconn.Conn) { t.Error("handler ran") })
		}
		f := newFixture(t, echoAPI(), calls, nil)
		p := newPhone(t, f.home.Public)
		es, hs := edgeStream(t, mux.KindCall)
		go f.srv.ServeCallStream(context.Background(), hs)
		msg1, _ := p.initiator("c").WriteMessage(nil)
		es.Write(context.Background(), msg1)
		if _, err := es.Read(context.Background()); err != io.EOF {
			t.Fatalf("got %v", err)
		}
		if code, _ := es.RemoteCloseCode(); code != CloseUnknownDevice {
			t.Errorf("code %d", code)
		}
	}
}

// callPair sets up a call channel and returns the phone's view of it.
func callPair(t *testing.T, cfg func(*Config), handler callconn.HandlerFunc) (es *mux.Stream, c2h, h2c *noise.CipherState) {
	t.Helper()
	f := newFixture(t, echoAPI(), handler, cfg)
	p := newPhone(t, f.home.Public)
	f.devs.add(p.key.Public, "d_call")
	es, hs := edgeStream(t, mux.KindCall)
	go f.srv.ServeCallStream(context.Background(), hs)
	ini := p.initiator("c")
	msg1, _ := ini.WriteMessage(nil)
	es.Write(context.Background(), msg1)
	msg2, err := es.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := ini.ReadMessage(msg2); err != nil {
		t.Fatal(err)
	}
	c2h, h2c, _ = ini.Split()
	return es, c2h, h2c
}

func TestCallCloseDeliversQueuedMessages(t *testing.T) {
	es, _, h2c := callPair(t, nil, func(ctx context.Context, c callconn.Conn) {
		for i := 0; i < 3; i++ {
			c.Send(ctx, seal.EncodeAudio(uint32(i), []byte{0xFF}))
		}
		c.Close(4000, "done")
	})
	for i := 0; i < 3; i++ {
		ct, err := es.Read(context.Background())
		if err != nil {
			t.Fatalf("message %d: %v", i, err)
		}
		pt, err := h2c.Decrypt(nil, nil, ct)
		if err != nil {
			t.Fatal(err)
		}
		m, _ := seal.DecodeCallMessage(pt)
		if m.Seq != uint32(i) {
			t.Errorf("seq %d", m.Seq)
		}
	}
	if _, err := es.Read(context.Background()); err != io.EOF {
		t.Fatal(err)
	}
	if code, _ := es.RemoteCloseCode(); code != 4000 {
		t.Errorf("code %d", code)
	}
}

func TestCallSendOverflowKillsChannel(t *testing.T) {
	result := make(chan error, 1)
	// A tiny queue and a writer that cannot make progress: the fake edge
	// never reads and the mux queue on its side is one frame deep.
	es, _, _ := callPair(t, func(c *Config) { c.CallSendQueue = 2 }, func(ctx context.Context, c callconn.Conn) {
		var err error
		start := time.Now()
		for i := 0; i < 10_000 && err == nil; i++ {
			err = c.Send(ctx, seal.EncodeAudio(uint32(i), make([]byte, 160)))
		}
		if time.Since(start) > 2*time.Second {
			t.Errorf("Send blocked for %v", time.Since(start))
		}
		result <- err
		if _, err := c.Recv(ctx); err == nil {
			t.Error("Recv works on a dead channel")
		}
	})
	err := <-result
	if !errors.Is(err, ErrSendOverflow) {
		t.Fatalf("got %v", err)
	}
	_ = es
}

func TestCallDecryptFailureKillsChannel(t *testing.T) {
	got := make(chan error, 1)
	es, c2h, _ := callPair(t, nil, func(ctx context.Context, c callconn.Conn) {
		_, err := c.Recv(ctx)
		got <- err
	})
	ct, _ := c2h.Encrypt(nil, nil, []byte{seal.CallAudio, 0, 0, 0, 0})
	ct[0] ^= 1
	es.Write(context.Background(), ct)
	if err := <-got; err == nil {
		t.Fatal("tampered message accepted")
	}
	if _, err := es.Read(context.Background()); err != io.EOF {
		t.Fatal(err)
	}
	if code, _ := es.RemoteCloseCode(); code != CloseBroken {
		t.Errorf("code %d", code)
	}
}

func TestNewValidates(t *testing.T) {
	kp, _ := noise.GenerateKeyPair()
	if _, err := New(Config{Static: kp, Devices: &devices{}}); err == nil {
		t.Error("no handler accepted")
	}
	bad := kp
	bad.Public[0] ^= 1
	if _, err := New(Config{Static: bad, Handler: http.NotFoundHandler(), Devices: &devices{}}); err == nil {
		t.Error("inconsistent key accepted")
	}
}
