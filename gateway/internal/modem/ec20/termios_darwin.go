package ec20

import "golang.org/x/sys/unix"

// makeRaw puts the tty in raw mode at 115200 8N1. Darwin support exists for
// development with a USB serial adapter; the module itself runs on Linux.
func makeRaw(fd int) error {
	t, err := unix.IoctlGetTermios(fd, unix.TIOCGETA)
	if err != nil {
		return err
	}
	t.Iflag = 0
	t.Oflag = 0
	t.Lflag = 0
	t.Cflag = unix.CS8 | unix.CREAD | unix.CLOCAL
	t.Ispeed, t.Ospeed = 115200, 115200
	t.Cc[unix.VMIN] = 1
	t.Cc[unix.VTIME] = 0
	return unix.IoctlSetTermios(fd, unix.TIOCSETA, t)
}

// flush discards both directions (FREAD|FWRITE).
func flush(fd int) error { return unix.IoctlSetPointerInt(fd, unix.TIOCFLUSH, 3) }
