package noise

import (
	"crypto/rand"
	"errors"
	"fmt"
	"io"
)

// Handshake message bounds for IK. Message 1 is e(32) ‖ enc(s)(32+16) ‖
// enc(payload)(≥16); message 2 is e(32) ‖ enc(payload)(≥16).
const (
	// MaxHandshakeLen is the Noise message size limit, applied to handshake
	// messages (transport messages are framed by the caller, see CipherState).
	MaxHandshakeLen = 65535
	msg1MinLen      = DHLen + DHLen + TagLen + TagLen
	msg2MinLen      = DHLen + TagLen
	// MaxMsg1PayloadLen and MaxMsg2PayloadLen keep messages within MaxHandshakeLen.
	MaxMsg1PayloadLen = MaxHandshakeLen - msg1MinLen
	MaxMsg2PayloadLen = MaxHandshakeLen - msg2MinLen
)

var (
	// ErrWrongTurn is returned when a message is written or read out of order.
	ErrWrongTurn = errors.New("noise: not this party's turn in the handshake")
	// ErrHandshakeFailed is returned by a HandshakeState after any earlier
	// failure: the spec requires aborting, so the state is unusable.
	ErrHandshakeFailed = errors.New("noise: handshake already failed")
	// ErrHandshakeIncomplete is returned by Split before both messages ran.
	ErrHandshakeIncomplete = errors.New("noise: handshake not complete")
	// ErrShortMessage is returned for a handshake message below the minimum size.
	ErrShortMessage = errors.New("noise: handshake message too short")
	// ErrMessageTooLong is returned for a message over MaxHandshakeLen.
	ErrMessageTooLong = errors.New("noise: handshake message too long")
)

// Role is the side of the handshake.
type Role int

const (
	// Initiator is the phone: it knows the home's static key in advance.
	Initiator Role = iota + 1
	// Responder is the home gateway.
	Responder
)

func (r Role) String() string {
	switch r {
	case Initiator:
		return "initiator"
	case Responder:
		return "responder"
	default:
		return fmt.Sprintf("Role(%d)", int(r))
	}
}

// Config configures a HandshakeState.
type Config struct {
	// Prologue is mixed into the handshake hash; both sides must use the same
	// bytes (Simlink uses "simlink/1/" plus the channel name).
	Prologue []byte
	// Static is this party's static key pair.
	Static KeyPair
	// RemoteStatic is the responder's static public key. Required for the
	// initiator (the "<- s" pre-message); ignored for the responder, which
	// learns the initiator's key from message 1.
	RemoteStatic PublicKey
	// Random is the source of ephemeral private keys. Nil means crypto/rand.
	// Only tests reproducing fixed vectors should set it.
	Random io.Reader
}

// step tracks the handshake's progress: IK has exactly two messages.
type step int

const (
	stepMsg1 step = iota // initiator writes / responder reads message 1
	stepMsg2             // responder writes / initiator reads message 2
	stepDone
	stepFailed
)

// HandshakeState runs one Noise_IK handshake. It is not safe for
// concurrent use.
//
// The responder learns and authenticates the initiator's static key while
// reading message 1: ReadMessage only succeeds if the payload tag, which is
// keyed by DH(s_i, s_r), verifies. After that the caller can look the key up
// with PeerStatic and simply discard the HandshakeState to reject the device;
// no reply is produced unless WriteMessage is called.
type HandshakeState struct {
	role   Role
	ss     *symmetricState
	s      KeyPair
	e      KeyPair
	rs     PublicKey
	re     PublicKey
	hasRS  bool
	random io.Reader
	step   step
}

// NewHandshake creates a HandshakeState for role.
func NewHandshake(role Role, cfg Config) (*HandshakeState, error) {
	if role != Initiator && role != Responder {
		return nil, fmt.Errorf("noise: invalid role %v", role)
	}
	hs := &HandshakeState{
		role:   role,
		ss:     newSymmetricState(),
		s:      cfg.Static,
		random: cfg.Random,
	}
	if hs.random == nil {
		hs.random = rand.Reader
	}
	// Reject a static key whose public half does not match the private half:
	// a mismatch would only surface as an opaque decryption failure later.
	if check, err := NewKeyPair(cfg.Static.Private[:]); err != nil || check.Public != cfg.Static.Public {
		return nil, errors.New("noise: static key pair is inconsistent")
	}
	hs.ss.mixHash(cfg.Prologue)
	// Pre-message pattern "<- s": both sides hash the responder's static key.
	if role == Initiator {
		if cfg.RemoteStatic == (PublicKey{}) {
			return nil, errors.New("noise: initiator needs the responder's static key")
		}
		hs.rs = cfg.RemoteStatic
		hs.hasRS = true
		hs.ss.mixHash(hs.rs[:])
	} else {
		hs.ss.mixHash(hs.s.Public[:])
	}
	return hs, nil
}

// Role reports which side this state is.
func (hs *HandshakeState) Role() Role { return hs.role }

// Complete reports whether both handshake messages have been processed.
func (hs *HandshakeState) Complete() bool { return hs.step == stepDone }

// PeerStatic returns the peer's static public key: for the initiator the
// configured responder key, for the responder the key authenticated by
// message 1. ok is false before the responder has read message 1.
func (hs *HandshakeState) PeerStatic() (key PublicKey, ok bool) {
	return hs.rs, hs.hasRS
}

// HandshakeHash returns h, which uniquely identifies the handshake
// transcript (channel binding). It is final only once Complete is true.
func (hs *HandshakeState) HandshakeHash() []byte {
	h := hs.ss.h
	return h[:]
}

func (hs *HandshakeState) writes() bool {
	return (hs.role == Initiator) == (hs.step == stepMsg1)
}

// WriteMessage produces the next handshake message carrying payload.
// The initiator calls it first; the responder calls it after ReadMessage.
func (hs *HandshakeState) WriteMessage(payload []byte) ([]byte, error) {
	switch {
	case hs.step == stepFailed:
		return nil, ErrHandshakeFailed
	case hs.step == stepDone || !hs.writes():
		return nil, ErrWrongTurn
	}
	limit := MaxMsg1PayloadLen
	if hs.step == stepMsg2 {
		limit = MaxMsg2PayloadLen
	}
	if len(payload) > limit {
		return nil, ErrMessageTooLong
	}
	msg, err := hs.write(payload)
	if err != nil {
		hs.step = stepFailed
		return nil, err
	}
	hs.step++
	return msg, nil
}

func (hs *HandshakeState) write(payload []byte) ([]byte, error) {
	e, err := generateKeyPair(hs.random)
	if err != nil {
		return nil, err
	}
	hs.e = e
	msg := make([]byte, 0, msg1MinLen+len(payload))
	// Token "e".
	msg = append(msg, e.Public[:]...)
	hs.ss.mixHash(e.Public[:])

	if hs.step == stepMsg1 {
		// -> e, es, s, ss
		if err := hs.mixDH(hs.e, hs.rs); err != nil {
			return nil, err
		}
		if msg, err = hs.ss.encryptAndHash(msg, hs.s.Public[:]); err != nil {
			return nil, err
		}
		if err := hs.mixDH(hs.s, hs.rs); err != nil {
			return nil, err
		}
	} else {
		// <- e, ee, se  (se = DH(initiator static, responder ephemeral))
		if err := hs.mixDH(hs.e, hs.re); err != nil {
			return nil, err
		}
		if err := hs.mixDH(hs.e, hs.rs); err != nil {
			return nil, err
		}
	}
	return hs.ss.encryptAndHash(msg, payload)
}

// ReadMessage processes the peer's next handshake message and returns its
// payload. Any error is final: the state refuses further use.
func (hs *HandshakeState) ReadMessage(msg []byte) ([]byte, error) {
	switch {
	case hs.step == stepFailed:
		return nil, ErrHandshakeFailed
	case hs.step == stepDone || hs.writes():
		return nil, ErrWrongTurn
	}
	payload, err := hs.read(msg)
	if err != nil {
		hs.step = stepFailed
		return nil, err
	}
	hs.step++
	return payload, nil
}

func (hs *HandshakeState) read(msg []byte) ([]byte, error) {
	if len(msg) > MaxHandshakeLen {
		return nil, ErrMessageTooLong
	}
	minLen := msg1MinLen
	if hs.step == stepMsg2 {
		minLen = msg2MinLen
	}
	if len(msg) < minLen {
		return nil, ErrShortMessage
	}
	// Token "e".
	copy(hs.re[:], msg[:DHLen])
	hs.ss.mixHash(hs.re[:])
	rest := msg[DHLen:]

	if hs.step == stepMsg1 {
		// -> e, es, s, ss
		if err := hs.mixDH(hs.s, hs.re); err != nil {
			return nil, err
		}
		rsBytes, err := hs.ss.decryptAndHash(rest[:DHLen+TagLen])
		if err != nil {
			return nil, err
		}
		rest = rest[DHLen+TagLen:]
		rs, err := ParsePublicKey(rsBytes)
		if err != nil {
			return nil, err
		}
		if err := hs.mixDH(hs.s, rs); err != nil {
			return nil, err
		}
		// Only expose the key once the payload below has authenticated it.
		payload, err := hs.ss.decryptAndHash(rest)
		if err != nil {
			return nil, err
		}
		hs.rs, hs.hasRS = rs, true
		return payload, nil
	}
	// <- e, ee, se
	if err := hs.mixDH(hs.e, hs.re); err != nil {
		return nil, err
	}
	if err := hs.mixDH(hs.s, hs.re); err != nil {
		return nil, err
	}
	return hs.ss.decryptAndHash(rest)
}

func (hs *HandshakeState) mixDH(kp KeyPair, peer PublicKey) error {
	shared, err := dh(kp, peer)
	if err != nil {
		return err
	}
	return hs.ss.mixKey(shared)
}

// Split returns the two transport CipherStates once the handshake is
// complete: c2h encrypts initiator→responder (phone→home), h2c the reverse.
// Both sides get the same pair; each uses c2h or h2c according to its role.
func (hs *HandshakeState) Split() (c2h, h2c *CipherState, err error) {
	if hs.step != stepDone {
		return nil, nil, ErrHandshakeIncomplete
	}
	return hs.ss.split()
}
