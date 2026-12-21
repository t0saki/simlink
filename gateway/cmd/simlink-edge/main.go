// Command simlink-edge is the relay between phones and home
// (docs/transport.md sections 2 and 3). It forwards opaque bytes and holds
// no keys or data of its own beyond its TLS certificate.
//
// Usage:
//
//	simlink-edge [-config /etc/simlink-edge/config.json] [-check]
//	simlink-edge secret        print a new random secret and its SHA-256
//	simlink-edge hash          read a secret from stdin, print its SHA-256
//
// See deploy/edge/README.md for the configuration file and deployment.
package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"simlink/gateway/internal/edge"
	"simlink/gateway/internal/sdnotify"
)

// version is set at build time with -ldflags "-X main.version=…".
var version = "dev"

// HTTP/2 liveness: a connection on which nothing has been read for
// h2SendPingTimeout gets a PING, and is closed when the answer has not come
// within h2PingTimeout. A dead phone is noticed within 45 s, three of
// home's 15 s keepalives (docs/transport.md). Variables for the tests.
var (
	h2SendPingTimeout = 30 * time.Second
	h2PingTimeout     = 15 * time.Second
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:], os.Stdin, os.Stdout, os.Stderr, nil); err != nil {
		fmt.Fprintln(os.Stderr, "simlink-edge:", err)
		os.Exit(1)
	}
}

// run is main without the process: ready, if set, receives the listener's
// address once serving.
func run(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer, ready func(net.Addr)) error {
	if len(args) > 0 {
		switch args[0] {
		case "secret":
			return newSecret(stdout)
		case "hash":
			return hashSecret(stdin, stdout)
		case "version":
			fmt.Fprintln(stdout, "simlink-edge", version)
			return nil
		}
	}
	fl := flag.NewFlagSet("simlink-edge", flag.ContinueOnError)
	fl.SetOutput(stderr)
	path := fl.String("config", "/etc/simlink-edge/config.json", "configuration file")
	check := fl.Bool("check", false, "validate the configuration and exit")
	if err := fl.Parse(args); err != nil {
		return err
	}
	cfg, err := loadConfig(*path)
	if err != nil {
		return err
	}
	if *check {
		fmt.Fprintln(stdout, "configuration ok")
		return nil
	}
	return serve(ctx, cfg, stderr, ready)
}

// newSecret prints 32 random bytes as base64url (256 bits, enough for
// either secret) and the hash that goes into the edge configuration.
func newSecret(w io.Writer) error {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return err
	}
	s := base64.RawURLEncoding.EncodeToString(b)
	fmt.Fprintf(w, "secret: %s\nsha256: %s\n", s, edge.HashSecret(s))
	return nil
}

func hashSecret(r io.Reader, w io.Writer) error {
	line, err := bufio.NewReader(r).ReadString('\n')
	if err != nil && !errors.Is(err, io.EOF) {
		return err
	}
	s := strings.TrimSpace(line)
	if len(s) < 22 { // 128 bits in base64
		return errors.New("secret too short: use at least 128 random bits")
	}
	fmt.Fprintln(w, edge.HashSecret(s))
	return nil
}

func newLogger(cfg *settings, w io.Writer) *slog.Logger {
	opts := &slog.HandlerOptions{Level: cfg.logLevel}
	if cfg.logFormat == "json" {
		return slog.New(slog.NewJSONHandler(w, opts))
	}
	return slog.New(slog.NewTextHandler(w, opts))
}

func serve(ctx context.Context, cfg *settings, logw io.Writer, ready func(net.Addr)) error {
	log := newLogger(cfg, logw)
	ecfg := cfg.edge
	ecfg.Logger = log
	srv, err := edge.New(ecfg)
	if err != nil {
		return err
	}

	var tlsCfg *tls.Config
	switch cfg.tls {
	case "autocert":
		if tlsCfg, err = edge.AutocertTLS(cfg.autocert); err != nil {
			return err
		}
	case "files":
		if tlsCfg, err = edge.FileTLS(cfg.certFile, cfg.keyFile, log); err != nil {
			return err
		}
	case "off":
		if !edge.IsLoopback(cfg.listen.Address) {
			log.Warn("serving plain HTTP on a non-local address: only do this behind another TLS terminator",
				"listen", cfg.listen.Address)
		}
	}

	ln, err := edge.Listen(ctx, cfg.listen)
	if err != nil {
		return err
	}
	hs := &http.Server{
		Handler:           srv,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
		MaxHeaderBytes:    16 << 10,
		TLSConfig:         tlsCfg, // also enables HTTP/2 when "h2" is offered
		// IdleTimeout does not apply while an HTTP/2 connection has open
		// streams, and an event stream whose phone vanished (network change)
		// keeps accepting home's small keepalives for as long as the
		// kernel keeps retransmitting: ping a connection that has been
		// silent, and close it (ending its streams and freeing their
		// per-source slots) when the ping goes unanswered.
		HTTP2: &http.HTTP2Config{SendPingTimeout: h2SendPingTimeout, PingTimeout: h2PingTimeout},
		// TLS handshake failures from scanners are routine; keep them at
		// debug level.
		ErrorLog: slog.NewLogLogger(log.Handler(), slog.LevelDebug),
	}
	if tlsCfg != nil {
		ln = tls.NewListener(ln, tlsCfg)
	}
	log.Info("simlink-edge listening", "listen", cfg.listen.Address, "tls", cfg.tls, "proxy_protocol", cfg.listen.ProxyProtocol)
	if ready != nil {
		ready(ln.Addr())
	}

	errc := make(chan error, 1)
	go func() { errc <- hs.Serve(ln) }()
	// Started: configuration, certificates (or the ACME cache settings) and
	// the listener are in place. Certificate issuance and home's link come
	// later and are not waited for.
	if err := sdnotify.Notify(sdnotify.Ready); err != nil {
		log.Error("NOTIFY_SOCKET is set but writing READY failed: the service manager will stop this service at its start timeout", "err", err)
	}
	select {
	case err := <-errc:
		return err
	case <-ctx.Done():
	}
	_ = sdnotify.Notify(sdnotify.Stopping)
	log.Info("shutting down")
	sctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	// The relay first: it ends the WebSocket and streaming handlers that
	// http.Server.Shutdown would otherwise wait for (or not see at all).
	_ = srv.Shutdown(sctx)
	if err := hs.Shutdown(sctx); err != nil {
		hs.Close()
	}
	if err := <-errc; err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
