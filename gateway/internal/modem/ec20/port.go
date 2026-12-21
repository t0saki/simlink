package ec20

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

// ErrWouldBlock is returned by Port.TryWrite when the device cannot take the
// bytes right now.
var ErrWouldBlock = errors.New("ec20: write would block")

// Port is one serial interface of the module, already in raw mode.
type Port interface {
	io.ReadWriteCloser
	// TryWrite writes what the device takes without waiting. It returns
	// ErrWouldBlock when it takes nothing; a short count is possible.
	TryWrite(p []byte) (int, error)
	// Flush discards input not yet read and output not yet sent.
	Flush() error
	// SetReadDeadline makes a blocked Read return, so the reader can be
	// stopped before the port is closed.
	SetReadDeadline(t time.Time) error
}

// Ports opens the module's AT and PCM interfaces. It is called again after
// every loss, so an implementation should look the ports up afresh each time
// (USB numbering changes when the module re-enumerates).
type Ports interface {
	OpenAT(ctx context.Context) (Port, error)
	OpenPCM(ctx context.Context) (Port, error)
}

// USB identity and interface numbers of the EC20 (see docs/modem-notes.md).
const (
	usbVendor    = 0x2c7c
	usbProduct   = 0x0125
	ifaceAT      = 2
	ifacePCM     = 1
	defaultSysfs = "/sys"
)

// SerialPorts opens real serial devices: the given paths when set (the
// deployment uses stable udev-made nodes such as /dev/ec20/at), otherwise
// the ttyUSB device sysfs reports for the module's interface.
type SerialPorts struct {
	ATPath  string
	PCMPath string
	Sysfs   string // root of sysfs, "/sys" when empty; tests point it elsewhere
}

func (s SerialPorts) OpenAT(ctx context.Context) (Port, error) {
	return s.open(s.ATPath, ifaceAT)
}

func (s SerialPorts) OpenPCM(ctx context.Context) (Port, error) {
	return s.open(s.PCMPath, ifacePCM)
}

func (s SerialPorts) open(path string, iface int) (Port, error) {
	if path == "" {
		root := s.Sysfs
		if root == "" {
			root = defaultSysfs
		}
		found, err := FindPort(root, iface)
		if err != nil {
			return nil, err
		}
		path = found
	}
	return openSerial(path)
}

// FindPort returns /dev/<tty> for the given USB interface number of the
// first EC20 sysfs lists under root (normally "/sys"). Modules are ordered
// by USB path, so with several attached the AT and PCM ports come from the
// same one.
func FindPort(root string, iface int) (string, error) {
	devs, err := filepath.Glob(filepath.Join(root, "bus", "usb-serial", "devices", "ttyUSB*"))
	if err != nil {
		return "", err
	}
	type match struct{ usb, tty string }
	var found []match
	for _, dev := range devs {
		real, err := filepath.EvalSymlinks(dev)
		if err != nil {
			continue
		}
		ifaceDir := filepath.Dir(real) // .../1-1:1.2
		usbDir := filepath.Dir(ifaceDir)
		n, ok1 := readHex(filepath.Join(ifaceDir, "bInterfaceNumber"))
		v, ok2 := readHex(filepath.Join(usbDir, "idVendor"))
		p, ok3 := readHex(filepath.Join(usbDir, "idProduct"))
		if !ok1 || !ok2 || !ok3 || v != usbVendor || p != usbProduct || int(n) != iface {
			continue
		}
		found = append(found, match{usbDir, filepath.Base(dev)})
	}
	if len(found) == 0 {
		return "", fmt.Errorf("ec20: no USB %04x:%04x interface %02d under %s", usbVendor, usbProduct, iface, root)
	}
	sort.Slice(found, func(i, j int) bool { return found[i].usb < found[j].usb })
	return "/dev/" + found[0].tty, nil
}

func readHex(path string) (uint64, bool) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return 0, false
	}
	n, err := strconv.ParseUint(strings.TrimSpace(string(raw)), 16, 16)
	return n, err == nil
}
