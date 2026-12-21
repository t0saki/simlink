package httpapi

import (
	"log/slog"
	"net/http"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/numbers"
)

// NewAdmin returns the admin API. It has no authentication of its own: serve
// it only on a unix socket or the loopback interface.
//
//	POST   /admin/pairing-code  → 201 {"code", "expires_ts"} (the caller builds the simlink:// link)
//	GET    /admin/devices       → {"devices": [...]} (push tokens masked)
//	DELETE /admin/devices/{id}  → 204, 404 if unknown
//	GET    /admin/health        → status dump without personal data
func NewAdmin(svc *core.Service, logger *slog.Logger) http.Handler {
	a := &api{svc: svc, log: logger}
	if a.log == nil {
		a.log = svc.Logger()
	}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /admin/pairing-code", a.adminPairingCode)
	mux.HandleFunc("GET /admin/devices", a.adminDevices)
	mux.HandleFunc("DELETE /admin/devices/{id}", a.adminRevoke)
	mux.HandleFunc("GET /admin/health", a.adminHealth)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		a.fail(w, r, core.NotFound("没有这个接口"))
	})
	return mux
}

func (a *api) adminPairingCode(w http.ResponseWriter, r *http.Request) {
	code, exp, err := a.svc.CreatePairingCode(r.Context())
	if err != nil {
		a.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"code": code, "expires_ts": exp.UnixMilli()})
}

type adminDevice struct {
	ID         string  `json:"id"`
	Name       string  `json:"name"`
	CreatedTS  int64   `json:"created_ts"`
	LastSeenTS int64   `json:"last_seen_ts"`
	Sealed     bool    `json:"sealed"`
	APNsToken  *string `json:"apns_token"`
	VoIPToken  *string `json:"voip_token"`
	PushEnv    string  `json:"push_env"`
	BundleID   string  `json:"bundle_id"`
	AppVersion string  `json:"app_version"`
	OSVersion  string  `json:"os_version"`
	Locale     string  `json:"locale"`
}

func maskedOrNil(t string) *string {
	if t == "" {
		return nil
	}
	m := numbers.MaskToken(t)
	return &m
}

func (a *api) adminDevices(w http.ResponseWriter, r *http.Request) {
	devs, err := a.svc.ListPairedDevices(r.Context())
	if err != nil {
		a.fail(w, r, err)
		return
	}
	out := make([]adminDevice, 0, len(devs))
	for _, d := range devs {
		out = append(out, adminDevice{
			ID: d.ID, Name: d.Name, CreatedTS: d.CreatedMS, LastSeenTS: d.LastSeenMS, Sealed: len(d.StaticKey) > 0,
			APNsToken: maskedOrNil(d.APNsToken), VoIPToken: maskedOrNil(d.VoIPToken), PushEnv: d.PushEnv,
			BundleID: d.BundleID, AppVersion: d.AppVersion, OSVersion: d.OSVersion, Locale: d.Locale,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": out})
}

func (a *api) adminRevoke(w http.ResponseWriter, r *http.Request) {
	if err := a.svc.Unpair(r.Context(), r.PathValue("id")); err != nil {
		a.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) adminHealth(w http.ResponseWriter, r *http.Request) {
	h, err := a.svc.Health(r.Context())
	if err != nil {
		a.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, h)
}
