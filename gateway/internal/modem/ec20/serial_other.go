//go:build !linux && !darwin

package ec20

import (
	"errors"
	"runtime"
)

func openSerial(path string) (Port, error) {
	return nil, errors.New("ec20: serial ports are not supported on " + runtime.GOOS)
}
