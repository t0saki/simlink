package sealed

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"testing"
	"time"

	"simlink/gateway/internal/callconn"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/mux"
	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// The shared cross-language vectors (also read by the Swift tests). With
// the home ephemeral key and session id fixed, the sealed layer must
// reproduce every home-side byte exactly.

type hexBytes []byte

func (h *hexBytes) UnmarshalJSON(b []byte) error {
	var s string
	if err := json.Unmarshal(b, &s); err != nil {
		return err
	}
	v, err := hex.DecodeString(s)
	*h = v
	return err
}

type vectorFile struct {
	Keys map[string]struct {
		Private hexBytes `json:"private"`
		Public  hexBytes `json:"public"`
	} `json:"keys"`
	Handshakes []struct {
		Channel string   `json:"channel"`
		Msg1    hexBytes `json:"msg1"`
		Msg2    hexBytes `json:"msg2"`
	} `json:"handshakes"`
	X struct {
		HandshakeRequest  hexBytes `json:"handshake_request"`
		HandshakeResponse hexBytes `json:"handshake_response"`
		Exchanges         []struct {
			SID                string   `json:"sid"`
			RequestHeaderJSON  hexBytes `json:"request_header_json"`
			RequestBody        hexBytes `json:"request_body"`
			Request            hexBytes `json:"request"`
			ResponseHeaderJSON hexBytes `json:"response_header_json"`
			ResponseBody       hexBytes `json:"response_body"`
			Response           hexBytes `json:"response"`
		} `json:"exchanges"`
	} `json:"x"`
	E struct {
		Events []struct {
			Content hexBytes `json:"content"`
		} `json:"events"`
		Stream hexBytes `json:"stream"`
	} `json:"e"`
	C []struct {
		Direction  string   `json:"direction"`
		Plaintext  hexBytes `json:"plaintext"`
		Ciphertext hexBytes `json:"ciphertext"`
	} `json:"c"`
}

func loadVectors(t *testing.T) *vectorFile {
	t.Helper()
	b, err := os.ReadFile("../noise/testdata/vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var v vectorFile
	if err := json.Unmarshal(b, &v); err != nil {
		t.Fatal(err)
	}
	return &v
}

func (v *vectorFile) homeKey(t *testing.T) noise.KeyPair {
	kp, err := noise.NewKeyPair(v.Keys["home_static"].Private)
	if err != nil {
		t.Fatal(err)
	}
	return kp
}

func (v *vectorFile) msg1(channel string) []byte {
	for _, h := range v.Handshakes {
		if h.Channel == channel {
			return h.Msg1
		}
	}
	return nil
}

// fixedRandom returns the given bytes, then fails.
func fixedRandom(parts ...[]byte) io.Reader { return bytes.NewReader(bytes.Join(parts, nil)) }

type allPaired struct{}

func (allPaired) DeviceIDByStaticKey(ctx context.Context, key []byte) (string, bool, error) {
	return "d_vector", true, nil
}

func TestVectorsX(t *testing.T) {
	v := loadVectors(t)
	sid, _ := hex.DecodeString(v.X.Exchanges[0].SID)
	// The stub answers each vector request with the vector response after
	// checking that the envelope arrived intact.
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		key, ok := core.SealedPeer(r.Context())
		if !ok || !bytes.Equal(key, v.Keys["phone_static"].Public) {
			t.Errorf("sealed peer %x %v", key, ok)
		}
		body, _ := io.ReadAll(r.Body)
		for _, ex := range v.X.Exchanges {
			var hdr seal.RequestHeader
			json.Unmarshal(ex.RequestHeaderJSON, &hdr)
			if hdr.Method != r.Method || hdr.Path != r.URL.RequestURI() || !bytes.Equal(body, ex.RequestBody) {
				continue
			}
			for k, want := range hdr.Header {
				if got := r.Header.Get(k); got != want {
					t.Errorf("%s %s header %s = %q, want %q", r.Method, hdr.Path, k, got, want)
				}
			}
			var resp seal.ResponseHeader
			json.Unmarshal(ex.ResponseHeaderJSON, &resp)
			for k, val := range resp.Header {
				w.Header().Set(k, val)
			}
			w.WriteHeader(resp.Status)
			w.Write(ex.ResponseBody)
			return
		}
		t.Errorf("unexpected request %s %s", r.Method, r.URL)
		w.WriteHeader(599)
	})
	s, err := New(Config{
		Static:  v.homeKey(t),
		Handler: handler,
		Devices: allPaired{},
		Random:  fixedRandom(sid, v.Keys["home_ephemeral"].Private),
	})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	got, ok := s.ServeUnary(ctx, "192.0.2.1", v.X.HandshakeRequest)
	if !ok || !bytes.Equal(got, v.X.HandshakeResponse) {
		t.Fatalf("handshake response differs:\n got %x\nwant %x", got, v.X.HandshakeResponse)
	}
	for i, ex := range v.X.Exchanges {
		got, ok := s.ServeUnary(ctx, "192.0.2.1", ex.Request)
		if !ok || !bytes.Equal(got, ex.Response) {
			t.Errorf("exchange %d: response differs:\n got %x\nwant %x", i, got, ex.Response)
		}
	}
	// Each request again: the replay window answers 0x00.
	for i, ex := range v.X.Exchanges {
		if got, ok := s.ServeUnary(ctx, "192.0.2.1", ex.Request); !ok || !seal.IsSessionUnknown(got) {
			t.Errorf("replay %d: %x", i, got)
		}
	}
}

// edgeStream opens a stream of kind k from a fake edge and returns the
// edge's end and home's end.
func edgeStream(t *testing.T, k mux.Kind) (edgeEnd, homeEnd *mux.Stream) {
	t.Helper()
	a, b := mux.Pipe()
	edge := mux.NewSession(a, mux.RoleEdge, mux.Config{})
	home := mux.NewSession(b, mux.RoleHome, mux.Config{})
	t.Cleanup(func() { edge.Close(); home.Close(); edge.Wait(); home.Wait() })
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	es, err := edge.Open(ctx, k, "198.51.100.20")
	if err != nil {
		t.Fatal(err)
	}
	hs, err := home.Accept(ctx)
	if err != nil {
		t.Fatal(err)
	}
	return es, hs
}

func TestVectorsEventStream(t *testing.T) {
	v := loadVectors(t)
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/v1/stream" {
			t.Errorf("got %s %s", r.Method, r.URL)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		rc := http.NewResponseController(w)
		for _, ev := range v.E.Events {
			// Written in two pieces to check that events are cut at the
			// blank line, not at Write boundaries.
			text := append(append([]byte(nil), ev.Content...), "\n\n"...)
			w.Write(text[:3])
			w.Write(text[3:])
			if err := rc.Flush(); err != nil {
				t.Errorf("flush: %v", err)
			}
		}
	})
	s, err := New(Config{Static: v.homeKey(t), Handler: handler, Devices: allPaired{},
		Random: fixedRandom(v.Keys["home_ephemeral"].Private)})
	if err != nil {
		t.Fatal(err)
	}
	es, hs := edgeStream(t, mux.KindEvents)
	ctx := context.Background()
	es.Write(ctx, v.msg1("e"))
	s.ServeEvents(ctx, hs)

	var stream []byte
	for {
		b, err := es.Read(ctx)
		if err != nil {
			if err != io.EOF {
				t.Fatal(err)
			}
			break
		}
		stream = append(stream, b...)
	}
	if !bytes.Equal(stream, v.E.Stream) {
		t.Fatalf("event stream differs:\n got %x\nwant %x", stream, v.E.Stream)
	}
}

func TestVectorsCallChannel(t *testing.T) {
	v := loadVectors(t)
	var msg2 []byte
	for _, h := range v.Handshakes {
		if h.Channel == "c" {
			msg2 = h.Msg2
		}
	}
	done := make(chan struct{})
	calls := callconn.HandlerFunc(func(ctx context.Context, c callconn.Conn) {
		defer close(done)
		defer c.Close(1000, "")
		if c.DeviceID() != "d_vector" || c.RemoteAddr() != "198.51.100.20" {
			t.Errorf("conn %q %q", c.DeviceID(), c.RemoteAddr())
		}
		for i, m := range v.C {
			if m.Direction == "c2h" {
				got, err := c.Recv(ctx)
				if err != nil || !bytes.Equal(got, m.Plaintext) {
					t.Errorf("message %d: %x %v", i, got, err)
					return
				}
				continue
			}
			if err := c.Send(ctx, m.Plaintext); err != nil {
				t.Errorf("send %d: %v", i, err)
				return
			}
		}
	})
	s, err := New(Config{Static: v.homeKey(t), Handler: http.NotFoundHandler(), Devices: allPaired{}, Calls: calls,
		Random: fixedRandom(v.Keys["home_ephemeral"].Private)})
	if err != nil {
		t.Fatal(err)
	}
	es, hs := edgeStream(t, mux.KindCall)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	go s.ServeCallStream(ctx, hs)

	es.Write(ctx, v.msg1("c"))
	if got, err := es.Read(ctx); err != nil || !bytes.Equal(got, msg2) {
		t.Fatalf("msg2 %x %v", got, err)
	}
	for i, m := range v.C {
		if m.Direction == "c2h" {
			es.Write(ctx, m.Ciphertext)
			continue
		}
		got, err := es.Read(ctx)
		if err != nil || !bytes.Equal(got, m.Ciphertext) {
			t.Fatalf("message %d differs: %x %v", i, got, err)
		}
	}
	<-done
	if _, err := es.Read(ctx); err != io.EOF {
		t.Fatalf("after the handler: %v", err)
	}
	if code, ok := es.RemoteCloseCode(); !ok || code != 1000 {
		t.Errorf("close code %d %v", code, ok)
	}
}
