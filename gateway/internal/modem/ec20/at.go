package ec20

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Command priorities, most urgent first. The engine always runs the most
// urgent queued command next, so call control waits at most for the command
// already in flight.
const (
	prioCall     = iota // ATD, ATA, AT+CHUP, AT+VTS, AT+QPCMV, AT+CEER
	prioCallPoll        // AT+CLCC while a call exists
	prioNormal          // status polls, sending and deleting SMS
	prioScan            // SMS storage scans
	numPrio
)

// Default command timeouts.
const (
	timeoutDefault = 5 * time.Second
	timeoutList    = 30 * time.Second
	timeoutSend    = 60 * time.Second // per part, from the prompt to +CMGS
	timeoutPrompt  = 10 * time.Second
	timeoutResync  = 3 * time.Second
	maxTimeouts    = 3 // consecutive timeouts before the port is declared dead
	maxLine        = 8 << 10

	escPause = 50 * time.Millisecond // after ESC, before the next command
)

// errPortClosed means the AT port failed or was closed; the driver maps it
// to modem.ErrOffline at its API.
var errPortClosed = errors.New("ec20: AT port closed")

// ErrTimeout matches every command the module did not finish in time.
var ErrTimeout = errors.New("ec20: command timed out")

// CommandError is a final error result for one command. Command is already
// redacted, so the error is safe to log.
type CommandError struct {
	Command string
	Result  string // "ERROR", "+CME ERROR: ...", "+CMS ERROR: ...", "NO CARRIER", ...
}

func (e *CommandError) Error() string { return fmt.Sprintf("ec20: %s: %s", e.Command, e.Result) }

// request is one command for the engine.
type request struct {
	cmd     string
	prio    int
	timeout time.Duration
	// store, when set, is the SMS storage (AT+CPMS <mem1>) the command
	// operates on; the engine selects it first if needed.
	store string
	// payload is sent after the "> " prompt, followed by Ctrl-Z (AT+CMGS).
	payload []byte
	ctx     context.Context
	done    chan reply // buffered, receives exactly once

	// submitted, when set, is set once payload and Ctrl-Z have been written:
	// from then on the module may have sent the message, whatever the
	// result.
	submitted *atomic.Bool
}

type reply struct {
	lines []string
	err   error
}

// token is what the reader hands the engine: a line, the input prompt, or
// the read error that ended it.
type token struct {
	line   string
	prompt bool
	err    error
}

// engine owns the AT port: it serialises commands by priority, matches
// responses to the command in flight and passes everything else on as URCs.
type engine struct {
	port Port
	log  *slog.Logger
	urc  func(string) // called from the engine goroutine; must not block

	mu     sync.Mutex
	queues [numPrio][]*request
	wake   chan struct{}

	tokens chan token
	quit   chan struct{} // closed when the loop ends, so the reader never blocks
	dead   chan struct{} // closed when run returns
	err    error         // why, valid after dead is closed

	// Engine-goroutine state.
	stale    bool   // a command timed out, or the port is new: resync first
	timeouts int    // consecutive timeouts
	store    string // SMS storage currently selected as <mem1>, "" unknown
	cont     bool   // the next line continues a two-line URC (+CMT, +CDS)
}

func newEngine(port Port, log *slog.Logger, urc func(string)) *engine {
	return &engine{
		port:   port,
		log:    log,
		urc:    urc,
		wake:   make(chan struct{}, 1),
		tokens: make(chan token, 64),
		quit:   make(chan struct{}),
		dead:   make(chan struct{}),
	}
}

// Do queues a command and waits for its result. A cancelled context stops
// the wait; a command the module already received still runs to completion.
func (e *engine) Do(ctx context.Context, r request) ([]string, error) {
	if r.timeout == 0 {
		r.timeout = timeoutDefault
	}
	r.ctx = ctx
	r.done = make(chan reply, 1)
	select {
	case <-e.dead:
		return nil, errPortClosed
	default:
	}
	e.mu.Lock()
	e.queues[r.prio] = append(e.queues[r.prio], &r)
	e.mu.Unlock()
	select {
	case e.wake <- struct{}{}:
	default:
	}
	select {
	case rep := <-r.done:
		return rep.lines, rep.err
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-e.dead:
		// The engine may have answered just before dying.
		select {
		case rep := <-r.done:
			return rep.lines, rep.err
		default:
			return nil, errPortClosed
		}
	}
}

// pending reports whether a command at prio or more urgent is waiting.
func (e *engine) pending(prio int) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	for p := 0; p <= prio; p++ {
		if len(e.queues[p]) > 0 {
			return true
		}
	}
	return false
}

func (e *engine) next() *request {
	e.mu.Lock()
	defer e.mu.Unlock()
	for p := range e.queues {
		for len(e.queues[p]) > 0 {
			r := e.queues[p][0]
			e.queues[p][0] = nil
			e.queues[p] = e.queues[p][1:]
			if r.ctx.Err() != nil {
				r.done <- reply{err: r.ctx.Err()}
				continue // the caller gave up before we started
			}
			return r
		}
	}
	return nil
}

// run drives the port until it fails or ctx ends. It closes the port.
func (e *engine) run(ctx context.Context) error {
	readerDone := make(chan struct{})
	go func() {
		defer close(readerDone)
		e.read()
	}()
	err := e.loop(ctx)
	close(e.quit)
	e.port.Close()
	<-readerDone
	e.err = err
	close(e.dead)
	e.mu.Lock()
	for p := range e.queues {
		for _, r := range e.queues[p] {
			r.done <- reply{err: errPortClosed}
		}
		e.queues[p] = nil
	}
	e.mu.Unlock()
	return err
}

func (e *engine) loop(ctx context.Context) error {
	for {
		if r := e.next(); r != nil {
			rep := e.execute(ctx, r)
			r.done <- rep
			if errors.Is(rep.err, errPortClosed) {
				return rep.err
			}
			if e.timeouts >= maxTimeouts {
				return fmt.Errorf("%w: %d commands in a row timed out", errPortClosed, e.timeouts)
			}
			continue
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-e.wake:
		case t := <-e.tokens:
			if t.err != nil {
				return fmt.Errorf("%w: %v", errPortClosed, t.err)
			}
			if !t.prompt {
				e.dispatchIdle(t.line)
			}
		}
	}
}

// read splits the byte stream into lines. The "> " input prompt has no line
// terminator, so it is recognised on its own.
func (e *engine) read() {
	br := bufio.NewReaderSize(e.port, 4096)
	var line []byte
	for {
		b, err := br.ReadByte()
		if err != nil {
			if err == io.EOF {
				err = io.ErrUnexpectedEOF // a tty that hung up
			}
			e.send(token{err: err})
			return
		}
		switch {
		case b == '\r' || b == '\n':
			if len(line) > 0 {
				if !e.send(token{line: string(line)}) {
					return
				}
				line = line[:0]
			}
		case len(line) >= maxLine:
			// Garbage without line ends: drop rather than grow forever.
		default:
			line = append(line, b)
			if len(line) == 2 && line[0] == '>' && line[1] == ' ' {
				if !e.send(token{prompt: true}) {
					return
				}
				line = line[:0]
			}
		}
	}
}

func (e *engine) send(t token) bool {
	select {
	case e.tokens <- t:
		return true
	case <-e.quit:
		return false
	}
}

// urcPrefixes start lines the module may send at any time. A line with one
// of them is still a response when the command in flight queries the same
// name (see isResponse).
var urcPrefixes = []string{
	"RING", "+CRING:", "+CLIP:", "+CCWA:", "+QIND:", "+CMTI:", "+CDSI:", "+CMT:", "+CDS:", "+CBM:",
	"NO CARRIER", "BUSY", "NO ANSWER", "NO DIALTONE",
	"+CREG:", "+CEREG:", "+CGREG:", "+CPIN:", "+QUSIM:", "+QSIMSTAT:", "+CFUN:",
	"RDY", "POWERED DOWN", "+CUSD:", "+CGEV:", "+QIURC:", "+QSTK:",
}

// callResults are V.250 final result codes for ATD/ATA that VoLTE delivers
// unsolicited, long after ATD's OK.
var callResults = []string{"NO CARRIER", "BUSY", "NO ANSWER", "NO DIALTONE"}

func urcPrefix(line string) string {
	for _, p := range urcPrefixes {
		if strings.HasPrefix(line, p) {
			return p
		}
	}
	return ""
}

// commandName is the extended name of a command, "+CPMS" for
// `AT+CPMS="ME"`, "" for basic commands such as ATD.
func commandName(cmd string) string {
	upper := strings.ToUpper(cmd)
	if !strings.HasPrefix(upper, "AT+") {
		return ""
	}
	name := upper[2:]
	if i := strings.IndexAny(name, "=?"); i >= 0 {
		name = name[:i]
	}
	return name
}

// isResponse decides whether a line with a URC prefix answers cmd. Only a
// read ("?") or an execute (no "=") form of the same command produces it:
// "+CLIP: 0,1" answers AT+CLIP?, while "+CLIP:" during AT+CLIP=1 is a call.
func isResponse(line, prefix, cmd string) bool {
	name := commandName(cmd)
	if name == "" || strings.TrimSuffix(prefix, ":") != name {
		return false
	}
	return strings.Contains(cmd, "?") || !strings.Contains(cmd, "=")
}

func isFinalError(line string) bool {
	return line == "ERROR" || strings.HasPrefix(line, "+CME ERROR:") || strings.HasPrefix(line, "+CMS ERROR:")
}

func isCallResult(line string) bool {
	for _, r := range callResults {
		if line == r {
			return true
		}
	}
	return false
}

// dispatchIdle handles a line that arrives with no command in flight.
func (e *engine) dispatchIdle(line string) {
	if e.cont {
		e.cont = false
		e.deliver(line)
		return
	}
	if p := urcPrefix(line); p == "+CMT:" || p == "+CDS:" {
		e.cont = true // the PDU follows on the next line
	}
	e.deliver(line)
}

func (e *engine) deliver(line string) {
	e.log.Debug("at urc", "line", redactLine(line))
	if line == "RDY" {
		e.store = "" // a restarted module's <mem1> is whatever it starts with
	}
	e.urc(line)
}

// execute runs one request, selecting its SMS storage first when needed.
func (e *engine) execute(ctx context.Context, r *request) reply {
	if e.stale {
		if err := e.resync(ctx, min(timeoutResync, r.timeout)); err != nil {
			return reply{err: err}
		}
	}
	if r.store != "" && r.store != e.store {
		sel := &request{cmd: `AT+CPMS="` + r.store + `"`, timeout: timeoutDefault}
		if rep := e.exchange(ctx, sel); rep.err != nil {
			e.store = ""
			return rep
		}
		e.store = r.store
	}
	if r.cmd == "" {
		return reply{} // only the storage selection was wanted
	}
	return e.exchange(ctx, r)
}

// exchange writes one command and collects its response.
func (e *engine) exchange(ctx context.Context, r *request) reply {
	label := redactCommand(r.cmd)
	e.log.Debug("at send", "cmd", label)
	if _, err := e.port.Write([]byte(r.cmd + "\r")); err != nil {
		return reply{err: fmt.Errorf("%w: write: %v", errPortClosed, err)}
	}
	timer := time.NewTimer(r.timeout)
	defer timer.Stop()
	if r.payload != nil {
		timer.Reset(timeoutPrompt)
	}
	waitingPrompt := r.payload != nil
	var lines []string
	for {
		select {
		case <-ctx.Done():
			e.stale = true
			return reply{err: fmt.Errorf("%w: %v", errPortClosed, ctx.Err())}
		case <-timer.C:
			if waitingPrompt {
				// Leave text input mode without sending anything.
				e.port.Write([]byte{0x1B})
			}
			e.stale = true
			e.timeouts++
			e.log.Warn("at timeout", "cmd", label, "after", r.timeout)
			return reply{lines: lines, err: fmt.Errorf("%w: %s", ErrTimeout, label)}
		case t := <-e.tokens:
			if t.err != nil {
				return reply{err: fmt.Errorf("%w: %v", errPortClosed, t.err)}
			}
			if t.prompt {
				if waitingPrompt {
					waitingPrompt = false
					e.log.Debug("at send", "payload", fmt.Sprintf("<pdu %d bytes>", len(r.payload)/2))
					b := append(append([]byte(nil), r.payload...), 0x1A)
					n, err := e.port.Write(b)
					if n == len(b) && r.submitted != nil {
						r.submitted.Store(true) // Ctrl-Z is out, even if err says otherwise
					}
					if err != nil {
						return reply{err: fmt.Errorf("%w: write: %v", errPortClosed, err)}
					}
					timer.Reset(r.timeout)
				}
				continue
			}
			done, rep := e.classify(t.line, r, label, &lines)
			if done {
				e.timeouts = 0
				return rep
			}
		}
	}
}

// classify sorts one line received while r is in flight. It returns true
// with the reply once r has its final result.
func (e *engine) classify(line string, r *request, label string, lines *[]string) (bool, reply) {
	if e.cont {
		e.cont = false
		e.deliver(line)
		return false, reply{}
	}
	if isCallResult(line) {
		// Always a call event; it also ends ATD/ATA if one is in flight.
		e.deliver(line)
		if up := strings.ToUpper(r.cmd); strings.HasPrefix(up, "ATD") || strings.HasPrefix(up, "ATA") {
			return true, reply{lines: *lines, err: &CommandError{Command: label, Result: line}}
		}
		return false, reply{}
	}
	if p := urcPrefix(line); p != "" && !isResponse(line, p, r.cmd) {
		if p == "+CMT:" || p == "+CDS:" {
			e.cont = true
		}
		e.deliver(line)
		return false, reply{}
	}
	switch {
	case line == "OK":
		return true, reply{lines: *lines}
	case isFinalError(line):
		e.log.Debug("at error", "cmd", label, "result", line)
		return true, reply{lines: *lines, err: &CommandError{Command: label, Result: line}}
	case line == r.cmd || (strings.HasPrefix(line, "AT") && strings.EqualFold(line, r.cmd)):
		return false, reply{} // echo, before ATE0 takes effect
	}
	e.log.Debug("at recv", "line", redactLine(line))
	*lines = append(*lines, line)
	return false, reply{}
}

// resync realigns replies with commands after a timeout, when the late
// answer to the abandoned command may still be on its way, and on a newly
// opened port. It asks AT+CMEE?, whose "+CMEE:" line no other command
// produces, and discards everything before that answer's OK.
//
// It first sends ESC: the module may sit at the "> " prompt of an AT+CMGS
// (a prompt that came after its timeout, or a previous process that died
// there), where it would take every command as message text. ESC leaves
// that mode without sending anything; Ctrl-Z would send the garbage, so it
// is never used here. In command mode ESC is a stray character: the "\r"
// after it ends that line, and whatever the module answers to it (nothing,
// an echo, ERROR) comes before "+CMEE:" and is discarded.
func (e *engine) resync(ctx context.Context, timeout time.Duration) error {
	if _, err := e.port.Write([]byte{0x1B}); err != nil {
		return fmt.Errorf("%w: write: %v", errPortClosed, err)
	}
	select {
	case <-ctx.Done():
		return fmt.Errorf("%w: %v", errPortClosed, ctx.Err())
	case <-time.After(escPause):
	}
	if _, err := e.port.Write([]byte("\rAT+CMEE?\r")); err != nil {
		return fmt.Errorf("%w: write: %v", errPortClosed, err)
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	answered := false
	for {
		select {
		case <-ctx.Done():
			return fmt.Errorf("%w: %v", errPortClosed, ctx.Err())
		case <-timer.C:
			e.timeouts++
			return fmt.Errorf("%w: resync", ErrTimeout)
		case t := <-e.tokens:
			if t.err != nil {
				return fmt.Errorf("%w: %v", errPortClosed, t.err)
			}
			if t.prompt {
				continue
			}
			line := t.line
			switch {
			case e.cont:
				e.dispatchIdle(line) // the PDU line of a +CMT/+CDS
			case strings.HasPrefix(line, "+CMEE:"):
				answered = true
			case answered && line == "OK":
				e.stale = false
				e.timeouts = 0
				return nil
			case isCallResult(line) || urcPrefix(line) != "":
				e.dispatchIdle(line)
			}
		}
	}
}
