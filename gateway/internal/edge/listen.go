package edge

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"net"
	"os"
	"os/user"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/acme"
	"golang.org/x/crypto/acme/autocert"
)

// ListenOptions describe where the edge listens.
type ListenOptions struct {
	// Address is "tcp:HOST:PORT", "unix:/path/to.sock", or a bare
	// "HOST:PORT" (TCP).
	Address string
	// UnixMode and UnixGroup set the socket's permissions so that a local
	// front proxy (nginx) can connect; zero/empty leave the defaults.
	UnixMode  fs.FileMode
	UnixGroup string
	// ProxyProtocol expects a PROXY protocol v1/v2 header on every
	// connection and takes the client address from it.
	ProxyProtocol bool
}

// Listen opens the listener described by o. A stale unix socket file left
// by a previous run is removed first; any other file at that path is an
// error.
func Listen(ctx context.Context, o ListenOptions) (net.Listener, error) {
	network, addr := "tcp", o.Address
	if rest, ok := strings.CutPrefix(o.Address, "unix:"); ok {
		network, addr = "unix", rest
	} else if rest, ok := strings.CutPrefix(o.Address, "tcp:"); ok {
		addr = rest
	}
	if addr == "" {
		return nil, errors.New("edge: empty listen address")
	}
	if network == "unix" {
		if fi, err := os.Lstat(addr); err == nil {
			if fi.Mode().Type() != fs.ModeSocket {
				return nil, fmt.Errorf("edge: %s exists and is not a socket", addr)
			}
			if err := os.Remove(addr); err != nil {
				return nil, fmt.Errorf("edge: removing stale socket: %w", err)
			}
		}
	}
	var lc net.ListenConfig
	ln, err := lc.Listen(ctx, network, addr)
	if err != nil {
		return nil, err
	}
	if network == "unix" {
		if err := setSocketPerms(addr, o.UnixMode, o.UnixGroup); err != nil {
			ln.Close()
			return nil, err
		}
	}
	if o.ProxyProtocol {
		ln = &ProxyListener{Listener: ln}
	}
	return ln, nil
}

func setSocketPerms(path string, mode fs.FileMode, group string) error {
	if group != "" {
		// A number is taken as the group id itself: a container image
		// has no group names to look up.
		gid, err := strconv.Atoi(group)
		if err != nil || gid < 0 {
			g, err := user.LookupGroup(group)
			if err != nil {
				return fmt.Errorf("edge: socket group: %w", err)
			}
			if gid, err = strconv.Atoi(g.Gid); err != nil {
				return fmt.Errorf("edge: socket group id %q: %w", g.Gid, err)
			}
		}
		if err := os.Chown(path, -1, gid); err != nil {
			return fmt.Errorf("edge: socket group: %w", err)
		}
	}
	if mode != 0 {
		if err := os.Chmod(path, mode); err != nil {
			return fmt.Errorf("edge: socket mode: %w", err)
		}
	}
	return nil
}

// IsLoopback reports whether a listen address only accepts local peers
// (loopback TCP or a unix socket), where serving without TLS is fine.
func IsLoopback(address string) bool {
	if strings.HasPrefix(address, "unix:") {
		return true
	}
	addr := strings.TrimPrefix(address, "tcp:")
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return false
	}
	if host == "localhost" {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// phoneALPN is what the edge offers: HTTP/2 for the phones' requests and
// event streams, HTTP/1.1 for WebSocket upgrades (home always, and phones
// for /c).
var phoneALPN = []string{"h2", "http/1.1"}

// AutocertOptions configure certificates from an ACME CA (Let's Encrypt by
// default) with the TLS-ALPN-01 challenge, which works through an SNI
// passthrough proxy because the challenge is answered inside the TLS
// handshake on port 443.
type AutocertOptions struct {
	Hostname     string // the one name certificates are issued for
	CacheDir     string // where keys and certificates are kept
	Email        string // optional ACME account contact
	DirectoryURL string // optional, e.g. a staging CA; default Let's Encrypt
}

// AutocertTLS returns a TLS config backed by autocert. Its HostPolicy only
// allows the configured hostname, so random SNI values cannot make the
// edge request certificates.
func AutocertTLS(o AutocertOptions) (*tls.Config, error) {
	if o.Hostname == "" || o.CacheDir == "" {
		return nil, errors.New("edge: autocert needs a hostname and a cache directory")
	}
	if err := os.MkdirAll(o.CacheDir, 0o700); err != nil {
		return nil, fmt.Errorf("edge: cert cache: %w", err)
	}
	m := &autocert.Manager{
		Prompt:     autocert.AcceptTOS,
		HostPolicy: autocert.HostWhitelist(o.Hostname),
		Cache:      autocert.DirCache(o.CacheDir),
		Email:      o.Email,
	}
	if o.DirectoryURL != "" {
		m.Client = &acme.Client{DirectoryURL: o.DirectoryURL}
	}
	cfg := m.TLSConfig()
	// Keep the order phones expect and make sure the ACME protocol stays
	// listed: without it TLS-ALPN-01 validation fails.
	cfg.NextProtos = append(append([]string(nil), phoneALPN...), acme.ALPNProto)
	cfg.MinVersion = tls.VersionTLS12
	return cfg, nil
}

// FileTLS returns a TLS config serving a certificate from PEM files. The
// files are re-read when they change (checked at most once a minute), so
// an external renewal needs no restart.
func FileTLS(certFile, keyFile string, log *slog.Logger) (*tls.Config, error) {
	r := &certReloader{certFile: certFile, keyFile: keyFile, log: log}
	if err := r.load(); err != nil {
		return nil, err
	}
	return &tls.Config{
		GetCertificate: r.get,
		NextProtos:     append([]string(nil), phoneALPN...),
		MinVersion:     tls.VersionTLS12,
	}, nil
}

type certReloader struct {
	certFile, keyFile string
	log               *slog.Logger

	mu      sync.Mutex
	cert    *tls.Certificate
	modTime time.Time
	checked time.Time
}

func (r *certReloader) load() error {
	cert, err := tls.LoadX509KeyPair(r.certFile, r.keyFile)
	if err != nil {
		return fmt.Errorf("edge: loading certificate: %w", err)
	}
	fi, err := os.Stat(r.certFile)
	if err != nil {
		return err
	}
	r.mu.Lock()
	r.cert, r.modTime = &cert, fi.ModTime()
	r.mu.Unlock()
	return nil
}

func (r *certReloader) get(*tls.ClientHelloInfo) (*tls.Certificate, error) {
	r.mu.Lock()
	cert := r.cert
	due := time.Since(r.checked) >= time.Minute
	if due {
		r.checked = time.Now()
	}
	mod := r.modTime
	r.mu.Unlock()
	if due {
		if fi, err := os.Stat(r.certFile); err == nil && !fi.ModTime().Equal(mod) {
			if err := r.load(); err != nil {
				if r.log != nil {
					r.log.Error("certificate reload failed; keeping the old one", "err", err)
				}
			} else {
				r.mu.Lock()
				cert = r.cert
				r.mu.Unlock()
				if r.log != nil {
					r.log.Info("certificate reloaded")
				}
			}
		}
	}
	return cert, nil
}
