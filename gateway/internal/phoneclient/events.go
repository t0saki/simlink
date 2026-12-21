package phoneclient

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"

	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/seal"
)

// Event is one event-stream item: a named event with data, or a comment
// (": connected", ": keepalive").
type Event struct {
	Name    string
	Data    string
	Comment string
}

// IsKeepalive reports whether e is the heartbeat comment.
func (e Event) IsKeepalive() bool { return e.Name == "" && e.Comment == "keepalive" }

// parseEvent parses the text of one SSE event (without the blank line).
func parseEvent(text string) Event {
	var e Event
	var data []string
	for line := range strings.SplitSeq(text, "\n") {
		line = strings.TrimSuffix(line, "\r")
		switch {
		case strings.HasPrefix(line, ":"):
			e.Comment = strings.TrimSpace(line[1:])
		case strings.HasPrefix(line, "event:"):
			e.Name = strings.TrimSpace(line[len("event:"):])
		case strings.HasPrefix(line, "data:"):
			data = append(data, strings.TrimPrefix(line[len("data:"):], " "))
		}
	}
	e.Data = strings.Join(data, "\n")
	return e
}

// EventStream is an open event stream. Next is not safe for concurrent use.
type EventStream struct {
	body io.ReadCloser
	// sealed mode
	cr  *seal.ChunkReader
	h2c *noise.CipherState
	// plaintext mode
	br *bufio.Reader
}

// maxEventChunk bounds one chunk, as the app does.
const maxEventChunk = 4 << 20

// Events opens the event stream. In sealed mode it returns once home's
// handshake answer has been verified (the definition of "connected"). The
// stream ends when ctx ends or Close is called.
func (c *Client) Events(ctx context.Context) (*EventStream, error) {
	if !c.creds.Sealed() {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.creds.Root+"/v1/stream", nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("Accept", "text/event-stream")
		req.Header.Set("Authorization", "Bearer "+c.creds.Token)
		resp, err := c.http.Do(req)
		if err != nil {
			return nil, err
		}
		if resp.StatusCode != http.StatusOK {
			b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<16))
			resp.Body.Close()
			return nil, &StatusError{Response: &Response{Status: resp.StatusCode, Body: b}}
		}
		return &EventStream{body: resp.Body, br: bufio.NewReader(resp.Body)}, nil
	}

	hs, err := c.initiator("e")
	if err != nil {
		return nil, err
	}
	msg1, err := hs.WriteMessage(nil)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.creds.Root+"/e", bytes.NewReader(msg1))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("Accept", "application/octet-stream")
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		return nil, &RelayError{Status: resp.StatusCode, Offline: strings.EqualFold(resp.Header.Get("X-Relay"), "offline")}
	}
	cr := seal.NewChunkReader(resp.Body, maxEventChunk)
	msg2, err := cr.ReadChunk()
	if err != nil {
		resp.Body.Close()
		return nil, fmt.Errorf("phoneclient: event stream ended before the handshake answer: %w", err)
	}
	if _, err := hs.ReadMessage(msg2); err != nil {
		resp.Body.Close()
		return nil, fmt.Errorf("%w: event stream handshake: %v", ErrBadResponse, err)
	}
	_, h2c, err := hs.Split()
	if err != nil {
		resp.Body.Close()
		return nil, err
	}
	return &EventStream{body: resp.Body, cr: cr, h2c: h2c}, nil
}

// Next returns the next event. io.EOF means home ended the stream cleanly;
// any other error means it broke. Either way the app reconnects.
func (s *EventStream) Next() (Event, error) {
	if s.cr != nil {
		ct, err := s.cr.ReadChunk()
		if err != nil {
			return Event{}, err
		}
		text, err := seal.OpenEvent(s.h2c, ct)
		if err != nil {
			return Event{}, fmt.Errorf("%w: event: %v", ErrBadResponse, err)
		}
		return parseEvent(string(text)), nil
	}
	var lines []string
	for {
		line, err := s.br.ReadString('\n')
		if err != nil {
			if errors.Is(err, io.EOF) && len(lines) > 0 {
				err = io.ErrUnexpectedEOF
			}
			return Event{}, err
		}
		line = strings.TrimRight(line, "\r\n")
		if line == "" {
			if len(lines) == 0 {
				continue
			}
			return parseEvent(strings.Join(lines, "\n")), nil
		}
		lines = append(lines, line)
	}
}

// Close ends the stream.
func (s *EventStream) Close() error { return s.body.Close() }
