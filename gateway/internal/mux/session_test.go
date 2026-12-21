package mux

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/coder/websocket"
)

// pair connects an edge and a home session over an in-memory pipe.
func pair(t *testing.T, cfg Config) (edge, home *Session) {
	t.Helper()
	a, b := Pipe()
	edge = NewSession(a, RoleEdge, cfg)
	home = NewSession(b, RoleHome, cfg)
	t.Cleanup(func() {
		edge.Close()
		home.Close()
		edge.Wait()
		home.Wait()
	})
	return edge, home
}

func mustRead(t *testing.T, st StreamConn) []byte {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	b, err := st.Read(ctx)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	return b
}

func TestOpenAcceptExchange(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, home := pair(t, Config{})
		ctx := context.Background()

		es, err := edge.Open(ctx, KindUnary, "192.0.2.10")
		if err != nil {
			t.Fatal(err)
		}
		if err := es.Write(ctx, []byte("request")); err != nil {
			t.Fatal(err)
		}
		hs, err := home.Accept(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if hs.Kind() != KindUnary || hs.RemoteIP() != "192.0.2.10" || hs.ID() != es.ID() {
			t.Fatalf("accepted %v %q %d", hs.Kind(), hs.RemoteIP(), hs.ID())
		}
		if got := mustRead(t, hs); string(got) != "request" {
			t.Fatalf("home got %q", got)
		}
		// Home answers with one DATA and closes at once: the edge must still
		// read the DATA before seeing the end of the stream.
		if err := hs.Write(ctx, []byte("response")); err != nil {
			t.Fatal(err)
		}
		hs.Close(0)
		synctest.Wait()
		if got := mustRead(t, es); string(got) != "response" {
			t.Fatalf("edge got %q", got)
		}
		if _, err := es.Read(ctx); err != io.EOF {
			t.Fatalf("after close: %v", err)
		}
		if _, ok := es.RemoteCloseCode(); ok {
			t.Error("close without code reported a code")
		}
		<-es.Done()
		if es.Context().Err() == nil {
			t.Error("stream context still live")
		}
		if edge.NumStreams() != 0 || home.NumStreams() != 0 {
			t.Errorf("streams left: edge %d home %d", edge.NumStreams(), home.NumStreams())
		}
		if err := hs.Write(ctx, []byte("late")); !errors.Is(err, ErrStreamClosed) {
			t.Errorf("write after close: %v", err)
		}
	})
}

func TestCloseCodesAndIDs(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, home := pair(t, Config{})
		ctx := context.Background()
		var ids []uint32
		for _, k := range []Kind{KindCall, KindEvents, KindUnary} {
			st, err := edge.Open(ctx, k, "")
			if err != nil {
				t.Fatal(err)
			}
			ids = append(ids, st.ID())
		}
		if ids[0] != 1 || ids[1] != 2 || ids[2] != 3 {
			t.Fatalf("ids %v", ids)
		}
		synctest.Wait()
		if edge.NumStreamsOf(KindCall) != 1 || home.NumStreamsOf(KindCall) != 1 || home.NumStreams() != 3 {
			t.Fatalf("counts edge %d home %d", edge.NumStreamsOf(KindCall), home.NumStreams())
		}
		call, _ := home.Accept(ctx)
		call.Close(4001)
		synctest.Wait()
		// The edge's copy of the call stream saw the code.
		edge.mu.Lock()
		_, still := edge.streams[ids[0]]
		edge.mu.Unlock()
		if still || edge.NumStreamsOf(KindCall) != 0 {
			t.Fatal("call stream not removed at the edge")
		}
	})
}

func TestRemoteCloseCode(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, home := pair(t, Config{})
		ctx := context.Background()
		es, _ := edge.Open(ctx, KindCall, "")
		hs, _ := home.Accept(ctx)
		es.Write(ctx, []byte("a"))
		es.Write(ctx, []byte("b"))
		es.Close(1000)
		synctest.Wait()
		if string(mustRead(t, hs)) != "a" || string(mustRead(t, hs)) != "b" {
			t.Fatal("queued data lost on remote close")
		}
		if _, err := hs.Read(ctx); err != io.EOF {
			t.Fatalf("got %v", err)
		}
		if code, ok := hs.RemoteCloseCode(); !ok || code != 1000 {
			t.Errorf("code %d %v", code, ok)
		}
		// Closing after the peer did sends nothing and reports closed.
		hs.Close(1000)
		if !errors.Is(hs.Err(), ErrStreamClosed) {
			t.Errorf("err %v", hs.Err())
		}
	})
}

// A stream whose reader is stuck is reset; the connection and the other
// streams on it keep working.
func TestSlowStreamOverflowResetsOnlyThatStream(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, home := pair(t, Config{StreamQueueFrames: 4, StreamQueueBytes: 1 << 20})
		ctx := context.Background()
		slowE, _ := edge.Open(ctx, KindEvents, "")
		fastE, _ := edge.Open(ctx, KindUnary, "")
		slowH, _ := home.Accept(ctx)
		fastH, _ := home.Accept(ctx)

		for i := 0; i < 4; i++ {
			if err := slowE.Write(ctx, []byte{byte(i)}); err != nil {
				t.Fatal(err)
			}
		}
		synctest.Wait()
		if slowH.Err() != nil {
			t.Fatal("reset before the bound")
		}
		// The fifth unread frame overflows.
		slowE.Write(ctx, []byte{4})
		synctest.Wait()
		if !errors.Is(slowH.Err(), ErrOverflow) {
			t.Fatalf("slow stream: %v", slowH.Err())
		}
		if _, err := slowH.Read(ctx); !errors.Is(err, ErrOverflow) {
			t.Fatalf("read after reset: %v", err)
		}
		// The edge learns through CLOSE with the overflow code.
		if code, ok := slowE.RemoteCloseCode(); !ok || code != CodeOverflow {
			t.Fatalf("edge saw code %d %v", code, ok)
		}
		// Everything else still flows.
		fastE.Write(ctx, []byte("still here"))
		if got := mustRead(t, fastH); string(got) != "still here" {
			t.Fatalf("got %q", got)
		}
		select {
		case <-home.Done():
			t.Fatal("connection died")
		default:
		}
	})
}

func TestOverflowByBytes(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, home := pair(t, Config{StreamQueueFrames: 100, StreamQueueBytes: 10})
		ctx := context.Background()
		es, _ := edge.Open(ctx, KindCall, "")
		hs, _ := home.Accept(ctx)
		// One frame bigger than the byte bound is fine on an empty queue.
		es.Write(ctx, bytes.Repeat([]byte("x"), 50))
		synctest.Wait()
		if hs.Err() != nil {
			t.Fatal("single large frame rejected")
		}
		if len(mustRead(t, hs)) != 50 {
			t.Fatal("wrong frame")
		}
		es.Write(ctx, bytes.Repeat([]byte("y"), 8))
		es.Write(ctx, bytes.Repeat([]byte("z"), 8))
		synctest.Wait()
		if !errors.Is(hs.Err(), ErrOverflow) {
			t.Fatalf("got %v", hs.Err())
		}
	})
}

func TestAcceptBacklogRefuses(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, _ := pair(t, Config{AcceptBacklog: 2})
		ctx := context.Background()
		var streams []*Stream
		for i := 0; i < 3; i++ {
			st, err := edge.Open(ctx, KindUnary, "")
			if err != nil {
				t.Fatal(err)
			}
			streams = append(streams, st)
		}
		synctest.Wait()
		if code, ok := streams[2].RemoteCloseCode(); !ok || code != CodeOverflow {
			t.Fatalf("third stream: %d %v", code, ok)
		}
		if streams[0].Err() != nil || streams[1].Err() != nil {
			t.Fatal("backlogged streams closed")
		}
	})
}

// Home caps the open streams of each kind on a connection, so an edge
// that keeps opening streams cannot make it hold them without bound.
func TestStreamCapPerKind(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, home := pair(t, Config{MaxEventStreams: 2})
		ctx := context.Background()
		var events []*Stream
		for i := 0; i < 3; i++ {
			st, err := edge.Open(ctx, KindEvents, "")
			if err != nil {
				t.Fatal(err)
			}
			events = append(events, st)
		}
		unary, _ := edge.Open(ctx, KindUnary, "")
		synctest.Wait()
		if code, ok := events[2].RemoteCloseCode(); !ok || code != CodeOverflow {
			t.Fatalf("third event stream: %d %v", code, ok)
		}
		if events[0].Err() != nil || events[1].Err() != nil || unary.Err() != nil {
			t.Fatal("streams within the caps were closed")
		}
		if n := home.NumStreamsOf(KindEvents); n != 2 {
			t.Fatalf("home holds %d event streams", n)
		}
		// Data that crossed the refusal is dropped without harm.
		events[2].Write(ctx, []byte("late"))
		// A slot freed by a close is available again.
		first, _ := home.Accept(ctx)
		first.Close(0)
		synctest.Wait()
		again, _ := edge.Open(ctx, KindEvents, "")
		synctest.Wait()
		if again.Err() != nil {
			t.Fatalf("stream after a close: %v", again.Err())
		}
		select {
		case <-home.Done():
			t.Fatal("connection died")
		default:
		}
	})
}

// The bytes queued unread across all streams of a session are bounded:
// many streams that each stay within their own bound cannot add up.
func TestSessionQueueBudget(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, home := pair(t, Config{MaxFrame: HeaderLen + 100, SessionQueueBytes: 100, StreamQueueBytes: 1000})
		ctx := context.Background()
		aE, _ := edge.Open(ctx, KindUnary, "")
		bE, _ := edge.Open(ctx, KindUnary, "")
		aH, _ := home.Accept(ctx)
		bH, _ := home.Accept(ctx)
		aE.Write(ctx, bytes.Repeat([]byte("a"), 60))
		synctest.Wait()
		bE.Write(ctx, bytes.Repeat([]byte("b"), 60))
		synctest.Wait()
		if aH.Err() != nil {
			t.Fatalf("first stream: %v", aH.Err())
		}
		if !errors.Is(bH.Err(), ErrOverflow) {
			t.Fatalf("second stream past the session budget: %v", bH.Err())
		}
		if code, ok := bE.RemoteCloseCode(); !ok || code != CodeOverflow {
			t.Fatalf("edge saw %d %v", code, ok)
		}
		// Reading gives the bytes back.
		if len(mustRead(t, aH)) != 60 {
			t.Fatal("wrong frame")
		}
		cE, _ := edge.Open(ctx, KindUnary, "")
		cH, _ := home.Accept(ctx)
		cE.Write(ctx, bytes.Repeat([]byte("c"), 60))
		synctest.Wait()
		if cH.Err() != nil {
			t.Fatalf("budget not returned: %v", cH.Err())
		}
		// So does closing with data unread, and a reset.
		cH.Close(0)
		aE.Write(ctx, bytes.Repeat([]byte("d"), 90))
		synctest.Wait()
		if aH.Err() != nil {
			t.Fatalf("budget not returned on close: %v", aH.Err())
		}
		if n := home.queued.Load(); n != 90 {
			t.Fatalf("queued %d", n)
		}
	})
}

// silentPeer reads frames from the far end of a pipe and never answers.
func silentPeer(p *PipeTransport, seen chan<- Frame) {
	for {
		b, err := p.ReadMessage(context.Background())
		if err != nil {
			close(seen)
			return
		}
		f, _ := ParseFrame(b)
		seen <- f
	}
}

func TestPingsAndDeadTimer(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		a, b := Pipe()
		start := time.Now()
		home := NewSession(a, RoleHome, Config{})
		seen := make(chan Frame, 16)
		go silentPeer(b, seen)

		var pings []time.Duration
		for f := range seen {
			if f.Type == FramePing {
				pings = append(pings, time.Since(start))
			}
		}
		<-home.Done()
		home.Wait()
		dead := time.Since(start)
		if !errors.Is(home.Err(), ErrDead) {
			t.Fatalf("cause %v", home.Err())
		}
		if dead < DefaultDeadTimeout || dead > DefaultDeadTimeout+DefaultDeadTimeout/9 {
			t.Errorf("declared dead after %v", dead)
		}
		if len(pings) != 2 || pings[0] != 20*time.Second || pings[1] != 40*time.Second {
			t.Errorf("pings at %v", pings)
		}
		if b.CloseCode() != 1011 {
			t.Errorf("close code %d", b.CloseCode())
		}
	})
}

func TestPingsKeepIdleConnectionAlive(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, home := pair(t, Config{})
		time.Sleep(10 * time.Minute)
		select {
		case <-edge.Done():
			t.Fatalf("edge died: %v", edge.Err())
		case <-home.Done():
			t.Fatalf("home died: %v", home.Err())
		default:
		}
		if time.Since(home.LastReceived()) > DefaultPingInterval {
			t.Error("no recent frames")
		}
	})
}

func TestProtocolErrorsKillConnection(t *testing.T) {
	cases := []struct {
		name string
		role Role
		msg  []byte
	}{
		{"garbage", RoleHome, []byte{0x09, 0, 0, 0, 1}},
		{"open sent to edge", RoleEdge, EncodeFrame(Frame{Type: FrameOpen, Stream: 1, Payload: EncodeOpen(KindUnary, "")})},
		{"data for unopened stream", RoleHome, EncodeFrame(Frame{Type: FrameData, Stream: 5})},
		{"close for unopened stream", RoleEdge, EncodeFrame(Frame{Type: FrameClose, Stream: 1})},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				a, b := Pipe()
				s := NewSession(a, c.role, Config{})
				b.WriteMessage(context.Background(), c.msg)
				<-s.Done()
				s.Wait()
				if !errors.Is(s.Err(), ErrProtocol) {
					t.Fatalf("cause %v", s.Err())
				}
				if b.CloseCode() != 1002 {
					t.Errorf("close code %d", b.CloseCode())
				}
			})
		})
	}
}

func TestReusedOpenIDIsProtocolError(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		a, b := Pipe()
		s := NewSession(a, RoleHome, Config{})
		open := EncodeFrame(Frame{Type: FrameOpen, Stream: 3, Payload: EncodeOpen(KindUnary, "")})
		b.WriteMessage(context.Background(), open)
		b.WriteMessage(context.Background(), open)
		<-s.Done()
		s.Wait()
		if !errors.Is(s.Err(), ErrProtocol) {
			t.Fatalf("cause %v", s.Err())
		}
	})
}

func TestConnectionLossFailsStreamsAfterDraining(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		a, b := Pipe()
		edge := NewSession(a, RoleEdge, Config{})
		home := NewSession(b, RoleHome, Config{})
		ctx := context.Background()
		es, _ := edge.Open(ctx, KindEvents, "")
		hs, _ := home.Accept(ctx)
		hs.Write(ctx, []byte("chunk"))
		synctest.Wait()
		a.Close(1006, "cable cut")
		<-edge.Done()
		<-es.Done()
		if string(mustRead(t, es)) != "chunk" {
			t.Fatal("queued data lost")
		}
		if _, err := es.Read(ctx); !errors.Is(err, ErrConnLost) {
			t.Fatalf("got %v", err)
		}
		if _, err := edge.Open(ctx, KindUnary, ""); !errors.Is(err, ErrConnLost) {
			t.Fatalf("open on dead session: %v", err)
		}
		if _, err := home.Accept(ctx); !errors.Is(err, ErrConnLost) {
			t.Fatalf("accept on dead session: %v", err)
		}
		edge.Wait()
		home.Wait()
	})
}

func TestRolesAndLimits(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		edge, home := pair(t, Config{MaxFrame: HeaderLen + 4})
		ctx := context.Background()
		if _, err := home.Open(ctx, KindUnary, ""); !errors.Is(err, ErrWrongRole) {
			t.Error(err)
		}
		if _, err := edge.Accept(ctx); !errors.Is(err, ErrWrongRole) {
			t.Error(err)
		}
		if _, err := edge.Open(ctx, Kind(9), ""); err == nil {
			t.Error("bad kind accepted")
		}
		st, _ := edge.Open(ctx, KindUnary, "")
		if err := st.Write(ctx, []byte("12345")); !errors.Is(err, ErrFrameTooLarge) {
			t.Error(err)
		}
		if err := st.Write(ctx, []byte("1234")); err != nil {
			t.Error(err)
		}
		cctx, cancel := context.WithCancel(ctx)
		cancel()
		if _, err := st.Read(cctx); !errors.Is(err, context.Canceled) {
			t.Error(err)
		}
	})
}

// The same exchange over a real WebSocket, as deployed.
func TestOverWebSocket(t *testing.T) {
	homeCh := make(chan *Session, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		c.SetReadLimit(DefaultMaxFrame)
		s := NewSession(WebSocket(c), RoleEdge, Config{})
		homeCh <- s
		<-s.Done()
	}))
	defer srv.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	c, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	c.SetReadLimit(DefaultMaxFrame)
	home := NewSession(WebSocket(c), RoleHome, Config{})
	edge := <-homeCh
	defer edge.Close()
	defer home.Close()

	big := bytes.Repeat([]byte{0xA5}, 2<<20)
	for i := 0; i < 3; i++ {
		es, err := edge.Open(ctx, KindUnary, fmt.Sprintf("192.0.2.%d", i))
		if err != nil {
			t.Fatal(err)
		}
		es.Write(ctx, big)
		hs, err := home.Accept(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if got := mustRead(t, hs); !bytes.Equal(got, big) {
			t.Fatal("payload changed")
		}
		hs.Write(ctx, []byte("ok"))
		hs.Close(0)
		if string(mustRead(t, es)) != "ok" {
			t.Fatal("response lost")
		}
	}
	// A text message is a protocol violation.
	c2, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	edge2 := <-homeCh
	c2.Write(ctx, websocket.MessageText, []byte("hello"))
	<-edge2.Done()
	if !errors.Is(edge2.Err(), ErrTextMessage) {
		t.Errorf("cause %v", edge2.Err())
	}
	c2.CloseNow()
}

// Concurrent opens must reach home in id order, or home would take a
// lower id after a higher one for reuse and drop the connection.
func TestConcurrentOpensKeepIDOrder(t *testing.T) {
	edge, home := pair(t, Config{AcceptBacklog: 512})
	ctx := context.Background()
	const n = 200
	errs := make(chan error, n)
	for i := 0; i < n; i++ {
		go func() {
			st, err := edge.Open(ctx, KindUnary, "")
			if err == nil {
				err = st.Write(ctx, []byte("x"))
			}
			errs <- err
		}()
	}
	for i := 0; i < n; i++ {
		if err := <-errs; err != nil {
			t.Fatal(err)
		}
	}
	for i := 0; i < n; i++ {
		actx, cancel := context.WithTimeout(ctx, 5*time.Second)
		_, err := home.Accept(actx)
		cancel()
		if err != nil {
			t.Fatalf("accept %d: %v (session: %v)", i, err, home.Err())
		}
	}
}
