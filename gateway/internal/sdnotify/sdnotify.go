// Package sdnotify tells the service manager about the daemon's state
// (sd_notify(3)) without libsystemd: one datagram to the unix socket named
// by $NOTIFY_SOCKET. systemd sets the variable for Type=notify services;
// podman passes its own proxy socket into a container started with
// --sdnotify=container (Quadlet: Notify=true). Without the variable every
// call does nothing.
package sdnotify

import (
	"errors"
	"net"
	"os"
	"time"
)

// The states the daemons report.
const (
	// Ready: start-up is complete (configuration, database, listeners and
	// keys). systemd then considers the start successful, and "podman
	// auto-update" keeps the new image.
	Ready = "READY=1"
	// Stopping: shutdown has begun.
	Stopping = "STOPPING=1"
)

// Notify sends state to the socket in $NOTIFY_SOCKET. It returns nil
// without doing anything when the variable is unset.
func Notify(state string) error {
	return send(os.Getenv("NOTIFY_SOCKET"), state)
}

// send writes state to socket: an absolute path, or "@name" for a socket
// in the abstract namespace (Linux; the Go runtime maps the leading "@").
func send(socket, state string) error {
	if socket == "" {
		return nil
	}
	if socket[0] != '/' && socket[0] != '@' {
		return errors.New("sdnotify: unsupported NOTIFY_SOCKET " + socket)
	}
	c, err := net.DialUnix("unixgram", nil, &net.UnixAddr{Name: socket, Net: "unixgram"})
	if err != nil {
		return err
	}
	defer c.Close()
	// A datagram socket never blocks for long, but a wedged receiver must
	// not hold up start-up or shutdown.
	_ = c.SetWriteDeadline(time.Now().Add(time.Second))
	_, err = c.Write([]byte(state))
	return err
}
