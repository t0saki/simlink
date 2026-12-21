//go:build linux || darwin

package ec20

import (
	"errors"
	"fmt"
	"os"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// serialPort is a raw-mode tty driven through the runtime poller, so reads
// can be woken by a deadline and Close is safe while a read is blocked.
type serialPort struct {
	f  *os.File
	rc syscall.RawConn
}

// writeTimeout bounds a blocking Write (AT commands); a device that takes
// longer is as good as gone.
const writeTimeout = 5 * time.Second

func openSerial(path string) (Port, error) {
	fd, err := unix.Open(path, unix.O_RDWR|unix.O_NOCTTY|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("ec20: open %s: %w", path, err)
	}
	if err := makeRaw(fd); err != nil {
		unix.Close(fd)
		return nil, fmt.Errorf("ec20: configure %s: %w", path, err)
	}
	// Keep other processes (ModemManager, a stray terminal) off the port
	// while we own it. Best effort: root can still open it.
	_ = unix.IoctlSetInt(fd, unix.TIOCEXCL, 0)
	f := os.NewFile(uintptr(fd), path)
	if err := f.SetReadDeadline(time.Time{}); err != nil {
		// Not registered with the poller: reads on a non-blocking fd would
		// fail with EAGAIN instead of waiting.
		f.Close()
		return nil, fmt.Errorf("ec20: %s cannot be polled: %w", path, err)
	}
	rc, err := f.SyscallConn()
	if err != nil {
		f.Close()
		return nil, err
	}
	return &serialPort{f: f, rc: rc}, nil
}

func (p *serialPort) Read(b []byte) (int, error) { return p.f.Read(b) }

func (p *serialPort) Write(b []byte) (int, error) {
	if err := p.f.SetWriteDeadline(time.Now().Add(writeTimeout)); err != nil {
		return 0, err
	}
	return p.f.Write(b)
}

func (p *serialPort) TryWrite(b []byte) (int, error) {
	var n int
	var werr error
	err := p.rc.Write(func(fd uintptr) bool {
		n, werr = unix.Write(int(fd), b)
		return true // never wait for writability: the caller paces itself
	})
	if err != nil {
		return 0, err
	}
	if errors.Is(werr, unix.EAGAIN) {
		return 0, ErrWouldBlock
	}
	if n < 0 {
		n = 0
	}
	return n, werr
}

func (p *serialPort) Flush() error {
	var ferr error
	if err := p.rc.Control(func(fd uintptr) { ferr = flush(int(fd)) }); err != nil {
		return err
	}
	return ferr
}

func (p *serialPort) SetReadDeadline(t time.Time) error { return p.f.SetReadDeadline(t) }

func (p *serialPort) Close() error { return p.f.Close() }
