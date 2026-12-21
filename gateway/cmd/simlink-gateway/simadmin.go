package main

import (
	"errors"
	"net/http"
	"strings"
	"time"

	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/modem/sim"
	"simlink/gateway/internal/store"
)

// Controls of the simulated module, for development and tests only. They
// exist only when modem.kind is "sim"; the request shapes follow the
// Python mock (mock-gateway/README.md) where the two overlap.
//
//	POST /admin/sms              {"from", "body", "reverse", "store"}  a received message (long ones in parts)
//	POST /admin/call             {"from", "ring_seconds"}              an incoming call → its record
//	POST /admin/calls/{id}/end                                         the far end hangs up → the record
//	POST /admin/modem            {"online", "ims_registered", "signal_bars", "echo"}
//	GET  /admin/sim                                                    what the module was asked to do
func (g *gateway) registerSim(mux *http.ServeMux) {
	mux.HandleFunc("POST /admin/sms", g.simSMS)
	mux.HandleFunc("POST /admin/call", g.simCall)
	mux.HandleFunc("POST /admin/calls/{id}/end", g.simEnd)
	mux.HandleFunc("POST /admin/modem", g.simModem)
	mux.HandleFunc("GET /admin/sim", g.simState)
}

func (g *gateway) simSMS(w http.ResponseWriter, r *http.Request) {
	var req struct {
		From    *string `json:"from"`
		Body    *string `json:"body"`
		Reverse bool    `json:"reverse"`
		Store   string  `json:"store"`
	}
	if err := readBody(r, &req); err != nil || req.From == nil || req.Body == nil || *req.From == "" {
		adminError(w, http.StatusBadRequest, "bad_request", "need {\"from\": …, \"body\": …}")
		return
	}
	parts, err := g.sim.InjectSMS(*req.From, *req.Body, sim.SMSOptions{Store: req.Store, Reverse: req.Reverse})
	if err != nil {
		adminError(w, http.StatusBadRequest, "bad_request", err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"parts": len(parts)})
}

// simCall rings the simulated module and returns the call record once the
// call manager has created it, so a caller can use the id right away.
func (g *gateway) simCall(w http.ResponseWriter, r *http.Request) {
	var req struct {
		From        string   `json:"from"`
		RingSeconds *float64 `json:"ring_seconds"`
	}
	if err := readBody(r, &req); err != nil {
		adminError(w, http.StatusBadRequest, "bad_request", "invalid JSON")
		return
	}
	ring := 30 * time.Second
	if req.RingSeconds != nil {
		if *req.RingSeconds <= 0 || *req.RingSeconds > 600 {
			adminError(w, http.StatusBadRequest, "bad_request", "ring_seconds must be in (0, 600]")
			return
		}
		ring = time.Duration(*req.RingSeconds * float64(time.Second))
	}
	// The simulator scales its scripted delays, ringing included; the
	// request means real seconds, as in the mock.
	if ts := g.cfg.sim.TimeScale; ts > 0 {
		ring = time.Duration(float64(ring) / ts)
	}
	before := g.calls.CurrentCall()
	switch err := g.sim.IncomingCall(req.From, ring); {
	case errors.Is(err, modem.ErrBusy):
		adminError(w, http.StatusConflict, "busy", "the module already has a call")
		return
	case errors.Is(err, modem.ErrOffline):
		adminError(w, http.StatusServiceUnavailable, "modem_offline", "the module is offline")
		return
	case err != nil:
		adminError(w, http.StatusBadRequest, "bad_request", err.Error())
		return
	}
	var rec store.Call
	found := waitUntil(r, 3*time.Second, func() bool {
		id := g.calls.CurrentCall()
		if id == "" || id == before {
			return false
		}
		c, err := g.svc.GetCall(r.Context(), id)
		if err != nil {
			return false
		}
		rec = c
		return true
	})
	if !found {
		writeJSON(w, http.StatusAccepted, map[string]any{"pending": true})
		return
	}
	writeJSON(w, http.StatusOK, rec)
}

// simEnd makes the far end hang up the module's current call, which must
// be the one named, and returns the final record.
func (g *gateway) simEnd(w http.ResponseWriter, r *http.Request) {
	id := strings.ToLower(r.PathValue("id"))
	if id == "" || g.calls.CurrentCall() != id {
		adminError(w, http.StatusNotFound, "not_found", "that call does not hold the module")
		return
	}
	if err := g.sim.RemoteHangup(); err != nil {
		adminError(w, http.StatusConflict, "call_ended", "the module has no call")
		return
	}
	var rec store.Call
	done := waitUntil(r, 3*time.Second, func() bool {
		c, err := g.svc.GetCall(r.Context(), id)
		rec = c
		return err == nil && !c.Live()
	})
	if !done {
		writeJSON(w, http.StatusAccepted, map[string]any{"pending": true})
		return
	}
	writeJSON(w, http.StatusOK, rec)
}

func (g *gateway) simModem(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Online     *bool `json:"online"`
		IMS        *bool `json:"ims_registered"`
		SignalBars *int  `json:"signal_bars"`
		Echo       *bool `json:"echo"`
	}
	if err := readBody(r, &req); err != nil {
		adminError(w, http.StatusBadRequest, "bad_request", "invalid JSON")
		return
	}
	if req.SignalBars != nil && (*req.SignalBars < -1 || *req.SignalBars > 5) {
		adminError(w, http.StatusBadRequest, "bad_request", "signal_bars must be -1…5")
		return
	}
	if req.Online != nil {
		g.sim.SetOnline(*req.Online)
	}
	if req.IMS != nil {
		g.sim.SetIMS(*req.IMS)
	}
	if req.SignalBars != nil {
		g.sim.SetSignal(*req.SignalBars)
	}
	if req.Echo != nil {
		g.sim.SetEcho(*req.Echo)
	}
	st := g.sim.Status()
	writeJSON(w, http.StatusOK, map[string]any{
		"online": st.Online, "ims_registered": st.IMSRegistered, "signal_bars": st.SignalBars,
		"operator": st.Operator, "rat": st.RAT, "in_call": st.InCall,
	})
}

// simState reports what the simulated module was asked to do. It is test
// data typed in by the developer, so unlike logs it is returned in full.
func (g *gateway) simState(w http.ResponseWriter, r *http.Request) {
	type sentJSON struct {
		To    string `json:"to"`
		Text  string `json:"text"`
		Parts int    `json:"parts"`
		TS    int64  `json:"ts"`
	}
	sent := []sentJSON{}
	for _, s := range g.sim.Sent() {
		sent = append(sent, sentJSON{To: s.To, Text: s.Text, Parts: len(s.Parts), TS: s.At.UnixMilli()})
	}
	writeJSON(w, http.StatusOK, map[string]any{"sent": sent, "dtmf": g.sim.DTMF(), "stored": len(g.sim.Stored())})
}
