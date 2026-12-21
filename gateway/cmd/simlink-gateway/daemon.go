package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"time"

	"simlink/gateway/internal/calls"
	"simlink/gateway/internal/core"
	"simlink/gateway/internal/httpapi"
	"simlink/gateway/internal/link"
	"simlink/gateway/internal/modem"
	"simlink/gateway/internal/modem/ec20"
	"simlink/gateway/internal/modem/sim"
	"simlink/gateway/internal/noise"
	"simlink/gateway/internal/push"
	"simlink/gateway/internal/sdnotify"
	"simlink/gateway/internal/sealed"
	"simlink/gateway/internal/store"
)

// devAdminPairPerMinute replaces core's pairing limit (5 per source per
// minute) under -dev-admin.
const devAdminPairPerMinute = 600

// daemonOptions are the run subcommand's flags and test hooks.
type daemonOptions struct {
	devAdmin bool
	logw     io.Writer
	// ready, if set, is called once everything is listening.
	ready func(readyInfo)
}

// readyInfo tells tests where the daemon is listening.
type readyInfo struct {
	AdminSocket string
	LANAddr     string // "" when the LAN listener is off
}

// gateway holds the running components the admin API reports on.
type gateway struct {
	cfg     *settings
	log     *slog.Logger
	homeKey noise.KeyPair
	mdm     modem.Modem
	sim     *sim.Sim // nil unless modem.kind is "sim"
	svc     *core.Service
	calls   *calls.Manager
	sealed  *sealed.Server
	link    *link.Link // nil without an edge
	pushes  *deliveryLog
	apns    string // "off", "dry-run" or "on"
	lanAddr string
}

func newLogger(cfg *settings, w io.Writer) *slog.Logger {
	opts := &slog.HandlerOptions{Level: cfg.logLevel}
	if cfg.logFormat == "json" {
		return slog.New(slog.NewJSONHandler(w, opts))
	}
	return slog.New(slog.NewTextHandler(w, opts))
}

// serve runs the gateway until ctx ends, then shuts it down in dependency
// order: first nothing new comes in (listeners, edge link), then the call
// manager hangs up an active call and closes its records, then core stops,
// queued pushes are flushed, and finally the module and the database are
// closed.
func serve(ctx context.Context, cfg *settings, opts daemonOptions) (err error) {
	if opts.logw == nil {
		opts.logw = os.Stderr
	}
	log := newLogger(cfg, opts.logw)
	if opts.devAdmin {
		if cfg.modemKind != "sim" {
			return errors.New("--dev-admin is only allowed with the simulated modem (modem.kind \"sim\")")
		}
		if !cfg.lan {
			return errors.New("--dev-admin needs the LAN listener (lan.enabled)")
		}
	}
	if err := os.MkdirAll(cfg.dataDir, 0o700); err != nil {
		return fmt.Errorf("data directory: %w", err)
	}
	g := &gateway{cfg: cfg, log: log, apns: "off"}
	if g.homeKey, err = loadHomeKey(cfg.dataDir, log); err != nil {
		return err
	}

	st, err := store.Open(ctx, filepath.Join(cfg.dataDir, "simlink.db"))
	if err != nil {
		return fmt.Errorf("database: %w", err)
	}
	defer func() {
		if cerr := st.Close(); cerr != nil && err == nil {
			err = fmt.Errorf("closing database: %w", cerr)
		}
	}()

	// Listeners before anything starts, so a port or socket in use fails
	// the start cleanly.
	adminLn, err := listenAdmin(cfg.adminSocket, cfg.adminMode)
	if err != nil {
		return err
	}
	defer adminLn.Close()
	var lanLn net.Listener
	if cfg.lan {
		if lanLn, err = net.Listen("tcp", cfg.lanListen); err != nil {
			return fmt.Errorf("lan listener: %w", err)
		}
		defer lanLn.Close()
		g.lanAddr = lanLn.Addr().String()
		if cfg.lanAutoURL {
			cfg.lanPublicURL = "http://" + g.lanAddr // resolves port 0
		}
	}

	switch cfg.modemKind {
	case "sim":
		g.sim = sim.New(sim.Options{Logger: log, TimeScale: cfg.sim.TimeScale, Echo: cfg.sim.Echo, Offline: cfg.sim.Offline})
		g.mdm = g.sim
		log.Warn("using the SIMULATED modem: development only, nothing reaches a real network")
	default:
		g.mdm = ec20.New(ec20.Config{ATPath: cfg.atPath, PCMPath: cfg.pcmPath, CallGap: cfg.callGap, Logger: log})
	}
	defer func() {
		if cerr := g.mdm.Close(); cerr != nil {
			log.Warn("closing the modem", "err", cerr)
		}
	}()

	coreCfg := core.Config{SMSMaxChars: cfg.smsMaxChars, BlockEmergency: cfg.blockEmergency, Version: version}
	if opts.devAdmin {
		// -dev-admin hands out pairing codes to anyone on the LAN listener
		// (GET/POST /admin/pair), so limiting pairing attempts protects
		// nothing there; it only breaks simulator, UI and interop runs that
		// pair a fresh device per test, which the Python mock never limits.
		coreCfg.PairPerMinute = devAdminPairPerMinute
	}
	g.svc, err = core.New(ctx, core.Deps{Store: st, Modem: g.mdm, Logger: log}, coreCfg)
	if err != nil {
		return fmt.Errorf("core: %w", err)
	}
	coreStarted := false
	defer func() {
		if !coreStarted {
			g.svc.Close()
		}
	}()

	sender, err := g.setupPush()
	if err != nil {
		return err
	}
	if sender != nil {
		defer func() {
			cctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if err := sender.Close(cctx); err != nil {
				log.Warn("push: queue not drained at shutdown", "err", err)
			}
		}()
	}

	g.calls = calls.New(g.svc, g.mdm, calls.Config{Logger: log})
	api := httpapi.New(g.svc, httpapi.Options{Calls: g.calls, Logger: log})
	g.sealed, err = sealed.New(sealed.Config{Static: g.homeKey, Handler: api, Devices: g.svc, Calls: g.calls, Logger: log})
	if err != nil {
		return err
	}
	// Core has one unpair hook; an unpaired device loses its sealed
	// sessions and streams and its call channels at once.
	dropKey := g.sealed.UnpairHook()
	g.svc.SetUnpairHook(func(deviceID string, staticKey []byte) {
		dropKey(deviceID, staticKey)
		g.calls.DropDevice(deviceID)
	})

	if cfg.edge {
		lc := link.Config{URL: cfg.homeURL, Conns: cfg.conns, Proxy: cfg.proxy,
			Unary: g.sealed, Events: g.sealed, Call: g.sealed, Logger: log}
		if cfg.tlsStd {
			lc.TLS = link.TLSStandard
		}
		if g.link, err = link.New(lc); err != nil {
			return err
		}
	}

	adminSrv := &http.Server{Handler: g.adminHandler(), ReadHeaderTimeout: 10 * time.Second,
		ErrorLog: slog.NewLogLogger(log.Handler(), slog.LevelDebug)}
	var lanSrv *http.Server
	if cfg.lan {
		lanSrv = &http.Server{Handler: g.lanHandler(api, opts.devAdmin), ReadHeaderTimeout: 10 * time.Second,
			IdleTimeout: 2 * time.Minute, MaxHeaderBytes: 16 << 10,
			ErrorLog: slog.NewLogLogger(log.Handler(), slog.LevelDebug)}
	}

	// Start. Each layer gets its own context so shutdown can stop them in
	// order rather than all at once.
	coreCtx, stopCore := context.WithCancel(context.Background())
	defer stopCore()
	callsCtx, stopCalls := context.WithCancel(context.Background())
	defer stopCalls()
	linkCtx, stopLink := context.WithCancel(context.Background())
	defer stopLink()

	coreDone := make(chan struct{})
	coreStarted = true
	go func() {
		defer close(coreDone)
		_ = g.svc.Run(coreCtx)
	}()
	callsDone := make(chan struct{})
	go func() {
		defer close(callsDone)
		_ = g.calls.Run(callsCtx)
	}()
	linkDone := make(chan struct{})
	go func() {
		defer close(linkDone)
		if g.link != nil {
			_ = g.link.Run(linkCtx)
		}
	}()
	fatal := make(chan error, 2)
	go func() {
		if err := adminSrv.Serve(adminLn); err != nil && !errors.Is(err, http.ErrServerClosed) && ctx.Err() == nil {
			fatal <- fmt.Errorf("admin socket: %w", err)
		}
	}()
	if lanSrv != nil {
		go func() {
			if err := lanSrv.Serve(lanLn); err != nil && !errors.Is(err, http.ErrServerClosed) && ctx.Err() == nil {
				fatal <- fmt.Errorf("lan listener: %w", err)
			}
		}()
	}

	attrs := []any{"version", version, "modem", cfg.modemKind, "admin_socket", cfg.adminSocket, "apns", g.apns}
	if cfg.edge {
		attrs = append(attrs, "edge", hostOf(cfg.homeURL), "edge_conns", cfg.conns, "edge_proxy", cfg.proxy != "")
	}
	if cfg.lan {
		attrs = append(attrs, "lan", g.lanAddr, "dev_admin", opts.devAdmin)
		if host, _, err := net.SplitHostPort(g.lanAddr); err == nil && !net.ParseIP(host).IsLoopback() {
			log.Warn("the plaintext LAN listener is reachable from other machines: only use it on a trusted network")
		}
	}
	log.Info("simlink-gateway running", attrs...)
	if opts.ready != nil {
		opts.ready(readyInfo{AdminSocket: cfg.adminSocket, LANAddr: g.lanAddr})
	}
	// Started: configuration, database, home key, APNs key and listeners
	// are in place. The module and the edge link are not waited for: both
	// may legitimately be absent and come later.
	if err := sdnotify.Notify(sdnotify.Ready); err != nil {
		log.Error("NOTIFY_SOCKET is set but writing READY failed: the service manager will stop this service at its start timeout", "err", err)
	}

	var runErr error
	select {
	case <-ctx.Done():
		log.Info("shutting down")
	case runErr = <-fatal:
		log.Error("shutting down after a fatal error", "err", runErr)
	}
	_ = sdnotify.Notify(sdnotify.Stopping)

	// 1. Nothing new: no admin requests, no new LAN connections, no edge.
	_ = adminSrv.Close()
	if lanLn != nil {
		_ = lanLn.Close()
	}
	stopLink()
	waitFor(linkDone, 10*time.Second, log, "edge link")
	// 2. Calls: an active call is hung up and its record closed while
	// core (and the module's events) are still running.
	stopCalls()
	waitFor(callsDone, 20*time.Second, log, "call manager")
	// 3. Core: the hub closes, which ends plaintext event streams.
	stopCore()
	waitFor(coreDone, 10*time.Second, log, "core")
	if lanSrv != nil {
		sctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		if err := lanSrv.Shutdown(sctx); err != nil {
			_ = lanSrv.Close()
		}
		cancel()
	}
	// 4. Deferred: push queue, modem, database.
	log.Info("stopped")
	return runErr
}

func waitFor(done <-chan struct{}, d time.Duration, log *slog.Logger, what string) {
	select {
	case <-done:
	case <-time.After(d):
		log.Warn("shutdown: gave up waiting", "component", what)
	}
}

// hostOf returns only the host of a URL: edge URLs carry secrets in their
// path, so logs never get more than this.
func hostOf(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return "?"
	}
	return u.Host
}

// setupPush creates the APNs client and sender when configured and
// installs the notifier. It returns nil when pushes are off.
func (g *gateway) setupPush() (*push.Sender, error) {
	cfg := g.cfg
	if !cfg.apns {
		g.log.Info("APNs not configured: no push notifications (set apns.key_file, key_id and team_id, or apns.dry_run)")
		return nil, nil
	}
	var key []byte
	if cfg.apnsKey != "" {
		var err error
		if key, err = os.ReadFile(cfg.apnsKey); err != nil {
			return nil, fmt.Errorf("apns key: %w", err)
		}
	}
	client, err := push.NewClient(push.ClientConfig{KeyP8: key, KeyID: cfg.apnsKID, TeamID: cfg.apnsTeam,
		DryRun: cfg.dryRun, Logger: g.log})
	if err != nil {
		return nil, err
	}
	g.pushes = newDeliveryLog(200)
	sender, err := push.NewSender(push.SenderConfig{
		Client: client, Tokens: pushCallbacks{g.svc}, Claims: pushCallbacks{g.svc}, Logger: g.log,
		DefaultBundleID: cfg.bundleID, EnvOverride: push.Environment(cfg.apnsEnv), OnDelivery: g.pushes.add,
	})
	if err != nil {
		client.Close()
		return nil, err
	}
	g.svc.SetNotifier(&notifier{sender: sender, log: g.log})
	g.apns = "on"
	if cfg.dryRun {
		g.apns = "dry-run"
		g.log.Warn("APNs dry run: pushes are built and logged, nothing is sent")
	}
	return sender, nil
}

// listenAdmin opens the admin unix socket. A leftover socket file from a
// crashed run is removed, but one that still answers means another gateway
// is running with the same configuration.
func listenAdmin(path string, mode os.FileMode) (net.Listener, error) {
	if fi, err := os.Lstat(path); err == nil {
		if fi.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("admin socket %s exists and is not a socket", path)
		}
		if c, err := net.DialTimeout("unix", path, time.Second); err == nil {
			c.Close()
			return nil, fmt.Errorf("admin socket %s is in use: is another gateway running?", path)
		}
		if err := os.Remove(path); err != nil {
			return nil, fmt.Errorf("admin socket: %w", err)
		}
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o750); err != nil {
		return nil, fmt.Errorf("admin socket directory: %w", err)
	}
	ln, err := net.Listen("unix", path)
	if err != nil {
		return nil, fmt.Errorf("admin socket: %w", err)
	}
	if err := os.Chmod(path, mode); err != nil {
		ln.Close()
		return nil, fmt.Errorf("admin socket: %w", err)
	}
	return ln, nil
}
