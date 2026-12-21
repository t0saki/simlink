package core_test

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/core/coretest"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/pdu"
	"simlink/gateway/internal/store"
)

type env struct {
	t     *testing.T
	ctx   context.Context
	svc   *core.Service
	st    *store.Store
	mdm   *coretest.Modem
	notif *coretest.Notifier
	clock modem.Clock
	stop  func()
}

type opt func(*envCfg)

type envCfg struct {
	path  string
	cfg   core.Config
	clock modem.Clock
	mdm   *coretest.Modem
}

func withPath(p string) opt           { return func(c *envCfg) { c.path = p } }
func withConfig(cfg core.Config) opt  { return func(c *envCfg) { c.cfg = cfg } }
func withClock(cl modem.Clock) opt    { return func(c *envCfg) { c.clock = cl } }
func withModem(m *coretest.Modem) opt { return func(c *envCfg) { c.mdm = m } }

func newEnv(t *testing.T, opts ...opt) *env {
	t.Helper()
	c := envCfg{path: ":memory:"}
	for _, o := range opts {
		o(&c)
	}
	ctx := context.Background()
	st, err := store.Open(ctx, c.path)
	if err != nil {
		t.Fatal(err)
	}
	if c.mdm == nil {
		c.mdm = coretest.NewModem()
	}
	n := coretest.NewNotifier(64)
	svc, err := core.New(ctx, core.Deps{Store: st, Modem: c.mdm, Clock: c.clock, Notifier: n}, c.cfg)
	if err != nil {
		t.Fatal(err)
	}
	e := &env{t: t, ctx: ctx, svc: svc, st: st, mdm: c.mdm, notif: n, clock: c.clock, stop: func() {}}
	t.Cleanup(func() {
		e.stop()
		svc.Close()
		st.Close()
	})
	return e
}

// run starts Service.Run until the test ends (or stop is called).
func (e *env) run() {
	ctx, cancel := context.WithCancel(e.ctx)
	done := make(chan error, 1)
	go func() { done <- e.svc.Run(ctx) }()
	e.stop = func() {
		cancel()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			e.t.Error("Run did not return")
		}
		e.stop = func() {}
	}
}

func eventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// syncAll pulls the whole log from "0" in pages of limit.
func (e *env) syncAll(limit int) ([]store.Change, string) {
	e.t.Helper()
	cursor := "0"
	var all []store.Change
	for {
		p, err := e.svc.Sync(e.ctx, cursor, limit)
		if err != nil {
			e.t.Fatal(err)
		}
		all = append(all, p.Events...)
		cursor = p.Next
		if !p.HasMore {
			return all, cursor
		}
	}
}

func messagesIn(t *testing.T, changes []store.Change) map[string]store.Message {
	t.Helper()
	out := map[string]store.Message{}
	for _, c := range changes {
		switch c.Type {
		case store.ChangeMessageUpsert:
			var m store.Message
			if err := json.Unmarshal(c.Data, &m); err != nil {
				t.Fatal(err)
			}
			out[m.ID] = m
		case store.ChangeMessageDelete:
			var d struct{ ID string }
			json.Unmarshal(c.Data, &d)
			delete(out, d.ID)
		}
	}
	return out
}

func (e *env) messages() []store.Message {
	e.t.Helper()
	var out []store.Message
	all, _ := e.syncAll(500)
	for _, m := range messagesIn(e.t, all) {
		out = append(out, m)
	}
	return out
}

func (e *env) inbound() []store.Message {
	var out []store.Message
	for _, m := range e.messages() {
		if m.Direction == store.DirIn {
			out = append(out, m)
		}
	}
	return out
}

func isErr(err error, target *core.Error) bool { return errors.Is(err, target) }

// ---------------------------------------------------------------- sync

func TestSyncCursorsAndPaging(t *testing.T) {
	e := newEnv(t)
	for i := 0; i < 5; i++ {
		if _, created, err := e.svc.SendMessage(e.ctx, "d", "10086", "hi", ""); err != nil || !created {
			t.Fatal(err)
		}
	}
	p1, err := e.svc.Sync(e.ctx, "0", 2)
	if err != nil {
		t.Fatal(err)
	}
	// A paged snapshot carries the head it began at (5) in its cursor.
	if len(p1.Events) != 2 || !p1.HasMore || p1.Events[0].Seq != 1 || p1.Next != e.st.Epoch()+":2:5" {
		t.Fatalf("page 1: %+v", p1)
	}
	p2, _ := e.svc.Sync(e.ctx, p1.Next, 2)
	p3, _ := e.svc.Sync(e.ctx, p2.Next, 2)
	if len(p2.Events) != 2 || !p2.HasMore || len(p3.Events) != 1 || p3.HasMore {
		t.Fatalf("pages: %+v %+v", p2, p3)
	}
	empty, _ := e.svc.Sync(e.ctx, p3.Next, 10)
	if len(empty.Events) != 0 || empty.Next != p3.Next || empty.HasMore {
		t.Fatalf("empty page: %+v", empty)
	}
	if b, _ := json.Marshal(empty); !strings.Contains(string(b), `"events":[]`) {
		t.Errorf("empty events must be [] not null: %s", b)
	}
	// Empty log: next is "<epoch>:0".
	fresh := newEnv(t)
	p, _ := fresh.svc.Sync(fresh.ctx, "0", 10)
	if p.Next != fresh.st.Epoch()+":0" || len(p.Events) != 0 {
		t.Errorf("fresh: %+v", p)
	}

	epoch := e.st.Epoch()
	for _, bad := range []string{"nope", "999999", epoch + ":999999", "beef0000:1", epoch + ":", epoch + ":-1", epoch + ":+1", epoch + ":1x", ":1", ""} {
		if _, err := e.svc.Sync(e.ctx, bad, 10); !isErr(err, core.ErrCursorExpired) {
			t.Errorf("since=%q: %v, want 410", bad, err)
		}
	}
	// A reset changes the epoch: an old cursor that is not ahead still fails.
	if err := e.st.Reset(e.ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.Sync(e.ctx, epoch+":1", 10); !isErr(err, core.ErrCursorExpired) {
		t.Errorf("old epoch accepted: %v", err)
	}
}

func TestFirstSyncIsCompacted(t *testing.T) {
	e := newEnv(t)
	e.run()
	a, _, _ := e.svc.SendMessage(e.ctx, "d", "10086", "kept", "c1")
	b, _, _ := e.svc.SendMessage(e.ctx, "d", "10086", "deleted", "c2")
	eventually(t, "both sent", func() bool { return len(e.mdm.Sent()) == 2 })
	eventually(t, "statuses settled", func() bool {
		for _, m := range e.messages() {
			if m.Status != store.StatusSent {
				return false
			}
		}
		return true
	})
	if err := e.svc.DeleteMessage(e.ctx, b.ID); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.DeleteThread(e.ctx, "+8613800138000", 1); err != nil {
		t.Fatal(err)
	}
	all, cursor := e.syncAll(1)
	if len(all) != 1 || all[0].Type != store.ChangeMessageUpsert {
		t.Fatalf("snapshot = %+v", all)
	}
	var m store.Message
	json.Unmarshal(all[0].Data, &m)
	if m.ID != a.ID || m.Status != store.StatusSent || m.ClientID != "c1" {
		t.Errorf("snapshot message %+v", m)
	}
	// The last snapshot page jumps to the head, past the delete markers.
	var head int64
	e.st.View(e.ctx, func(tx *store.Tx) error { head, _ = tx.HeadSeq(e.ctx); return nil })
	if cursor != e.st.Epoch()+":"+itoa(head) {
		t.Errorf("cursor %s, head %d", cursor, head)
	}
	// An incremental sync from before the deletes still sees them.
	inc, _ := e.svc.Sync(e.ctx, e.st.Epoch()+":1", 500)
	types := map[string]bool{}
	for _, c := range inc.Events {
		types[c.Type] = true
	}
	if !types[store.ChangeMessageDelete] || !types[store.ChangeThreadDelete] {
		t.Errorf("incremental sync misses tombstones: %v", types)
	}
}

func itoa(n int64) string { b, _ := json.Marshal(n); return string(b) }

func TestPrunedTombstonesExpireOldCursors(t *testing.T) {
	clk := coretest.NewClock(time.UnixMilli(1_800_000_000_000))
	e := newEnv(t, withClock(clk), withConfig(core.Config{TombstoneRetention: time.Hour}))
	m, _, _ := e.svc.SendMessage(e.ctx, "d", "10086", "x", "")
	old, _ := e.svc.Sync(e.ctx, "0", 10)
	e.svc.DeleteMessage(e.ctx, m.ID)
	clk.Advance(2 * time.Hour)
	e.run() // housekeeping runs at start
	eventually(t, "prune", func() bool {
		_, err := e.svc.Sync(e.ctx, old.Next, 10)
		return isErr(err, core.ErrCursorExpired)
	})
}

// ---------------------------------------------------------------- sending

func TestSendValidationAndIdempotency(t *testing.T) {
	e := newEnv(t, withConfig(core.Config{SMSMaxChars: 5, SendPerMinute: 3}))
	e.run()
	m, created, err := e.svc.SendMessage(e.ctx, "d", "１３８００１３８０００", "hi", "k1")
	if err != nil || !created || m.Peer != "+8613800138000" || m.Status != store.StatusQueued || !m.Read || m.ClientID != "k1" {
		t.Fatalf("send: %+v %v %v", m, created, err)
	}
	// Same client_id: the original, whatever the request says now, even
	// with an invalid recipient and the module offline.
	e.mdm.SetStatus(modem.Status{Online: false})
	waitOnline(t, e, false)
	again, created, err := e.svc.SendMessage(e.ctx, "d", "Apple", strings.Repeat("x", 99), "k1")
	if err != nil || created || again.ID != m.ID {
		t.Fatalf("retry: %+v %v %v", again, created, err)
	}
	if _, _, err := e.svc.SendMessage(e.ctx, "d", "10086", "hi", "k2"); !isErr(err, core.ErrModemOffline) {
		t.Errorf("offline: %v", err)
	}
	e.mdm.SetStatus(modem.Status{Online: true, IMSRegistered: true})
	waitOnline(t, e, true)
	for _, bad := range []string{"Apple", "abc!!", "12", "", "anonymous"} {
		if _, _, err := e.svc.SendMessage(e.ctx, "d", bad, "x", ""); !isErr(err, core.ErrBadRequest) {
			t.Errorf("to=%q: %v", bad, err)
		}
	}
	if _, _, err := e.svc.SendMessage(e.ctx, "d", "10086", "", ""); !isErr(err, core.ErrBadRequest) {
		t.Errorf("empty body: %v", err)
	}
	// Five code points pass, six do not; an emoji is one code point.
	if _, _, err := e.svc.SendMessage(e.ctx, "d", "10086", "😀😀😀😀😀", ""); err != nil {
		t.Errorf("5 emoji: %v", err)
	}
	if _, _, err := e.svc.SendMessage(e.ctx, "d", "10086", "😀😀😀😀😀😀", ""); !isErr(err, core.ErrTooLong) {
		t.Errorf("6 emoji: %v", err)
	}
	// Rate limit: 3 new messages a minute per device (k1 + emoji already used 2).
	if _, _, err := e.svc.SendMessage(e.ctx, "d", "10086", "a", ""); err != nil {
		t.Errorf("third: %v", err)
	}
	if _, _, err := e.svc.SendMessage(e.ctx, "d", "10086", "a", ""); !isErr(err, core.ErrRateLimited) {
		t.Errorf("fourth: %v", err)
	}
	if _, _, err := e.svc.SendMessage(e.ctx, "other", "10086", "a", ""); err != nil {
		t.Errorf("other device limited: %v", err)
	}
	// Retries are not rate limited.
	if _, _, err := e.svc.SendMessage(e.ctx, "d", "10086", "a", "k1"); err != nil {
		t.Errorf("retry limited: %v", err)
	}
	// The client_id survives deletion of its message.
	e.svc.DeleteMessage(e.ctx, m.ID)
	gone, created, err := e.svc.SendMessage(e.ctx, "d", "10086", "hi", "k1")
	if err != nil || created || gone.ID != m.ID {
		t.Errorf("after delete: %+v %v %v", gone, created, err)
	}
}

func waitOnline(t *testing.T, e *env, online bool) {
	t.Helper()
	eventually(t, "status applied", func() bool { return e.svc.ModemStatus().Online == online })
}

// pair registers a device so notifications have a target.
func (e *env) pair() core.PairResult {
	e.t.Helper()
	code, _, err := e.svc.CreatePairingCode(e.ctx)
	if err != nil {
		e.t.Fatal(err)
	}
	res, err := e.svc.Pair(e.ctx, core.PairRequest{Code: code, DeviceName: "test", Source: "test"})
	if err != nil {
		e.t.Fatal(err)
	}
	return res
}

func TestSenderLifecycle(t *testing.T) {
	e := newEnv(t)
	e.mdm.OnSend(func(ctx context.Context, to, text string) error {
		switch text {
		case "fail":
			return errors.New("CMS ERROR 500")
		case "offline":
			return modem.ErrOffline
		}
		return nil
	})
	e.run()
	ok, _, _ := e.svc.SendMessage(e.ctx, "d", "+86 138 0013 8000", "hello", "")
	bad, _, _ := e.svc.SendMessage(e.ctx, "d", "10086", "fail", "")
	off, _, _ := e.svc.SendMessage(e.ctx, "d", "10086", "offline", "")
	eventually(t, "all settled", func() bool {
		ms := map[string]store.Message{}
		for _, m := range e.messages() {
			ms[m.ID] = m
		}
		return ms[ok.ID].Status == store.StatusSent && ms[bad.ID].Status == store.StatusFailed && ms[off.ID].Status == store.StatusFailed
	})
	if got := e.mdm.Sent(); len(got) != 1 || got[0].To != "+8613800138000" || got[0].Text != "hello" {
		t.Errorf("sent %+v", got)
	}
	ms := map[string]store.Message{}
	for _, m := range e.messages() {
		ms[m.ID] = m
	}
	if ms[bad.ID].Error == "" || ms[off.ID].Error == "" || ms[off.ID].Error == ms[bad.ID].Error || ms[ok.ID].Error != "" {
		t.Errorf("errors: %q %q %q", ms[ok.ID].Error, ms[bad.ID].Error, ms[off.ID].Error)
	}
}

func TestSendsAreSerialAndQueued(t *testing.T) {
	e := newEnv(t)
	release := make(chan struct{})
	e.mdm.OnSend(func(ctx context.Context, to, text string) error {
		<-release
		return nil
	})
	e.run()
	a, _, _ := e.svc.SendMessage(e.ctx, "d", "10086", "a", "")
	b, _, _ := e.svc.SendMessage(e.ctx, "d", "10086", "b", "")
	first := <-e.mdm.SendCalls()
	if first.Text != "a" {
		t.Fatalf("first send %q", first.Text)
	}
	select {
	case c := <-e.mdm.SendCalls():
		t.Fatalf("second send %q started before the first finished", c.Text)
	case <-time.After(50 * time.Millisecond):
	}
	status := func(id string) string {
		for _, m := range e.messages() {
			if m.ID == id {
				return m.Status
			}
		}
		return ""
	}
	if status(a.ID) != store.StatusSending || status(b.ID) != store.StatusQueued {
		t.Errorf("statuses %s %s", status(a.ID), status(b.ID))
	}
	close(release)
	eventually(t, "both sent", func() bool { return status(a.ID) == store.StatusSent && status(b.ID) == store.StatusSent })
}

func TestRestartFailsInterruptedSends(t *testing.T) {
	path := filepath.Join(t.TempDir(), "gw.sqlite")
	mdm := coretest.NewModem()
	block := make(chan struct{})
	defer close(block)
	mdm.OnSend(func(ctx context.Context, to, text string) error {
		select {
		case <-block:
		case <-ctx.Done():
		}
		return ctx.Err()
	})
	ctx := context.Background()
	st, _ := store.Open(ctx, path)
	svc, err := core.New(ctx, core.Deps{Store: st, Modem: mdm}, core.Config{SendDrain: 50 * time.Millisecond})
	if err != nil {
		t.Fatal(err)
	}
	runCtx, cancel := context.WithCancel(ctx)
	done := make(chan error)
	go func() { done <- svc.Run(runCtx) }()
	sending, _, _ := svc.SendMessage(ctx, "d", "10086", "in flight", "s1")
	<-mdm.SendCalls()
	queued, _, _ := svc.SendMessage(ctx, "d", "10086", "waiting", "s2")
	cancel()
	<-done
	st.Close()

	e := newEnv(t, withPath(path))
	e.run()
	ms := map[string]store.Message{}
	for _, m := range e.messages() {
		ms[m.ID] = m
	}
	for _, id := range []string{sending.ID, queued.ID} {
		if ms[id].Status != store.StatusFailed || ms[id].Error == "" {
			t.Errorf("%s after restart: %+v", id, ms[id])
		}
	}
	// Only the one handed to the module may have gone out; the queued one
	// says plainly that it was not sent.
	if ms[sending.ID].Error == ms[queued.ID].Error || strings.Contains(ms[queued.ID].Error, "可能已发出") {
		t.Errorf("reasons: sending %q, queued %q", ms[sending.ID].Error, ms[queued.ID].Error)
	}
	time.Sleep(50 * time.Millisecond)
	if len(e.mdm.Sent()) != 0 {
		t.Errorf("re-sent after restart: %+v", e.mdm.Sent())
	}
	// The idempotency key still answers with the (now failed) message.
	m, created, _ := e.svc.SendMessage(e.ctx, "d", "10086", "in flight", "s1")
	if created || m.ID != sending.ID || m.Status != store.StatusFailed {
		t.Errorf("retry after restart: %+v %v", m, created)
	}
}

// A shutdown while an SMS is being sent lets the send finish (within
// SendDrain) instead of cutting a long SMS between parts, and records it.
func TestShutdownLetsInFlightSendFinish(t *testing.T) {
	path := filepath.Join(t.TempDir(), "gw.sqlite")
	mdm := coretest.NewModem()
	release := make(chan struct{})
	cancelledEarly := make(chan bool, 1)
	mdm.OnSend(func(ctx context.Context, to, text string) error {
		<-release
		cancelledEarly <- ctx.Err() != nil
		return ctx.Err()
	})
	ctx := context.Background()
	st, _ := store.Open(ctx, path)
	svc, err := core.New(ctx, core.Deps{Store: st, Modem: mdm}, core.Config{SendDrain: 5 * time.Second})
	if err != nil {
		t.Fatal(err)
	}
	runCtx, cancel := context.WithCancel(ctx)
	done := make(chan error)
	go func() { done <- svc.Run(runCtx) }()
	m, _, _ := svc.SendMessage(ctx, "d", "10086", "in flight", "")
	<-mdm.SendCalls()
	cancel()
	select {
	case <-done:
		t.Fatal("Run returned while an SMS was still being sent")
	case <-time.After(100 * time.Millisecond):
	}
	close(release)
	if <-cancelledEarly {
		t.Error("the send was cancelled by the shutdown")
	}
	<-done
	st.Close()

	e := newEnv(t, withPath(path))
	for _, got := range e.messages() {
		if got.ID == m.ID && (got.Status != store.StatusSent || got.Error != "") {
			t.Errorf("after restart: %+v", got)
		}
	}
}

// ---------------------------------------------------------------- threads, calls

func TestThreadsAndHiddenPeer(t *testing.T) {
	e := newEnv(t)
	e.run()
	deliver(t, e, "anonymous", "无主叫短信", 1)
	deliver(t, e, "+8613800138000", "hello", 2)
	eventually(t, "two inbound", func() bool { return len(e.inbound()) == 2 })
	var hidden store.Message
	for _, m := range e.inbound() {
		if m.Peer == "" {
			hidden = m
		}
	}
	if hidden.ID == "" || hidden.Read || hidden.Status != store.StatusReceived || hidden.ClientID != "" {
		t.Fatalf("hidden: %+v", hidden)
	}
	if n, _ := e.svc.Badge(e.ctx, "d"); n != 2 {
		t.Errorf("badge %d", n)
	}
	if err := e.svc.ReadThread(e.ctx, "", hidden.TS); err != nil {
		t.Fatal(err)
	}
	if n, _ := e.svc.Badge(e.ctx, "d"); n != 1 {
		t.Errorf("badge after read %d", n)
	}
	// A bound before the message leaves it alone.
	if err := e.svc.DeleteThread(e.ctx, "", hidden.TS-1); err != nil {
		t.Fatal(err)
	}
	if len(e.inbound()) != 2 {
		t.Error("delete with an earlier bound removed the message")
	}
	if err := e.svc.DeleteThread(e.ctx, "", hidden.TS); err != nil {
		t.Fatal(err)
	}
	if len(e.inbound()) != 1 {
		t.Error("hidden thread not deleted")
	}
	// The read and delete events carry the bound.
	all, _ := e.syncAll(500)
	var sawRead bool
	for _, c := range all {
		if c.Type == store.ChangeThreadRead {
			sawRead = strings.Contains(string(c.Data), `"peer":""`) && strings.Contains(string(c.Data), `"up_to_ts":`)
		}
	}
	if !sawRead {
		t.Error("thread.read missing from snapshot")
	}
	if err := e.svc.DeleteMessage(e.ctx, "m_does_not_exist"); err != nil {
		t.Errorf("idempotent delete: %v", err)
	}
}

func TestCallsLifecycle(t *testing.T) {
	e := newEnv(t)
	e.pair()
	ch, cancel := e.svc.Subscribe("d1")
	defer cancel()
	c, err := e.svc.CreateCall(e.ctx, store.Call{ID: "C26EAEE3-2404-4C2C-BE39-A44BC0F511A8", Peer: "13800138000", Direction: store.DirIn})
	if err != nil {
		t.Fatal(err)
	}
	if c.ID != "c26eaee3-2404-4c2c-be39-a44bc0f511a8" || c.Peer != "+8613800138000" || c.Seen || !c.Live() {
		t.Fatalf("created %+v", c)
	}
	if ev := <-ch; ev.Name != core.EventCall || !strings.Contains(string(ev.Data), `"result":null`) {
		t.Errorf("event %s %s", ev.Name, ev.Data)
	}
	if n, ok := e.notif.Next(time.Second); !ok || n.Kind != "call" || n.Call.ID != c.ID {
		t.Errorf("voip notification %+v", n)
	}
	if _, err := e.svc.CreateCall(e.ctx, store.Call{ID: c.ID, Direction: store.DirIn}); !isErr(err, core.ErrConflict) {
		t.Errorf("duplicate: %v", err)
	}
	// Ready without a controller: ringing calls cannot be served.
	if _, err := e.svc.CallReady(e.ctx, "d1", c.ID); !isErr(err, core.ErrModemOffline) {
		t.Errorf("ready: %v", err)
	}
	if _, err := e.svc.CallReady(e.ctx, "d1", "nope"); !isErr(err, core.ErrNotFound) {
		t.Errorf("ready unknown: %v", err)
	}
	// Owner-only change: no event.
	if _, err := e.svc.UpdateCall(e.ctx, c.ID, func(x *store.Call) error { x.Owner = "d2"; return nil }); err != nil {
		t.Fatal(err)
	}
	select {
	case ev := <-ch:
		if ev.Name == core.EventCall {
			t.Errorf("owner change published %s", ev.Data)
		}
	case <-time.After(150 * time.Millisecond):
	}
	ended, err := e.svc.EndCall(e.ctx, c.ID, "")
	if err != nil || ended.Result != store.ResultMissed || ended.EndTS == 0 || ended.Seen {
		t.Fatalf("end: %+v %v", ended, err)
	}
	if n, ok := e.notif.Next(time.Second); !ok || n.Kind != "missed" || len(n.Targets) != 1 || n.Targets[0].Badge != 1 {
		t.Errorf("missed notification %+v", n)
	}
	if _, err := e.svc.EndCall(e.ctx, c.ID, ""); !isErr(err, core.ErrCallEnded) {
		t.Errorf("end twice: %v", err)
	}
	if _, err := e.svc.UpdateCall(e.ctx, c.ID, func(x *store.Call) error { x.Result = ""; return nil }); !isErr(err, core.ErrCallEnded) {
		t.Errorf("reopen: %v", err)
	}
	r, err := e.svc.CallReady(e.ctx, "d1", strings.ToUpper(c.ID))
	if err != nil || r.State != "ended" || r.Result != store.ResultMissed {
		t.Errorf("ready ended: %+v %v", r, err)
	}
	if err := e.svc.CallReject(e.ctx, "d1", c.ID); err != nil {
		t.Errorf("reject ended: %v", err)
	}
	if err := e.svc.CallHangup(e.ctx, "d1", "unknown"); err != nil {
		t.Errorf("hangup unknown: %v", err)
	}
	if err := e.svc.CallReject(e.ctx, "d1", "unknown"); !isErr(err, core.ErrNotFound) {
		t.Errorf("reject unknown: %v", err)
	}
	if n, _ := e.svc.Badge(e.ctx, "d1"); n != 1 {
		t.Errorf("badge %d", n)
	}
	// calls/seen: only start_ts ≤ bound.
	if err := e.svc.MarkCallsSeen(e.ctx, c.StartTS-1); err != nil {
		t.Fatal(err)
	}
	if n, _ := e.svc.Badge(e.ctx, "d1"); n != 1 {
		t.Errorf("badge after early bound %d", n)
	}
	e.svc.MarkCallsSeen(e.ctx, c.StartTS)
	if n, _ := e.svc.Badge(e.ctx, "d1"); n != 0 {
		t.Errorf("badge after seen %d", n)
	}
	got, _ := e.svc.GetCall(e.ctx, c.ID)
	if !got.Seen {
		t.Error("not seen")
	}
	// Outgoing calls are always seen; answered calls end as answered.
	out, _ := e.svc.CreateCall(e.ctx, store.Call{Peer: "10086", Direction: store.DirOut, Owner: "d1"})
	if !out.Seen || len(out.ID) != 36 {
		t.Errorf("outgoing %+v", out)
	}
	e.svc.MarkCallAnswered(e.ctx, out.ID, "d1")
	fin, _ := e.svc.EndCall(e.ctx, out.ID, "")
	if fin.Result != store.ResultAnswered || fin.AnswerTS == 0 {
		t.Errorf("outgoing end %+v", fin)
	}
}

type fakeCalls struct {
	hangups []string
}

func (f *fakeCalls) Ready(ctx context.Context, dev, id string) (string, string, error) {
	return "ringing", "", nil
}
func (f *fakeCalls) Reject(ctx context.Context, dev, id string) error { return nil }
func (f *fakeCalls) Hangup(ctx context.Context, dev, id string) error {
	f.hangups = append(f.hangups, dev+"/"+id)
	return nil
}

func TestHangupOwnership(t *testing.T) {
	e := newEnv(t)
	fc := &fakeCalls{}
	e.svc.SetCallController(fc)
	code, _, _ := e.svc.CreatePairingCode(e.ctx)
	owner, err := e.svc.Pair(e.ctx, core.PairRequest{Code: code, Source: "a"})
	if err != nil {
		t.Fatal(err)
	}
	c, _ := e.svc.CreateCall(e.ctx, store.Call{Peer: "10086", Direction: store.DirOut, Owner: owner.DeviceID})
	if err := e.svc.CallHangup(e.ctx, "d_other", c.ID); !isErr(err, core.ErrNotOwner) {
		t.Errorf("foreign hangup: %v", err)
	}
	if err := e.svc.CallHangup(e.ctx, owner.DeviceID, c.ID); err != nil || len(fc.hangups) != 1 {
		t.Errorf("owner hangup: %v %v", err, fc.hangups)
	}
	// Once the owner is unpaired anyone may hang up.
	e.svc.Unpair(e.ctx, owner.DeviceID)
	if err := e.svc.CallHangup(e.ctx, "d_other", c.ID); err != nil || len(fc.hangups) != 2 {
		t.Errorf("hangup after unpair: %v %v", err, fc.hangups)
	}
	// An unowned ringing call can be hung up by anyone.
	in, _ := e.svc.CreateCall(e.ctx, store.Call{Direction: store.DirIn})
	if err := e.svc.CallHangup(e.ctx, "d_x", in.ID); err != nil {
		t.Errorf("unowned: %v", err)
	}
	r, err := e.svc.CallReady(e.ctx, "d_x", in.ID)
	if err != nil || r.State != "ringing" || r.Result != "" {
		t.Errorf("ready via controller %+v %v", r, err)
	}
}

func TestPrepareDial(t *testing.T) {
	e := newEnv(t)
	if p, err := e.svc.PrepareDial("021-110"); err != nil || p != "021110" {
		t.Errorf("emergency allowed by default: %q %v", p, err)
	}
	blocked := newEnv(t, withConfig(core.Config{BlockEmergency: true}))
	for _, n := range []string{"110", "+86 21 119", "１１０", "112"} {
		if _, err := blocked.svc.PrepareDial(n); !isErr(err, core.ErrEmergency) {
			t.Errorf("%q: %v", n, err)
		}
	}
	if p, err := blocked.svc.PrepareDial("0755 1101234"); err != nil || p != "+867551101234" {
		t.Errorf("not emergency: %q %v", p, err)
	}
	if _, err := e.svc.PrepareDial("Apple"); !isErr(err, core.ErrBadRequest) {
		t.Errorf("bad number: %v", err)
	}
	m := coretest.NewModem()
	st := m.Status()
	st.InCall = true
	m.SetStatus(st)
	busy := newEnv(t, withModem(m))
	if _, err := busy.svc.PrepareDial("10086"); !isErr(err, core.ErrBusy) {
		t.Errorf("busy: %v", err)
	}
	m2 := coretest.NewModem()
	st2 := m2.Status()
	st2.IMSRegistered = false
	m2.SetStatus(st2)
	off := newEnv(t, withModem(m2))
	if _, err := off.svc.PrepareDial("10086"); !isErr(err, core.ErrModemOffline) {
		t.Errorf("no ims: %v", err)
	}
}

// ---------------------------------------------------------------- pairing

func TestPairingLifecycle(t *testing.T) {
	clk := coretest.NewClock(time.UnixMilli(1_800_000_000_000))
	e := newEnv(t, withClock(clk), withConfig(core.Config{PairPerMinute: 3}))
	code, exp, err := e.svc.CreatePairingCode(e.ctx)
	if err != nil || len(code) < 22 || !exp.Equal(clk.Now().Add(10*time.Minute)) {
		t.Fatalf("code %q %v %v", code, exp, err)
	}
	res, err := e.svc.Pair(e.ctx, core.PairRequest{Code: code, DeviceName: " 我的 iPhone ", Source: "1.2.3.4"})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(res.DeviceID, "d_") || len(res.Token) < 43 {
		t.Errorf("pair result %+v", res)
	}
	if k, err := decodeStd(res.PushKey); err != nil || len(k) != 32 {
		t.Errorf("push key %q", res.PushKey)
	}
	if _, err := e.svc.Pair(e.ctx, core.PairRequest{Code: code, Source: "5.6.7.8"}); !isErr(err, core.ErrBadCode) {
		t.Errorf("reuse: %v", err)
	}
	d, err := e.svc.Authenticate(e.ctx, res.Token)
	if err != nil || d.ID != res.DeviceID || d.Name != "我的 iPhone" {
		t.Errorf("auth %+v %v", d, err)
	}
	// Only the hash is stored.
	devs, _ := e.svc.ListPairedDevices(e.ctx)
	if len(devs) != 1 || strings.Contains(string(devs[0].TokenHash), res.Token) || len(devs[0].TokenHash) != 32 {
		t.Errorf("token not hashed: %+v", devs)
	}
	if _, err := e.svc.Authenticate(e.ctx, res.Token+"x"); !isErr(err, core.ErrUnauthorized) {
		t.Errorf("bad token: %v", err)
	}
	// Expiry.
	late, _, _ := e.svc.CreatePairingCode(e.ctx)
	clk.Advance(10*time.Minute + time.Millisecond)
	if _, err := e.svc.Pair(e.ctx, core.PairRequest{Code: late, Source: "9.9.9.9"}); !isErr(err, core.ErrBadCode) {
		t.Errorf("expired: %v", err)
	}
	// Rate limit per source: 3 a minute, counting failures.
	for i := 0; i < 3; i++ {
		e.svc.Pair(e.ctx, core.PairRequest{Code: "wrong", Source: "6.6.6.6"})
	}
	fresh, _, _ := e.svc.CreatePairingCode(e.ctx)
	if _, err := e.svc.Pair(e.ctx, core.PairRequest{Code: fresh, Source: "6.6.6.6"}); !isErr(err, core.ErrRateLimited) {
		t.Errorf("rate limit: %v", err)
	}
	clk.Advance(61 * time.Second)
	if _, err := e.svc.Pair(e.ctx, core.PairRequest{Code: fresh, Source: "6.6.6.6"}); err != nil {
		t.Errorf("after window: %v", err)
	}
	// Unpair: token dead, streams closed, hook told.
	var hooked string
	e.svc.SetUnpairHook(func(id string, key []byte) { hooked = id })
	ch, _ := e.svc.Subscribe(res.DeviceID)
	if err := e.svc.Unpair(e.ctx, res.DeviceID); err != nil {
		t.Fatal(err)
	}
	if _, ok := <-ch; ok {
		t.Error("stream not closed on unpair")
	}
	if hooked != res.DeviceID {
		t.Errorf("hook %q", hooked)
	}
	if _, err := e.svc.Authenticate(e.ctx, res.Token); !isErr(err, core.ErrUnauthorized) {
		t.Errorf("after unpair: %v", err)
	}
	if err := e.svc.Unpair(e.ctx, res.DeviceID); !isErr(err, core.ErrNotFound) {
		t.Errorf("unpair twice: %v", err)
	}
}

func TestSealedStaticKey(t *testing.T) {
	e := newEnv(t)
	key := []byte("0123456789abcdef0123456789abcdef")
	if _, ok, err := e.svc.DeviceIDByStaticKey(e.ctx, key); ok || err != nil {
		t.Fatalf("unknown key: %v %v", ok, err)
	}
	code, _, _ := e.svc.CreatePairingCode(e.ctx)
	res, err := e.svc.Pair(e.ctx, core.PairRequest{Code: code, StaticKey: key, Source: "x"})
	if err != nil {
		t.Fatal(err)
	}
	id, ok, err := e.svc.DeviceIDByStaticKey(e.ctx, key)
	if !ok || err != nil || id != res.DeviceID {
		t.Errorf("by key: %q %v %v", id, ok, err)
	}
	code2, _, _ := e.svc.CreatePairingCode(e.ctx)
	if _, err := e.svc.Pair(e.ctx, core.PairRequest{Code: code2, StaticKey: key, Source: "y"}); !isErr(err, core.ErrConflict) {
		t.Errorf("same key twice: %v", err)
	}
	ctx := core.WithSealedPeer(e.ctx, key)
	if k, ok := core.SealedPeer(ctx); !ok || string(k) != string(key) {
		t.Error("context round trip")
	}
	if _, ok := core.SealedPeer(e.ctx); ok {
		t.Error("plain context sealed")
	}
}

func TestDeviceInfoMergeAndDeadTokens(t *testing.T) {
	e := newEnv(t)
	code, _, _ := e.svc.CreatePairingCode(e.ctx)
	res, _ := e.svc.Pair(e.ctx, core.PairRequest{Code: code, DeviceName: "phone", Source: "x"})
	s := func(v string) *string { return &v }
	e.svc.UpdateDevice(e.ctx, res.DeviceID, store.DeviceInfo{Name: s("phone"), AppVersion: s("1.0 (12)")})
	e.svc.UpdateDevice(e.ctx, res.DeviceID, store.DeviceInfo{APNsToken: s("cdcd"), VoIPToken: s("abab"), PushEnv: s("sandbox"), BundleID: s("com.example.simlink")})
	e.svc.UpdateDevice(e.ctx, res.DeviceID, store.DeviceInfo{Name: s("")})
	targets, _ := e.svc.PushTargets(e.ctx)
	devs, _ := e.svc.ListPairedDevices(e.ctx)
	if len(targets) != 1 || targets[0].VoIPToken != "abab" || targets[0].BundleID != "com.example.simlink" || len(targets[0].PushKey) != 32 {
		t.Errorf("targets %+v", targets)
	}
	if devs[0].Name != "phone" || devs[0].AppVersion != "1.0 (12)" {
		t.Errorf("merge lost fields %+v", devs[0])
	}
	if err := e.svc.UpdateDevice(e.ctx, res.DeviceID, store.DeviceInfo{Locale: s(strings.Repeat("x", 600))}); !isErr(err, core.ErrBadRequest) {
		t.Errorf("long field: %v", err)
	}
	e.svc.ClearPushToken(e.ctx, res.DeviceID, store.VoIPToken, "stale")
	e.svc.ClearPushToken(e.ctx, res.DeviceID, store.APNsToken, "cdcd")
	targets, _ = e.svc.PushTargets(e.ctx)
	if targets[0].VoIPToken != "abab" || targets[0].APNsToken != "" {
		t.Errorf("dead token handling %+v", targets[0])
	}
	ok1, _ := e.svc.ClaimVoIPPush(e.ctx, "C1", res.DeviceID)
	ok2, _ := e.svc.ClaimVoIPPush(e.ctx, "c1", res.DeviceID)
	if !ok1 || ok2 {
		t.Errorf("voip claim %v %v", ok1, ok2)
	}
}

func decodeStd(s string) ([]byte, error) {
	var b []byte
	err := json.Unmarshal([]byte(`"`+s+`"`), &b)
	return b, err
}

// ---------------------------------------------------------------- hub

func TestHubCoalescesSync(t *testing.T) {
	h := core.NewHub(80*time.Millisecond, 8)
	ch, cancel := h.Subscribe("d")
	defer cancel()
	for i := int64(1); i <= 10; i++ {
		h.NotifySync(i)
	}
	ev := <-ch
	if ev.Name != core.EventSync || string(ev.Data) != `{"seq":10}` {
		t.Fatalf("got %s %s", ev.Name, ev.Data)
	}
	select {
	case ev := <-ch:
		t.Fatalf("extra event %s", ev.Data)
	case <-time.After(150 * time.Millisecond):
	}
	h.NotifySync(11)
	if ev := <-ch; string(ev.Data) != `{"seq":11}` {
		t.Errorf("second burst %s", ev.Data)
	}
	// Targeted events and slow subscribers.
	other, cancelOther := h.Subscribe("e")
	defer cancelOther()
	h.PublishTo("e", core.Event{Name: "x", Data: []byte("1")})
	if ev := <-other; ev.Name != "x" {
		t.Error("targeted event lost")
	}
	select {
	case ev := <-ch:
		t.Errorf("targeted event leaked: %s", ev.Name)
	default:
	}
	for i := 0; i < 20; i++ {
		h.PublishTo("e", core.Event{Name: "x", Data: []byte("1")})
	}
	n := 0
	for range other {
		n++
	}
	if n != 8 {
		t.Errorf("slow subscriber got %d buffered events before being dropped", n)
	}
	if h.Count() != 1 {
		t.Errorf("count %d", h.Count())
	}
	h.Close()
	if _, ok := <-ch; ok {
		t.Error("open after close")
	}
}

func TestStatusEvents(t *testing.T) {
	e := newEnv(t)
	ch, cancel := e.svc.Subscribe("d")
	defer cancel()
	e.run()
	st := e.mdm.Status()
	st.SMSUsed = 5 // not shown to the app: no event
	e.mdm.SetStatus(st)
	st.Online = false
	st.Operator, st.RAT, st.SignalBars = "", "", -1
	e.mdm.SetStatus(st)
	ev := <-ch
	if ev.Name != core.EventStatus || string(ev.Data) != `{"modem":{"online":false,"operator":null,"rat":null,"signal_bars":null,"ims_registered":true,"in_call":false}}` {
		t.Errorf("status event %s %s", ev.Name, ev.Data)
	}
	r := e.svc.Status()
	if r.SMSStorage == nil || r.SMSStorage.Used != 5 || r.ServerTS == 0 {
		t.Errorf("status %+v", r)
	}
	st.SMSUsed, st.SMSTotal = -1, -1
	e.mdm.SetStatus(st)
	eventually(t, "unknown storage", func() bool { return e.svc.Status().SMSStorage == nil })
	cfg := e.svc.ClientConfig()
	if cfg.SIM.Number != nil || cfg.SIM.Operator != nil || cfg.Limits.SMSMaxChars != 1000 || cfg.Media.PTime != 20 || cfg.Media.Codecs[0] != "pcmu" {
		t.Errorf("config %+v", cfg)
	}
}

func TestCallEventsGoToSink(t *testing.T) {
	e := newEnv(t)
	got := make(chan modem.Call, 1)
	e.svc.SetCallSink(func(c modem.Call) { got <- c })
	e.run()
	e.mdm.Emit(modem.CallEvent{Call: modem.Call{State: modem.CallRinging, Incoming: true, Number: "13800138000"}})
	select {
	case c := <-got:
		if c.State != modem.CallRinging || c.Number != "13800138000" {
			t.Errorf("sink got %+v", c)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("call event not forwarded")
	}
}

// ---------------------------------------------------------------- SMS ingest

var smsTime = time.Date(2026, 12, 21, 10, 0, 0, 0, time.FixedZone("", 8*3600))

func encodeDeliver(t *testing.T, from, text string, ref uint8) [][]byte {
	t.Helper()
	return encodeDeliverAt(t, from, text, ref, smsTime)
}

// encodeDeliverAt is encodeDeliver with a given service centre time stamp.
func encodeDeliverAt(t *testing.T, from, text string, ref uint8, at time.Time) [][]byte {
	t.Helper()
	parts, err := pdu.EncodeDeliver(pdu.DeliverParams{From: from, Text: text, Time: at, Ref: ref})
	if err != nil {
		t.Fatal(err)
	}
	return parts
}

// deliver puts a message into module storage starting at index and
// announces it.
func deliver(t *testing.T, e *env, from, text string, index int) {
	t.Helper()
	for i, p := range encodeDeliver(t, from, text, uint8(index)) {
		e.mdm.StoreSMS("ME", index*10+i, p)
	}
	e.mdm.Announce()
}

var longText = strings.Repeat("长短信的内容，", 12) + "完。" // 86 UCS2 units: two parts

func TestIngestOutOfOrderTwoPart(t *testing.T) {
	e := newEnv(t)
	dev := e.pair()
	e.run()
	parts := encodeDeliver(t, "+8613800138000", longText, 7)
	if len(parts) != 2 {
		t.Fatalf("%d parts", len(parts))
	}
	// Part 2 first, alone (as measured on the EC20: 0.35 s earlier).
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", 4, parts[1])}})
	eventually(t, "part 2 deleted", func() bool { return len(e.mdm.Deletes()) == 1 })
	if len(e.inbound()) != 0 {
		t.Fatal("delivered half a message")
	}
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", 3, parts[0])}})
	eventually(t, "message", func() bool { return len(e.inbound()) == 1 })
	m := e.inbound()[0]
	if m.Body != longText || m.Peer != "+8613800138000" || m.Status != store.StatusReceived || m.Read {
		t.Errorf("message %+v", m)
	}
	n, ok := e.notif.Next(2 * time.Second)
	if !ok || n.Kind != "sms" || n.Message.ID != m.ID || len(n.Targets) != 1 || n.Targets[0].DeviceID != dev.DeviceID || n.Targets[0].Badge != 1 {
		t.Errorf("notification %+v", n)
	}
	if e.mdm.Slots() != 0 {
		t.Error("parts left on the module")
	}
}

func TestIngestDuplicateAnnouncementsAndDeleteRetry(t *testing.T) {
	e := newEnv(t)
	e.run()
	e.mdm.FailDeletes(2)
	deliver(t, e, "10086", "【示例移动】余额 38.60 元", 1)
	deliver(t, e, "10086", "【示例移动】余额 38.60 元", 1) // re-announced: delete failed
	eventually(t, "two failed deletes used up", func() bool { return len(e.inbound()) == 1 })
	if e.mdm.Slots() != 1 {
		t.Fatalf("slots %d (delete should have failed)", e.mdm.Slots())
	}
	e.mdm.Announce() // the next scan finds it again; this delete works
	eventually(t, "deleted", func() bool { return e.mdm.Slots() == 0 })
	e.mdm.StoreSMS("ME", 99, encodeDeliver(t, "10086", "【示例移动】余额 38.60 元", 1)[0])
	e.mdm.Announce() // same PDU in another slot: still one message
	eventually(t, "deleted again", func() bool { return e.mdm.Slots() == 0 })
	time.Sleep(20 * time.Millisecond)
	if got := e.inbound(); len(got) != 1 || got[0].Peer != "10086" || got[0].Body != "【示例移动】余额 38.60 元" {
		t.Errorf("inbound %+v", got)
	}
	var total int
	e.st.View(e.ctx, func(tx *store.Tx) error { total, _, _ = tx.CountParts(e.ctx); return nil })
	if total != 1 {
		t.Errorf("parts stored %d", total)
	}
}

func TestIngestTimeoutDeliversIncomplete(t *testing.T) {
	e := newEnv(t, withConfig(core.Config{ReassemblyTimeout: 200 * time.Millisecond}))
	e.run()
	text := strings.Repeat("abcdefghij", 40) // 400 GSM chars: 3 parts
	parts := encodeDeliver(t, "Apple", text, 9)
	if len(parts) != 3 {
		t.Fatalf("%d parts", len(parts))
	}
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("SM", 1, parts[0]), e.mdm.StoreSMS("SM", 3, parts[2])}})
	time.Sleep(50 * time.Millisecond)
	if len(e.inbound()) != 0 {
		t.Fatal("delivered before the timeout")
	}
	eventually(t, "timeout delivery", func() bool { return len(e.inbound()) == 1 })
	m := e.inbound()[0]
	want := text[:153] + "…" + text[306:]
	if m.Body != want || m.Peer != "Apple" {
		t.Errorf("body %q", m.Body)
	}
	// The late part becomes its own message, marked as incomplete too, not lost.
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("SM", 2, parts[1])}})
	eventually(t, "late part delivered", func() bool { return len(e.inbound()) == 2 })
	for _, m := range e.inbound() {
		if m.Body != want && m.Body != "…"+text[153:306]+"…" {
			t.Errorf("late part body %q", m.Body)
		}
	}
}

func TestIngestIgnoresReportsKeepsInvalid(t *testing.T) {
	e := newEnv(t)
	e.run()
	report := []byte{0x00, 0x06, 0x01, 0x05, 0x81, 0x01, 0x80, 0xF6, 0x62, 0x21, 0x12, 0x01, 0x00, 0x00, 0x23, 0x62, 0x21, 0x12, 0x01, 0x00, 0x00, 0x23, 0x00}
	garbage := []byte{0x07, 0x91}
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", 1, report), e.mdm.StoreSMS("ME", 2, garbage)}})
	eventually(t, "both deleted", func() bool { return e.mdm.Slots() == 0 })
	time.Sleep(20 * time.Millisecond)
	if len(e.inbound()) != 0 {
		t.Errorf("report or garbage became a message: %+v", e.inbound())
	}
	var total, pending int
	e.st.View(e.ctx, func(tx *store.Tx) error { total, pending, _ = tx.CountParts(e.ctx); return nil })
	if total != 2 || pending != 0 {
		t.Errorf("parts %d pending %d", total, pending)
	}
}

// A message whose part 2 never came, then a new message reusing the same
// reference: the new one is assembled on its own, the old one is delivered
// incomplete when it times out, and nothing is spliced.
func TestIngestRefReuseKeepsMessagesApart(t *testing.T) {
	e := newEnv(t, withConfig(core.Config{ReassemblyTimeout: 300 * time.Millisecond}))
	e.run()
	first := encodeDeliverAt(t, "10086", strings.Repeat("a", 200), 5, smsTime)
	second := encodeDeliverAt(t, "10086", strings.Repeat("b", 200), 5, smsTime.Add(time.Minute))
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", 1, first[0])}})
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", 2, second[0])}})
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", 3, second[1])}})
	eventually(t, "second complete", func() bool { return len(e.inbound()) == 1 })
	if b := e.inbound()[0].Body; b != strings.Repeat("b", 200) {
		t.Fatalf("first delivery %q", b)
	}
	eventually(t, "old group times out", func() bool { return len(e.inbound()) == 2 })
	bodies := map[string]bool{}
	for _, m := range e.inbound() {
		bodies[m.Body] = true
	}
	if !bodies[strings.Repeat("a", 153)+"…"] || !bodies[strings.Repeat("b", 200)] {
		t.Errorf("bodies %v", bodies)
	}
}

// Two long messages from one sender with the same reference whose parts
// arrive interleaved must not be spliced together.
func TestIngestInterleavedSameRef(t *testing.T) {
	a, b := strings.Repeat("a", 200), strings.Repeat("b", 200)
	cases := []struct {
		name  string
		bTime time.Time
		order []string // "A1" = part 1 of message A
	}{
		{"same time stamp", smsTime, []string{"A1", "B1", "A2", "B2"}},
		{"later time stamp", smsTime.Add(30 * time.Second), []string{"A1", "B1", "A2", "B2"}},
		{"later time stamp, crossed", smsTime.Add(30 * time.Second), []string{"A1", "B1", "B2", "A2"}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e := newEnv(t, withConfig(core.Config{ReassemblyTimeout: time.Hour}))
			e.run()
			parts := map[string][]byte{}
			for i, p := range encodeDeliverAt(t, "10086", a, 5, smsTime) {
				parts["A"+itoa(int64(i+1))] = p
			}
			for i, p := range encodeDeliverAt(t, "10086", b, 5, c.bTime) {
				parts["B"+itoa(int64(i+1))] = p
			}
			for i, name := range c.order {
				e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", i, parts[name])}})
				eventually(t, "stored "+name, func() bool { return e.mdm.Slots() == 0 })
			}
			eventually(t, "both delivered", func() bool { return len(e.inbound()) >= 2 })
			time.Sleep(20 * time.Millisecond)
			bodies := map[string]bool{}
			for _, m := range e.inbound() {
				bodies[m.Body] = true
			}
			if len(e.inbound()) != 2 || !bodies[a] || !bodies[b] {
				t.Errorf("delivered %v", bodies)
			}
		})
	}
}

// A long message completed after a shorter one from the same peer gets a
// later ts, so a thread delete bounded by the shorter one (the last message
// the app saw) leaves it alone.
func TestIngestLongMessageTSFollowsDelivery(t *testing.T) {
	clk := coretest.NewClock(smsTime)
	e := newEnv(t, withClock(clk), withConfig(core.Config{ReassemblyTimeout: time.Hour}))
	e.run()
	long := encodeDeliver(t, "10086", strings.Repeat("l", 200), 9)
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", 1, long[0])}})
	eventually(t, "part 1 stored", func() bool { return e.mdm.Slots() == 0 })
	clk.Advance(10 * time.Second)
	deliver(t, e, "10086", "short", 2)
	eventually(t, "short delivered", func() bool { return len(e.inbound()) == 1 })
	short := e.inbound()[0]
	clk.Advance(10 * time.Second)
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", 3, long[1])}})
	eventually(t, "long delivered", func() bool { return len(e.inbound()) == 2 })
	if err := e.svc.DeleteThread(e.ctx, "10086", short.TS); err != nil {
		t.Fatal(err)
	}
	got := e.inbound()
	if len(got) != 1 || got[0].Body != strings.Repeat("l", 200) || got[0].TS <= short.TS {
		t.Errorf("after deleting up to the short message: %+v", got)
	}
}

func TestIngestPendingGroupSurvivesRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "gw.sqlite")
	clk := coretest.NewClock(time.Now())
	e := newEnv(t, withPath(path), withClock(clk))
	e.run()
	parts := encodeDeliver(t, "+6591234567", strings.Repeat("x", 200), 3)
	e.mdm.Emit(modem.SMSEvent{Parts: []modem.SMSPart{e.mdm.StoreSMS("ME", 1, parts[0])}})
	eventually(t, "stored and deleted", func() bool { return e.mdm.Slots() == 0 })
	e.stop()
	e.svc.Close()
	e.st.Close()

	clk.Advance(3 * time.Minute)
	e2 := newEnv(t, withPath(path), withClock(clk))
	e2.run()
	eventually(t, "delivered after restart", func() bool { return len(e2.inbound()) == 1 })
	if m := e2.inbound()[0]; m.Body != strings.Repeat("x", 153)+"…" || m.Peer != "+6591234567" {
		t.Errorf("message %+v", m)
	}
}
