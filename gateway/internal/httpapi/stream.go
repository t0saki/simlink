package httpapi

import (
	"errors"
	"net/http"
	"time"

	"simlink/gateway/internal/store"
)

// GET /v1/stream: Server-Sent Events (docs/api.md section 4). A comment
// goes out at once so the app knows it is connected, then every event is
// written and flushed on its own, with a keepalive comment whenever the
// stream has been quiet for the keepalive interval. The app syncs on every
// (re)connect, so nothing is replayed here.
func (a *api) stream(w http.ResponseWriter, r *http.Request, dev store.Device) {
	rc := http.NewResponseController(w)
	// A server-wide write timeout must not cut a long-lived stream.
	_ = rc.SetWriteDeadline(time.Time{})

	events, cancel := a.svc.Subscribe(dev.ID)
	defer cancel()

	h := w.Header()
	h.Set("Content-Type", "text/event-stream")
	h.Set("Cache-Control", "no-cache")
	h.Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)

	flush := func() bool {
		if err := rc.Flush(); err != nil {
			if errors.Is(err, http.ErrNotSupported) {
				a.log.Error("event stream: response writer cannot flush; events will be delayed")
				return true
			}
			return false
		}
		return true
	}
	if _, err := w.Write([]byte(": connected\n\n")); err != nil || !flush() {
		return
	}
	a.log.Debug("event stream connected", "device", dev.ID)
	defer a.log.Debug("event stream closed", "device", dev.ID)

	idle := time.NewTimer(a.keepalive)
	defer idle.Stop()
	for {
		var chunk []byte
		select {
		case <-r.Context().Done():
			return
		case ev, ok := <-events:
			if !ok {
				return // unpaired, too slow, or shutting down: the app reconnects
			}
			chunk = make([]byte, 0, len(ev.Name)+len(ev.Data)+16)
			chunk = append(chunk, "event: "...)
			chunk = append(chunk, ev.Name...)
			chunk = append(chunk, "\ndata: "...)
			chunk = append(chunk, ev.Data...)
			chunk = append(chunk, "\n\n"...)
		case <-idle.C:
			chunk = []byte(": keepalive\n\n")
		}
		if _, err := w.Write(chunk); err != nil || !flush() {
			return
		}
		idle.Reset(a.keepalive)
	}
}
