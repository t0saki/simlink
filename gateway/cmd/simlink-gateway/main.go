// Command simlink-gateway is the home side of Simlink: it owns the
// cellular module, keeps the message database, serves the app's API
// (docs/api.md) through the edge relay (sealed, docs/transport.md) and
// optionally on the local network (plaintext), runs calls and sends push
// notifications.
//
// Usage:
//
//	simlink-gateway [run] [-config FILE] [-dev-admin] [-check]
//	simlink-gateway pair [-config FILE] [-socket PATH] [-lan] [-no-qr]
//	simlink-gateway devices [list] [-config FILE] [-socket PATH]
//	simlink-gateway devices revoke DEVICE_ID [-config FILE] [-socket PATH]
//	simlink-gateway status [-config FILE] [-socket PATH]
//	simlink-gateway version
//
// The management subcommands talk to the running daemon over its admin
// unix socket. See README.md for the configuration file.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
	"text/tabwriter"
	"time"
)

// version is set at build time with -ldflags "-X main.version=…".
var version = "dev"

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	env := environment{getenv: os.Getenv, stdin: os.Stdin, stdout: os.Stdout, stderr: os.Stderr}
	if err := run(ctx, os.Args[1:], env); err != nil {
		if !errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(os.Stderr, "simlink-gateway:", err)
		}
		os.Exit(1)
	}
}

// environment is the process surroundings run uses; tests replace it.
type environment struct {
	getenv func(string) string
	stdin  io.Reader
	stdout io.Writer
	stderr io.Writer
	ready  func(readyInfo) // daemon started (tests)
}

const usage = `usage:
  simlink-gateway [run] [-config FILE] [-dev-admin] [-check]
  simlink-gateway pair [-config FILE] [-socket PATH] [-lan] [-no-qr]
  simlink-gateway devices [list] [-config FILE] [-socket PATH]
  simlink-gateway devices revoke DEVICE_ID [-config FILE] [-socket PATH]
  simlink-gateway status [-config FILE] [-socket PATH]
  simlink-gateway version
`

func run(ctx context.Context, args []string, env environment) error {
	cmd := "run"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		cmd, args = args[0], args[1:]
	}
	switch cmd {
	case "run":
		return runDaemon(ctx, args, env)
	case "pair":
		return runPair(ctx, args, env)
	case "devices":
		return runDevices(ctx, args, env)
	case "status":
		return runStatus(ctx, args, env)
	case "version":
		fmt.Fprintln(env.stdout, "simlink-gateway", version)
		return nil
	case "help", "-h", "--help":
		fmt.Fprint(env.stdout, usage)
		return nil
	}
	fmt.Fprint(env.stderr, usage)
	return fmt.Errorf("unknown command %q", cmd)
}

// parseFlags parses flags that may come before or after positional
// arguments ("devices revoke ID -socket S" and "devices revoke -socket S
// ID" both work).
func parseFlags(fs *flag.FlagSet, args []string) ([]string, error) {
	var pos []string
	for {
		if err := fs.Parse(args); err != nil {
			return nil, err
		}
		args = fs.Args()
		if len(args) == 0 {
			return pos, nil
		}
		pos = append(pos, args[0])
		args = args[1:]
	}
}

func runDaemon(ctx context.Context, args []string, env environment) error {
	fs := flag.NewFlagSet("simlink-gateway run", flag.ContinueOnError)
	fs.SetOutput(env.stderr)
	path := fs.String("config", defaultConfigPath, "configuration file")
	devAdmin := fs.Bool("dev-admin", false, "also serve the simulated module's /admin controls on the LAN listener (modem.kind \"sim\" only)")
	check := fs.Bool("check", false, "validate the configuration and exit")
	pos, err := parseFlags(fs, args)
	if err != nil {
		return err
	}
	if len(pos) > 0 {
		return fmt.Errorf("unexpected argument %q", pos[0])
	}
	cfg, err := loadSettings(*path, env.getenv)
	if err != nil {
		return err
	}
	if *devAdmin && (cfg.modemKind != "sim" || !cfg.lan) {
		return errors.New("-dev-admin needs modem.kind \"sim\" and lan.enabled")
	}
	if *check {
		fmt.Fprintln(env.stdout, "configuration ok")
		return nil
	}
	return serve(ctx, cfg, daemonOptions{devAdmin: *devAdmin, logw: env.stderr, ready: env.ready})
}

// adminFlags are the flags shared by the management subcommands.
type adminFlags struct {
	config *string
	socket *string
}

func newAdminFlags(fs *flag.FlagSet) adminFlags {
	return adminFlags{
		config: fs.String("config", defaultConfigPath, "configuration file (for the admin socket path)"),
		socket: fs.String("socket", "", "admin socket (overrides the configuration)"),
	}
}

// client returns an HTTP client for the daemon's admin socket. Only the
// socket path is taken from the configuration: secrets and validation are
// the daemon's business, and the operator may not be able to read them.
func (f adminFlags) client() (*adminClient, error) {
	sock := *f.socket
	if sock == "" {
		fc, err := readConfig(*f.config)
		if err != nil {
			return nil, fmt.Errorf("%w (or pass -socket)", err)
		}
		sock = fc.adminSocketPath()
	}
	return newAdminClient(sock), nil
}

type adminClient struct {
	sock string
	http *http.Client
}

func newAdminClient(sock string) *adminClient {
	return &adminClient{sock: sock, http: &http.Client{
		Timeout: 15 * time.Second,
		Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", sock)
		}},
	}}
}

// do sends a request and decodes a JSON answer into out (if non-nil).
// Error bodies of the form {"error":{"message"}} become the error text.
func (c *adminClient) do(ctx context.Context, method, path string, out any) error {
	req, err := http.NewRequestWithContext(ctx, method, "http://simlink-gateway"+path, nil)
	if err != nil {
		return err
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return fmt.Errorf("cannot reach the gateway at %s (is it running, and may you use its socket?): %w", c.sock, err)
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode >= 300 {
		var e struct {
			Error struct{ Code, Message string } `json:"error"`
		}
		if json.Unmarshal(body, &e) == nil && e.Error.Message != "" {
			return fmt.Errorf("gateway: %s (%d %s)", e.Error.Message, resp.StatusCode, e.Error.Code)
		}
		return fmt.Errorf("gateway: HTTP %d", resp.StatusCode)
	}
	if out != nil && len(body) > 0 {
		return json.Unmarshal(body, out)
	}
	return nil
}

// runPair prints a pairing link and, if qrencode is installed, a QR code
// for the app to scan. The link goes to stdout only: it is a credential
// until it expires or is used.
func runPair(ctx context.Context, args []string, env environment) error {
	fs := flag.NewFlagSet("simlink-gateway pair", flag.ContinueOnError)
	fs.SetOutput(env.stderr)
	af := newAdminFlags(fs)
	lan := fs.Bool("lan", false, "plaintext link to the LAN listener instead of a sealed link through the edge")
	noQR := fs.Bool("no-qr", false, "do not print a QR code")
	pos, err := parseFlags(fs, args)
	if err != nil {
		return err
	}
	if len(pos) > 0 {
		return fmt.Errorf("unexpected argument %q", pos[0])
	}
	c, err := af.client()
	if err != nil {
		return err
	}
	path := "/admin/pair"
	if *lan {
		path += "?mode=lan"
	}
	var res struct {
		Link      string `json:"link"`
		ExpiresTS int64  `json:"expires_ts"`
		Mode      string `json:"mode"`
	}
	if err := c.do(ctx, http.MethodPost, path, &res); err != nil {
		return err
	}
	fmt.Fprintln(env.stdout, res.Link)
	if !*noQR {
		if qr, err := exec.LookPath("qrencode"); err == nil {
			// The link goes in on stdin, not as an argument, so it never
			// shows up in the process list.
			cmd := exec.CommandContext(ctx, qr, "-t", "ANSIUTF8", "-o", "-")
			cmd.Stdin = strings.NewReader(res.Link)
			cmd.Stdout, cmd.Stderr = env.stdout, env.stderr
			if err := cmd.Run(); err != nil {
				fmt.Fprintln(env.stderr, "qrencode failed:", err)
			}
		}
	}
	exp := time.UnixMilli(res.ExpiresTS).Local().Format("15:04:05")
	switch res.Mode {
	case "lan":
		fmt.Fprintf(env.stderr, "Plaintext pairing link for the LAN listener: single use, valid until %s.\n"+
			"Without end-to-end encryption: only use it on a trusted network.\n", exp)
	default:
		fmt.Fprintf(env.stderr, "Sealed pairing link through the edge: single use, valid until %s.\n", exp)
	}
	return nil
}

type deviceJSON struct {
	ID         string  `json:"id"`
	Name       string  `json:"name"`
	CreatedTS  int64   `json:"created_ts"`
	LastSeenTS int64   `json:"last_seen_ts"`
	Sealed     bool    `json:"sealed"`
	APNsToken  *string `json:"apns_token"`
	VoIPToken  *string `json:"voip_token"`
	PushEnv    string  `json:"push_env"`
	AppVersion string  `json:"app_version"`
}

func runDevices(ctx context.Context, args []string, env environment) error {
	sub := "list"
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		sub, args = args[0], args[1:]
	}
	fs := flag.NewFlagSet("simlink-gateway devices "+sub, flag.ContinueOnError)
	fs.SetOutput(env.stderr)
	af := newAdminFlags(fs)
	asJSON := fs.Bool("json", false, "print JSON")
	pos, err := parseFlags(fs, args)
	if err != nil {
		return err
	}
	c, err := af.client()
	if err != nil {
		return err
	}
	switch sub {
	case "list":
		if len(pos) > 0 {
			return fmt.Errorf("unexpected argument %q", pos[0])
		}
		var res struct {
			Devices []deviceJSON `json:"devices"`
		}
		if err := c.do(ctx, http.MethodGet, "/admin/devices", &res); err != nil {
			return err
		}
		if *asJSON {
			enc := json.NewEncoder(env.stdout)
			enc.SetIndent("", "  ")
			return enc.Encode(res)
		}
		if len(res.Devices) == 0 {
			fmt.Fprintln(env.stdout, "no paired devices")
			return nil
		}
		tw := tabwriter.NewWriter(env.stdout, 0, 4, 2, ' ', 0)
		fmt.Fprintln(tw, "ID\tNAME\tMODE\tPAIRED\tLAST SEEN\tPUSH\tAPP")
		for _, d := range res.Devices {
			mode := "plaintext"
			if d.Sealed {
				mode = "sealed"
			}
			var pushes []string
			if d.APNsToken != nil {
				pushes = append(pushes, "alert")
			}
			if d.VoIPToken != nil {
				pushes = append(pushes, "voip")
			}
			p := strings.Join(pushes, "+")
			if p == "" {
				p = "-"
			} else if d.PushEnv != "" {
				p += " (" + d.PushEnv + ")"
			}
			fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", d.ID, d.Name, mode, fmtTS(d.CreatedTS), fmtTS(d.LastSeenTS), p, d.AppVersion)
		}
		return tw.Flush()
	case "revoke":
		if len(pos) != 1 {
			return errors.New("usage: simlink-gateway devices revoke DEVICE_ID")
		}
		id := pos[0]
		if err := c.do(ctx, http.MethodDelete, "/admin/devices/"+url.PathEscape(id), nil); err != nil {
			return err
		}
		fmt.Fprintf(env.stdout, "device %s revoked\n", id)
		return nil
	}
	return fmt.Errorf("unknown devices command %q (list or revoke)", sub)
}

func fmtTS(ms int64) string {
	if ms == 0 {
		return "-"
	}
	return time.UnixMilli(ms).Local().Format("2006-01-02 15:04")
}

func runStatus(ctx context.Context, args []string, env environment) error {
	fs := flag.NewFlagSet("simlink-gateway status", flag.ContinueOnError)
	fs.SetOutput(env.stderr)
	af := newAdminFlags(fs)
	pos, err := parseFlags(fs, args)
	if err != nil {
		return err
	}
	if len(pos) > 0 {
		return fmt.Errorf("unexpected argument %q", pos[0])
	}
	c, err := af.client()
	if err != nil {
		return err
	}
	var res json.RawMessage
	if err := c.do(ctx, http.MethodGet, "/admin/status", &res); err != nil {
		return err
	}
	var pretty any
	if err := json.Unmarshal(res, &pretty); err != nil {
		return err
	}
	enc := json.NewEncoder(env.stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(pretty)
}
