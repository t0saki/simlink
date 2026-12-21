//go:build linux || darwin

package ec20

import (
	"bytes"
	"errors"
	"io"
	"os"
	"testing"
	"time"
)

// The real port code against a pseudo-terminal: raw mode (no echo, no CR/LF
// translation), reads woken by a deadline, and non-blocking writes.
func TestSerialPortOnPTY(t *testing.T) {
	master, path := openPTY(t)
	defer master.Close()
	p, err := openSerial(path)
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()

	// Raw input: CR and LF arrive untouched, nothing is echoed back.
	if _, err := master.Write([]byte("OK\r\n\x00\xff")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 16)
	got := []byte{}
	deadline := time.Now().Add(2 * time.Second)
	for len(got) < 6 && time.Now().Before(deadline) {
		p.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
		n, err := p.Read(buf)
		got = append(got, buf[:n]...)
		if err != nil && !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Fatal(err)
		}
	}
	if !bytes.Equal(got, []byte("OK\r\n\x00\xff")) {
		t.Errorf("read %q", got)
	}

	// Raw output: "\n" is not turned into "\r\n".
	if _, err := p.Write([]byte("AT\n")); err != nil {
		t.Fatal(err)
	}
	master.SetReadDeadline(time.Now().Add(time.Second))
	n, _ := io.ReadAtLeast(master, buf, 3)
	if string(buf[:n]) != "AT\n" {
		t.Errorf("master read %q", buf[:n])
	}

	// A blocked read returns when the deadline is moved to now.
	p.SetReadDeadline(time.Time{})
	done := make(chan error, 1)
	go func() {
		_, err := p.Read(buf)
		done <- err
	}()
	time.Sleep(50 * time.Millisecond)
	p.SetReadDeadline(time.Now())
	select {
	case err := <-done:
		if !errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("woken read: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("read not woken by the deadline")
	}

	// Nobody drains the master: TryWrite must fill the buffer and then
	// refuse instead of blocking.
	frame := make([]byte, frameBytes)
	start := time.Now()
	sawBlock := false
	for i := 0; i < 10000 && time.Since(start) < 5*time.Second; i++ {
		n, err := p.TryWrite(frame)
		if errors.Is(err, ErrWouldBlock) || (err == nil && n < len(frame)) {
			sawBlock = true
			break
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	if !sawBlock {
		t.Error("TryWrite never reported a full buffer")
	}
	if err := p.Flush(); err != nil {
		t.Errorf("flush: %v", err)
	}
}
