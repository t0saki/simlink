package edge

import (
	"net/http"

	"github.com/coder/websocket"

	"simlink/gateway/internal/mux"
)

// serveHome accepts one home connection at /a/<home-secret>/h and keeps it
// in the pool until it dies.
func (s *Server) serveHome(w http.ResponseWriter, r *http.Request, src string, rec *accessRecord) {
	if s.pool.len() >= s.cfg.MaxHomeConns {
		// Only someone holding the home secret gets here; telling them the
		// edge is full is harmless.
		rec.status = http.StatusServiceUnavailable
		plainStatus(w, rec.status, false)
		s.log.Warn("home connection refused: too many", "src", src, "max", s.cfg.MaxHomeConns)
		return
	}
	s.active.Add(1)
	defer s.active.Done()
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		InsecureSkipVerify: true,
		CompressionMode:    websocket.CompressionDisabled,
	})
	if err != nil {
		rec.status = http.StatusBadRequest
		return
	}
	rec.status = http.StatusSwitchingProtocols
	maxFrame := s.cfg.Mux.MaxFrame
	if maxFrame <= 0 {
		maxFrame = mux.DefaultMaxFrame
	}
	ws.SetReadLimit(int64(maxFrame))

	sess := mux.NewSession(mux.WebSocket(ws), mux.RoleEdge, s.cfg.Mux)
	hc := s.pool.add(sess)
	s.log.Info("home connected", "src", src, "conns", s.pool.len())
	select {
	case <-sess.Done():
	case <-s.ctx.Done():
		sess.Close()
	}
	s.pool.remove(hc)
	s.log.Info("home disconnected", "src", src, "conns", s.pool.len(), "reason", sess.Err())
	sess.Wait()
}
