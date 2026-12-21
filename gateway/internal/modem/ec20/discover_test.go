package ec20

import (
	"os"
	"path/filepath"
	"testing"
)

// buildSysfs lays out the sysfs shape the option driver creates: each
// /sys/bus/usb-serial/devices/ttyUSBn links into the interface directory of
// its USB device.
func buildSysfs(t *testing.T, root string, usb, vendor, product string, ifaces map[string]string) {
	t.Helper()
	dev := filepath.Join(root, "devices", "pci0000:00", usb)
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(os.MkdirAll(dev, 0o755))
	must(os.WriteFile(filepath.Join(dev, "idVendor"), []byte(vendor+"\n"), 0o644))
	must(os.WriteFile(filepath.Join(dev, "idProduct"), []byte(product+"\n"), 0o644))
	links := filepath.Join(root, "bus", "usb-serial", "devices")
	must(os.MkdirAll(links, 0o755))
	for tty, num := range ifaces {
		ifaceDir := filepath.Join(dev, usb+":1."+num)
		port := filepath.Join(ifaceDir, tty)
		must(os.MkdirAll(port, 0o755))
		must(os.WriteFile(filepath.Join(ifaceDir, "bInterfaceNumber"), []byte("0"+num+"\n"), 0o644))
		must(os.Symlink(port, filepath.Join(links, tty)))
	}
}

func TestFindPort(t *testing.T) {
	root := t.TempDir()
	// Another vendor's adapter first, then the EC20 re-enumerated with
	// shifted ttyUSB numbers.
	buildSysfs(t, root, "1-1", "0403", "6001", map[string]string{"ttyUSB0": "0"})
	buildSysfs(t, root, "1-2", "2c7c", "0125", map[string]string{
		"ttyUSB4": "0", "ttyUSB5": "1", "ttyUSB6": "2", "ttyUSB7": "3",
	})
	at, err := FindPort(root, ifaceAT)
	if err != nil || at != "/dev/ttyUSB6" {
		t.Errorf("AT port = %q, %v", at, err)
	}
	pcm, err := FindPort(root, ifacePCM)
	if err != nil || pcm != "/dev/ttyUSB5" {
		t.Errorf("PCM port = %q, %v", pcm, err)
	}
	if _, err := FindPort(t.TempDir(), ifaceAT); err == nil {
		t.Error("found a port in an empty sysfs")
	}
}

func TestSerialPortsExplicitPathMissing(t *testing.T) {
	sp := SerialPorts{ATPath: filepath.Join(t.TempDir(), "nope")}
	if _, err := sp.OpenAT(t.Context()); err == nil {
		t.Error("opened a missing device")
	}
}
