package seal

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"strings"
)

// EnvelopeHeaderLenSize is the 2-byte big-endian header length prefix.
const EnvelopeHeaderLenSize = 2

// MaxEnvelopeHeaderLen is the largest header JSON the 2-byte prefix allows.
const MaxEnvelopeHeaderLen = 0xFFFF

// RequestHeader is the header JSON of a sealed request (docs/transport.md
// 4.4): {"m": method, "p": path+query relative to the root, "h": headers}.
// Header names are lowercase, one value per name.
type RequestHeader struct {
	Method string            `json:"m"`
	Path   string            `json:"p"`
	Header map[string]string `json:"h,omitempty"`
}

// ResponseHeader is the header JSON of a sealed response:
// {"s": status, "h": headers}.
type ResponseHeader struct {
	Status int               `json:"s"`
	Header map[string]string `json:"h,omitempty"`
}

func (h RequestHeader) validate() error {
	if h.Method == "" || strings.ContainsAny(h.Method, " \r\n") {
		return fmt.Errorf("%w: bad method %q", ErrMalformed, h.Method)
	}
	if !strings.HasPrefix(h.Path, "/") {
		return fmt.Errorf("%w: path must start with /", ErrMalformed)
	}
	return nil
}

func (h ResponseHeader) validate() error {
	if h.Status < 100 || h.Status > 599 {
		return fmt.Errorf("%w: status %d", ErrMalformed, h.Status)
	}
	return nil
}

// EncodeRequestEnvelope returns len(2) ‖ header JSON ‖ body.
func EncodeRequestEnvelope(h RequestHeader, body []byte) ([]byte, error) {
	if err := h.validate(); err != nil {
		return nil, err
	}
	return encodeEnvelope(h, body)
}

// DecodeRequestEnvelope parses a request envelope; body aliases b.
// Header names are lowercased.
func DecodeRequestEnvelope(b []byte) (RequestHeader, []byte, error) {
	var h RequestHeader
	body, err := decodeEnvelope(b, &h)
	if err != nil {
		return RequestHeader{}, nil, err
	}
	if err := h.validate(); err != nil {
		return RequestHeader{}, nil, err
	}
	if h.Header, err = lowerHeader(h.Header); err != nil {
		return RequestHeader{}, nil, err
	}
	return h, body, nil
}

// EncodeResponseEnvelope returns len(2) ‖ header JSON ‖ body.
func EncodeResponseEnvelope(h ResponseHeader, body []byte) ([]byte, error) {
	if err := h.validate(); err != nil {
		return nil, err
	}
	return encodeEnvelope(h, body)
}

// DecodeResponseEnvelope parses a response envelope; body aliases b.
// Header names are lowercased.
func DecodeResponseEnvelope(b []byte) (ResponseHeader, []byte, error) {
	var h ResponseHeader
	body, err := decodeEnvelope(b, &h)
	if err != nil {
		return ResponseHeader{}, nil, err
	}
	if err := h.validate(); err != nil {
		return ResponseHeader{}, nil, err
	}
	if h.Header, err = lowerHeader(h.Header); err != nil {
		return ResponseHeader{}, nil, err
	}
	return h, body, nil
}

// lowerHeader normalises header names to lowercase so lookups need not care
// how the peer spelled them. Two spellings of one name are ambiguous and
// rejected rather than resolved arbitrarily.
func lowerHeader(h map[string]string) (map[string]string, error) {
	if len(h) == 0 {
		return nil, nil
	}
	out := make(map[string]string, len(h))
	for k, v := range h {
		lk := strings.ToLower(k)
		if _, dup := out[lk]; dup {
			return nil, fmt.Errorf("%w: duplicate header %q", ErrMalformed, lk)
		}
		out[lk] = v
	}
	return out, nil
}

// EncodeEnvelopeRaw frames already-encoded header JSON. It exists so test
// vectors and other implementations can reproduce exact bytes.
func EncodeEnvelopeRaw(headerJSON, body []byte) ([]byte, error) {
	if len(headerJSON) > MaxEnvelopeHeaderLen {
		return nil, fmt.Errorf("%w: header of %d bytes", ErrTooLarge, len(headerJSON))
	}
	out := make([]byte, EnvelopeHeaderLenSize, EnvelopeHeaderLenSize+len(headerJSON)+len(body))
	binary.BigEndian.PutUint16(out, uint16(len(headerJSON)))
	out = append(out, headerJSON...)
	return append(out, body...), nil
}

func encodeEnvelope(header any, body []byte) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	// Paths and header values may contain & < >; HTML escaping would only
	// make the bytes differ from what other encoders produce.
	enc.SetEscapeHTML(false)
	if err := enc.Encode(header); err != nil {
		return nil, fmt.Errorf("seal: encoding header: %w", err)
	}
	return EncodeEnvelopeRaw(bytes.TrimSuffix(buf.Bytes(), []byte("\n")), body)
}

func decodeEnvelope(b []byte, header any) ([]byte, error) {
	if len(b) < EnvelopeHeaderLenSize {
		return nil, fmt.Errorf("%w: envelope of %d bytes", ErrTruncated, len(b))
	}
	n := int(binary.BigEndian.Uint16(b))
	rest := b[EnvelopeHeaderLenSize:]
	if n > len(rest) {
		return nil, fmt.Errorf("%w: header declares %d bytes, has %d", ErrTruncated, n, len(rest))
	}
	raw := rest[:n]
	// The header must be one JSON object; json.Unmarshal alone would accept
	// "null", which would leave a zero header.
	if len(bytes.TrimSpace(raw)) == 0 || bytes.TrimSpace(raw)[0] != '{' {
		return nil, fmt.Errorf("%w: header is not a JSON object", ErrMalformed)
	}
	if err := json.Unmarshal(raw, header); err != nil {
		return nil, fmt.Errorf("%w: header JSON: %v", ErrMalformed, err)
	}
	return rest[n:], nil
}
