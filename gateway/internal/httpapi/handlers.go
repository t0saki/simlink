package httpapi

import (
	"net/http"
	"strconv"

	"simlink/gateway/internal/core"
	"simlink/gateway/internal/store"
)

// POST /v1/pair (no bearer token). In sealed mode the session's static key
// is registered on the new device.
func (a *api) pair(w http.ResponseWriter, r *http.Request) {
	obj, err := a.readObject(w, r)
	if err != nil {
		a.fail(w, r, err)
		return
	}
	// A missing code is checked by the service, after the rate limit, so
	// empty requests count towards it too.
	code, _, err := obj.optString("code")
	if err != nil {
		a.fail(w, r, err)
		return
	}
	name, _, err := obj.optString("device_name")
	if err != nil {
		a.fail(w, r, err)
		return
	}
	key, _ := core.SealedPeer(r.Context())
	res, err := a.svc.Pair(r.Context(), core.PairRequest{Code: code, DeviceName: name, StaticKey: key, Source: a.addr(r)})
	if err != nil {
		a.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

// PUT /v1/device merges the fields that are present.
func (a *api) putDevice(w http.ResponseWriter, r *http.Request, dev store.Device) {
	obj, err := a.readObject(w, r)
	if err != nil {
		a.fail(w, r, err)
		return
	}
	var info store.DeviceInfo
	fields := []struct {
		key string
		dst **string
	}{
		{"name", &info.Name}, {"apns_token", &info.APNsToken}, {"voip_token", &info.VoIPToken},
		{"push_env", &info.PushEnv}, {"bundle_id", &info.BundleID}, {"app_version", &info.AppVersion},
		{"os_version", &info.OSVersion}, {"locale", &info.Locale},
	}
	for _, f := range fields {
		v, ok, err := obj.optString(f.key)
		if err != nil {
			a.fail(w, r, err)
			return
		}
		if ok {
			*f.dst = &v
		}
	}
	if err := a.svc.UpdateDevice(r.Context(), dev.ID, info); err != nil {
		a.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// DELETE /v1/device unpairs the caller.
func (a *api) deleteDevice(w http.ResponseWriter, r *http.Request, dev store.Device) {
	if err := a.svc.Unpair(r.Context(), dev.ID); err != nil {
		a.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) config(w http.ResponseWriter, r *http.Request, _ store.Device) {
	writeJSON(w, http.StatusOK, a.svc.ClientConfig())
}

func (a *api) status(w http.ResponseWriter, r *http.Request, _ store.Device) {
	writeJSON(w, http.StatusOK, a.svc.Status())
}

// GET /v1/sync?since=&limit=
func (a *api) sync(w http.ResponseWriter, r *http.Request, _ store.Device) {
	q := r.URL.Query()
	since := q.Get("since")
	if !q.Has("since") {
		since = "0"
	}
	limit := core.DefaultSyncLimit
	if s := q.Get("limit"); s != "" {
		n, err := strconv.Atoi(s)
		if err != nil {
			a.fail(w, r, core.BadRequest("limit 不是数字"))
			return
		}
		limit = n
	}
	page, err := a.svc.Sync(r.Context(), since, limit)
	if err != nil {
		a.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, page)
}

// POST /v1/messages. Fields of the wrong type are rejected up front;
// everything else, including a missing recipient, is checked by the
// service after the client_id lookup, so a retry always gets its message.
func (a *api) postMessage(w http.ResponseWriter, r *http.Request, dev store.Device) {
	obj, err := a.readObject(w, r)
	if err != nil {
		a.fail(w, r, err)
		return
	}
	var vals [3]string
	for i, key := range []string{"to", "body", "client_id"} {
		v, _, err := obj.optString(key)
		if err != nil {
			a.fail(w, r, err)
			return
		}
		vals[i] = v
	}
	m, created, err := a.svc.SendMessage(r.Context(), dev.ID, vals[0], vals[1], vals[2])
	if err != nil {
		a.fail(w, r, err)
		return
	}
	status := http.StatusOK
	if created {
		status = http.StatusCreated
	}
	writeJSON(w, status, m)
}

func (a *api) deleteMessage(w http.ResponseWriter, r *http.Request, _ store.Device) {
	if err := a.svc.DeleteMessage(r.Context(), r.PathValue("id")); err != nil {
		a.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// POST /v1/threads/read {"peer", "up_to_ts"}; the empty peer is valid.
func (a *api) readThread(w http.ResponseWriter, r *http.Request, _ store.Device) {
	obj, err := a.readObject(w, r)
	if err != nil {
		a.fail(w, r, err)
		return
	}
	peer, err := obj.needString0("peer")
	if err != nil {
		a.fail(w, r, err)
		return
	}
	upTo, err := obj.needInt("up_to_ts")
	if err != nil {
		a.fail(w, r, err)
		return
	}
	if err := a.svc.ReadThread(r.Context(), peer, upTo); err != nil {
		a.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// DELETE /v1/threads?peer=&up_to_ts=. Both parameters are required;
// "peer=" (present but empty) is the withheld-number thread.
func (a *api) deleteThread(w http.ResponseWriter, r *http.Request, _ store.Device) {
	q := r.URL.Query()
	for _, key := range []string{"peer", "up_to_ts"} {
		if !q.Has(key) {
			a.fail(w, r, core.BadRequest("缺少参数："+key))
			return
		}
	}
	upTo, err := strconv.ParseInt(q.Get("up_to_ts"), 10, 64)
	if err != nil {
		a.fail(w, r, core.BadRequest("up_to_ts 不是数字"))
		return
	}
	if err := a.svc.DeleteThread(r.Context(), q.Get("peer"), upTo); err != nil {
		a.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) callsSeen(w http.ResponseWriter, r *http.Request, _ store.Device) {
	obj, err := a.readObject(w, r)
	if err != nil {
		a.fail(w, r, err)
		return
	}
	upTo, err := obj.needInt("up_to_ts")
	if err != nil {
		a.fail(w, r, err)
		return
	}
	if err := a.svc.MarkCallsSeen(r.Context(), upTo); err != nil {
		a.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) getCall(w http.ResponseWriter, r *http.Request, _ store.Device) {
	c, err := a.svc.GetCall(r.Context(), r.PathValue("id"))
	if err != nil {
		a.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, c)
}

func (a *api) callReady(w http.ResponseWriter, r *http.Request, dev store.Device) {
	res, err := a.svc.CallReady(r.Context(), dev.ID, r.PathValue("id"))
	if err != nil {
		a.fail(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (a *api) callReject(w http.ResponseWriter, r *http.Request, dev store.Device) {
	if err := a.svc.CallReject(r.Context(), dev.ID, r.PathValue("id")); err != nil {
		a.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) callHangup(w http.ResponseWriter, r *http.Request, dev store.Device) {
	if err := a.svc.CallHangup(r.Context(), dev.ID, r.PathValue("id")); err != nil {
		a.fail(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
