package e2e

import (
	"net/http"
	"strings"
	"testing"
	"time"
)

// TestSealedThroughEdge: phone -> simlink-edge -> link -> sealed ->
// gateway, end to end, including both processes restarting.
func TestSealedThroughEdge(t *testing.T) {
	t.Parallel()
	e := newEnv(t, envOptions{sealed: true})

	raw, l := e.pairingLink()
	checkLink(t, e, raw, l, true)
	a := e.phoneFromLink("A", l)
	a.do("GET", "/v1/config", nil, 200)
	a.do("GET", "/v1/status", nil, 200)
	if d := a.sync(); d.next == "" {
		t.Fatal("no sync cursor")
	}
	ev := a.events()

	step(t, "messages", func() { flowMessages(t, e, a, ev) })
	step(t, "outgoing call", func() { flowOutgoingCall(t, e, a) })
	step(t, "missed call", func() { flowMissedCall(t, e, a) })

	b := e.newPhone("B")
	step(t, "incoming call, two devices", func() { flowIncomingCall(t, e, a, b) })

	step(t, "revoke kills sessions", func() {
		evB := b.events()
		if out, _ := e.cli("devices"); !strings.Contains(out, b.id()) || !strings.Contains(out, "sealed") {
			t.Fatalf("devices:\n%s", out)
		}
		e.cli("devices", "revoke", b.id())
		evB.ended(t, 5*time.Second)
		resp, err := b.try("GET", "/v1/status", nil)
		if err != nil || resp.Status != http.StatusUnauthorized {
			t.Fatalf("revoked device: %v %v", resp, err)
		}
		if out, _ := e.cli("devices"); strings.Contains(out, b.id()) || !strings.Contains(out, a.id()) {
			t.Fatalf("devices after revoke:\n%s", out)
		}
		a.do("GET", "/v1/status", nil, 200)
	})

	step(t, "gateway restart", func() {
		before := a.sync()
		var st0 statusJSON
		e.adminDo("GET", "/admin/status", nil, &st0)
		ev.s.Close()
		e.restartGateway()
		// The old x session is unknown to the new process: the client
		// re-handshakes transparently.
		after := a.sync()
		if len(after.messages) != len(before.messages) || len(after.calls) != len(before.calls) {
			t.Fatalf("after restart: %d messages, %d calls; before %d, %d",
				len(after.messages), len(after.calls), len(before.messages), len(before.calls))
		}
		var st1 statusJSON
		e.adminDo("GET", "/admin/status", nil, &st1)
		if st1.HomeKey != st0.HomeKey || st1.Health.Devices != 1 {
			t.Fatalf("status after restart: %+v", st1)
		}
		ev = a.events()
		e.control("POST", "/admin/sms", map[string]any{"from": "12345", "body": "after restart"}, nil)
		ev.next(t, "sync", 5*time.Second)
	})

	step(t, "edge restart", func() {
		e.edge.stop(t)
		ev.ended(t, 5*time.Second)
		if _, err := a.try("GET", "/v1/status", nil); err == nil {
			t.Fatal("request succeeded with the edge down")
		}
		e.startEdge()
		e.waitGateway()
		a.do("GET", "/v1/status", nil, 200)
		a.events() // the event stream connects (home's handshake answer verified)
	})

	e.stopAll()
}

// TestPlaintextLAN: the same flows against the plaintext LAN listener,
// with the simulated module driven through -dev-admin.
func TestPlaintextLAN(t *testing.T) {
	t.Parallel()
	e := newEnv(t, envOptions{})

	raw, l := e.pairingLink()
	checkLink(t, e, raw, l, false)
	a := e.phoneFromLink("A", l)
	a.do("GET", "/v1/config", nil, 200)
	// -dev-admin exposes the module controls, not device management.
	if code, _ := e.devAdmin("GET", "/admin/devices", nil, nil); code != http.StatusNotFound {
		t.Fatalf("GET /admin/devices on the LAN: %d", code)
	}
	ev := a.events()

	step(t, "messages", func() { flowMessages(t, e, a, ev) })
	step(t, "outgoing call", func() { flowOutgoingCall(t, e, a) })
	step(t, "incoming call", func() { flowIncomingCall(t, e, a) })
	step(t, "missed call", func() { flowMissedCall(t, e, a) })

	step(t, "unpair", func() {
		a.do("DELETE", "/v1/device", nil, http.StatusNoContent)
		ev.ended(t, 5*time.Second)
		if resp, err := a.try("GET", "/v1/status", nil); err != nil || resp.Status != http.StatusUnauthorized {
			t.Fatalf("after unpair: %v %v", resp, err)
		}
	})

	step(t, "gateway restart", func() {
		e.restartGateway()
		c := e.newPhone("C")
		if d := c.sync(); len(d.messages) < 2 || len(d.calls) < 3 {
			t.Fatalf("after restart: %d messages, %d calls", len(d.messages), len(d.calls))
		}
	})

	e.stopAll()
}

// step runs one stage of a scenario. The helpers hold the top-level test,
// so stages are not subtests; the log shows where a failure happened.
func step(t *testing.T, name string, f func()) {
	t.Helper()
	t.Logf("--- %s", name)
	f()
}
