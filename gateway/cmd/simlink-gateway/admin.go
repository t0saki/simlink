package main

import (
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/httpapi"
	"simlink/gateway/internal/noise"
)

// The admin API on the unix socket. Everything httpapi.NewAdmin serves
// (pairing codes, devices, health) plus:
//
//	POST /admin/pair[?mode=lan]  → {"link", "code", "expires_ts", "mode"}
//	GET  /admin/status           → components, edge link, current call, health
//	GET  /admin/pushes           → the latest push results (no payloads)
//	/admin/sms, /admin/call, …   → the simulated module's controls (sim only)
//
// The socket has no authentication of its own: its file mode decides who
// may use it.
func (g *gateway) adminHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /admin/pair", g.adminPair)
	mux.HandleFunc("GET /admin/status", g.adminStatus)
	mux.HandleFunc("GET /admin/pushes", g.adminPushes)
	if g.sim != nil {
		g.registerSim(mux)
	}
	mux.Handle("/", httpapi.NewAdmin(g.svc, g.log))
	return mux
}

// lanHandler is the plaintext listener: /v1/* and the plaintext call
// channel, plus, with --dev-admin (simulated modem only), the controls
// development tools and UI tests drive, shaped like the Python mock's
// /admin/* endpoints.
func (g *gateway) lanHandler(api http.Handler, devAdmin bool) http.Handler {
	if !devAdmin {
		return api
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /admin/pair", g.adminPair)
	mux.HandleFunc("POST /admin/pair", g.adminPair)
	mux.HandleFunc("GET /admin/pushes", g.adminPushes)
	g.registerSim(mux)
	mux.HandleFunc("/admin/", func(w http.ResponseWriter, r *http.Request) {
		adminError(w, http.StatusNotFound, "not_found", "no such admin endpoint")
	})
	mux.Handle("/", api)
	return mux
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	b, err := json.Marshal(v)
	if err != nil {
		status, b = http.StatusInternalServerError, []byte(`{"error":{"code":"internal","message":"encoding failed"}}`)
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_, _ = w.Write(append(b, '\n'))
}

func adminError(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, map[string]any{"error": map[string]string{"code": code, "message": msg}})
}

// readBody decodes an optional JSON object body. Unknown fields are
// ignored, as the mock does.
func readBody(r *http.Request, v any) error {
	b, err := io.ReadAll(io.LimitReader(r.Body, 64<<10))
	if err != nil {
		return err
	}
	if len(strings.TrimSpace(string(b))) == 0 {
		return nil
	}
	return json.Unmarshal(b, v)
}

// pairingLink formats simlink://pair?u=…&c=…[&k=…] (docs/transport.md 7):
// u is the root as unpadded base64url, k home's static public key the same
// way; the app's parser also accepts padding, the gateway never sends it.
func pairingLink(root, code string, homeKey *noise.PublicKey) string {
	var b strings.Builder
	b.WriteString("simlink://pair?u=")
	b.WriteString(base64.RawURLEncoding.EncodeToString([]byte(root)))
	b.WriteString("&c=")
	b.WriteString(url.QueryEscape(code))
	if homeKey != nil {
		b.WriteString("&k=")
		b.WriteString(base64.RawURLEncoding.EncodeToString(homeKey[:]))
	}
	return b.String()
}

// adminPair creates a one-time pairing code and returns the link. The
// default is a sealed link through the edge when one is configured;
// mode=lan asks for a plaintext link to the LAN listener. The link is
// never logged: whoever holds it can pair until it expires.
func (g *gateway) adminPair(w http.ResponseWriter, r *http.Request) {
	mode := r.URL.Query().Get("mode")
	if mode == "" {
		mode = "edge"
		if !g.cfg.edge {
			mode = "lan"
		}
	}
	var root string
	var key *noise.PublicKey
	switch mode {
	case "edge":
		if !g.cfg.edge {
			adminError(w, http.StatusConflict, "not_configured", "no edge is configured; use mode=lan")
			return
		}
		root = g.cfg.phoneURL
		pub := g.homeKey.Public
		key = &pub
	case "lan":
		if !g.cfg.lan {
			adminError(w, http.StatusConflict, "not_configured", "the LAN listener is off")
			return
		}
		root = g.cfg.lanPublicURL
	default:
		adminError(w, http.StatusBadRequest, "bad_request", "mode must be edge or lan")
		return
	}
	code, exp, err := g.svc.CreatePairingCode(r.Context())
	if err != nil {
		g.log.Error("admin: creating a pairing code", "err", err)
		adminError(w, http.StatusInternalServerError, "internal", "cannot create a pairing code")
		return
	}
	g.log.Info("admin: pairing link issued", "mode", mode)
	writeJSON(w, http.StatusCreated, map[string]any{
		"link": pairingLink(root, code, key), "code": code, "expires_ts": exp.UnixMilli(), "mode": mode,
	})
}

type edgeStatus struct {
	Host      string `json:"host"`
	Connected int    `json:"connected"`
	Calls     int    `json:"calls"`
	Dialing   int    `json:"dialing"`
	ViaProxy  bool   `json:"via_proxy"`
}

type lanStatus struct {
	Listen    string `json:"listen"`
	PublicURL string `json:"public_url"`
}

// statusJSON is GET /admin/status. Like core.Health it holds no numbers,
// bodies or secrets: the edge appears by host only, and home_key is the
// public half.
type statusJSON struct {
	Version        string      `json:"version"`
	Modem          string      `json:"modem"`
	HomeKey        string      `json:"home_key"`
	Edge           *edgeStatus `json:"edge"`
	LAN            *lanStatus  `json:"lan"`
	APNs           string      `json:"apns"`
	CurrentCall    string      `json:"current_call"`
	SealedSessions int         `json:"sealed_sessions"`
	Health         core.Health `json:"health"`
}

func (g *gateway) adminStatus(w http.ResponseWriter, r *http.Request) {
	h, err := g.svc.Health(r.Context())
	if err != nil {
		g.log.Error("admin: health", "err", err)
		adminError(w, http.StatusInternalServerError, "internal", "cannot read the database")
		return
	}
	st := statusJSON{
		Version: version, Modem: g.cfg.modemKind, HomeKey: base64.RawURLEncoding.EncodeToString(g.homeKey.Public[:]),
		APNs: g.apns, CurrentCall: g.calls.CurrentCall(), SealedSessions: g.sealed.Sessions(), Health: h,
	}
	if g.link != nil {
		ls := g.link.Stats()
		st.Edge = &edgeStatus{Host: hostOf(g.cfg.homeURL), Connected: ls.Connected, Calls: ls.Calls,
			Dialing: ls.Dialing, ViaProxy: ls.ViaProxy}
	}
	if g.cfg.lan {
		st.LAN = &lanStatus{Listen: g.lanAddr, PublicURL: g.cfg.lanPublicURL}
	}
	writeJSON(w, http.StatusOK, st)
}

func (g *gateway) adminPushes(w http.ResponseWriter, r *http.Request) {
	list := []deliveryRecord{}
	if g.pushes != nil {
		list = g.pushes.snapshot()
	}
	writeJSON(w, http.StatusOK, map[string]any{"apns": g.apns, "pushes": list})
}

// waitUntil polls cond every 20 ms until it holds or d has passed.
func waitUntil(r *http.Request, d time.Duration, cond func() bool) bool {
	deadline := time.Now().Add(d)
	for {
		if cond() {
			return true
		}
		if time.Now().After(deadline) {
			return false
		}
		select {
		case <-r.Context().Done():
			return false
		case <-time.After(20 * time.Millisecond):
		}
	}
}
