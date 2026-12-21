// Package callconn is the seam between whatever carries a call channel
// (a plain WebSocket on the LAN, or a Noise-sealed stream relayed through
// the edge) and the code that runs calls. See docs/transport.md section 6.
package callconn

import "context"

// Conn is one call channel to one paired device. Messages are the plaintext
// of transport.md 6.1: a type byte followed by a control frame or an audio
// frame (use the seal package's EncodeControl / EncodeAudio /
// DecodeCallMessage). Encryption, if any, is below this interface.
//
// Recv and Send may be used from different goroutines; neither is called
// concurrently with itself.
type Conn interface {
	// Recv returns the next message. It fails when the channel is closed or
	// broken, or when ctx ends.
	Recv(ctx context.Context) ([]byte, error)

	// Send writes one message. Audio must never queue behind a stalled
	// peer for long: implementations bound their buffering and return an
	// error (after which the channel is dead) rather than block for seconds.
	Send(ctx context.Context, msg []byte) error

	// Close ends the channel with a WebSocket close code (1000 normal).
	// It is safe to call more than once and from any goroutine, and it
	// unblocks Recv and Send.
	Close(code int, reason string) error

	// DeviceID is the paired device this channel was authenticated as.
	DeviceID() string

	// RemoteAddr is the phone's address as far as it is known, for logs.
	RemoteAddr() string
}

// Handler runs one call channel until it is finished. It must return
// promptly once the Conn fails or ctx ends, and must Close the Conn.
type Handler interface {
	ServeCall(ctx context.Context, c Conn)
}

// HandlerFunc adapts a function to Handler.
type HandlerFunc func(ctx context.Context, c Conn)

// ServeCall calls f.
func (f HandlerFunc) ServeCall(ctx context.Context, c Conn) { f(ctx, c) }
