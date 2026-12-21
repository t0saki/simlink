package seal

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"

	"simlink/gateway/internal/noise"
)

// ChunkHeaderLen is the 4-byte big-endian length in front of each "e" chunk.
const ChunkHeaderLen = 4

// DefaultMaxChunkLen bounds a chunk when the reader is given no limit: the
// largest padded frame plus its AEAD tag.
const DefaultMaxChunkLen = MaxPaddedLen + noise.TagLen

// AppendChunk appends length(4, BE) ‖ b to dst.
func AppendChunk(dst, b []byte) ([]byte, error) {
	if uint64(len(b)) > 0xFFFFFFFF {
		return nil, fmt.Errorf("%w: chunk of %d bytes", ErrTooLarge, len(b))
	}
	dst = binary.BigEndian.AppendUint32(dst, uint32(len(b)))
	return append(dst, b...), nil
}

// ChunkWriter writes "e" stream chunks. Each chunk is written with a single
// Write call so that a flushing writer emits it as one unit; flushing is the
// caller's business (the HTTP layer flushes after every chunk).
type ChunkWriter struct {
	w   io.Writer
	buf []byte
}

// NewChunkWriter returns a ChunkWriter on w.
func NewChunkWriter(w io.Writer) *ChunkWriter { return &ChunkWriter{w: w} }

// WriteChunk writes one chunk.
func (cw *ChunkWriter) WriteChunk(b []byte) error {
	buf, err := AppendChunk(cw.buf[:0], b)
	if err != nil {
		return err
	}
	cw.buf = buf
	_, err = cw.w.Write(buf)
	return err
}

// ChunkReader reads "e" stream chunks.
type ChunkReader struct {
	r   io.Reader
	max int
}

// NewChunkReader returns a reader that rejects chunks longer than max
// bytes; max <= 0 means DefaultMaxChunkLen.
func NewChunkReader(r io.Reader, max int) *ChunkReader {
	if max <= 0 {
		max = DefaultMaxChunkLen
	}
	return &ChunkReader{r: r, max: max}
}

// ReadChunk returns the next chunk in a newly allocated slice. It returns
// io.EOF only at a clean chunk boundary, io.ErrUnexpectedEOF if the stream
// ends inside a chunk and ErrTooLarge (before allocating) for an oversized
// length.
func (cr *ChunkReader) ReadChunk() ([]byte, error) {
	var hdr [ChunkHeaderLen]byte
	if _, err := io.ReadFull(cr.r, hdr[:]); err != nil {
		return nil, err // io.EOF or io.ErrUnexpectedEOF, as documented
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if uint64(n) > uint64(cr.max) {
		return nil, fmt.Errorf("%w: chunk of %d bytes (limit %d)", ErrTooLarge, n, cr.max)
	}
	b := make([]byte, n)
	if _, err := io.ReadFull(cr.r, b); err != nil {
		if errors.Is(err, io.EOF) {
			err = io.ErrUnexpectedEOF
		}
		return nil, err
	}
	return b, nil
}

// SealEvent pads one SSE event text (or ": keepalive") and encrypts it with
// h2c's implicit counter and empty AD, giving the bytes of one "e" chunk
// after the handshake chunk.
func SealEvent(h2c *noise.CipherState, event []byte) ([]byte, error) {
	frame, err := Pad(event)
	if err != nil {
		return nil, err
	}
	return h2c.Encrypt(nil, nil, frame)
}

// OpenEvent decrypts one "e" chunk with the implicit counter and unpads it.
// Any error means the stream is broken and must be dropped
// (docs/transport.md 5.2).
func OpenEvent(h2c *noise.CipherState, ciphertext []byte) ([]byte, error) {
	frame, err := h2c.Decrypt(nil, nil, ciphertext)
	if err != nil {
		return nil, err
	}
	return Unpad(frame)
}

// KeepaliveEvent is the content of the heartbeat frame home sends every 15
// seconds on the "e" channel.
const KeepaliveEvent = ": keepalive"
