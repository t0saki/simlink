package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// Defaults of the configuration file.
const (
	defaultConfigPath = "/etc/simlink-gateway/config.json"
	defaultDataDir    = "/var/lib/simlink-gateway"
	defaultATPath     = "/dev/ec20/at"
	defaultPCMPath    = "/dev/ec20/pcm"
	defaultLANListen  = "127.0.0.1:8080"
	defaultEdgeConns  = 2
)

// Environment variables that override secrets (and the values that usually
// travel with them), so the configuration file can stay world-readable and
// the secrets live in a 0600 environment file or a container secret.
const (
	envPhoneURL   = "SIMLINK_EDGE_PHONE_URL"
	envHomeURL    = "SIMLINK_EDGE_HOME_URL"
	envProxy      = "SIMLINK_EDGE_PROXY"
	envAPNsKey    = "SIMLINK_APNS_KEY_FILE"
	envAPNsKeyID  = "SIMLINK_APNS_KEY_ID"
	envAPNsTeamID = "SIMLINK_APNS_TEAM_ID"
)

// fileConfig is the JSON configuration file. See config.example.json in
// deploy/gateway and the README for the meaning of each field.
type fileConfig struct {
	DataDir         string `json:"data_dir"`
	AdminSocket     string `json:"admin_socket"`
	AdminSocketMode string `json:"admin_socket_mode"`

	Modem modemConfig `json:"modem"`
	Edge  edgeConfig  `json:"edge"`
	LAN   lanConfig   `json:"lan"`
	APNs  apnsConfig  `json:"apns"`

	SMSMaxChars    int  `json:"sms_max_chars"`
	BlockEmergency bool `json:"block_emergency"`

	LogLevel  string `json:"log_level"`
	LogFormat string `json:"log_format"`
}

type modemConfig struct {
	// Kind is "ec20" (the real module) or "sim" (development only).
	Kind    string `json:"kind"`
	ATPath  string `json:"at_path"`
	PCMPath string `json:"pcm_path"`
	// CallGap overrides the EC20 driver's pause between calls (a Go
	// duration such as "8s"); empty keeps the driver's default.
	CallGap string    `json:"call_gap"`
	Sim     simConfig `json:"sim"`
}

type simConfig struct {
	// Echo makes the simulated far end repeat the uplink one second later.
	Echo bool `json:"echo"`
	// TimeScale multiplies the scripted call delays (1 = real time).
	TimeScale float64 `json:"time_scale"`
	// Offline starts the simulated module without network.
	Offline bool `json:"offline"`
}

type edgeConfig struct {
	// PhoneURL is the root phones use, https://<host>/a/<phone-secret>; it
	// becomes the u of sealed pairing links.
	PhoneURL string `json:"phone_url"`
	// HomeURL is where home dials in, wss://<host>/a/<home-secret>/h.
	HomeURL string `json:"home_url"`
	// Conns is how many connections are kept free of calls (default 2).
	Conns int `json:"conns"`
	// Proxy is the optional fallback egress, http://host:port (CONNECT)
	// or socks5://host:port.
	Proxy string `json:"proxy"`
	// TLS selects the client: "chrome" (default, uTLS) or "standard".
	TLS string `json:"tls"`
}

type lanConfig struct {
	// Enabled turns on the plaintext /v1 listener (development, or a
	// phone on a trusted local network).
	Enabled bool `json:"enabled"`
	// Listen is HOST:PORT, default 127.0.0.1:8080.
	Listen string `json:"listen"`
	// PublicURL is the root put into plaintext pairing links, e.g.
	// http://192.168.1.20:8080; default http://<listen>.
	PublicURL string `json:"public_url"`
}

type apnsConfig struct {
	KeyFile  string `json:"key_file"`
	KeyID    string `json:"key_id"`
	TeamID   string `json:"team_id"`
	BundleID string `json:"bundle_id"`
	// Env forces "sandbox" or "production" for every device; empty uses
	// what each app reported.
	Env    string `json:"env"`
	DryRun bool   `json:"dry_run"`
}

// settings is the validated configuration of the daemon.
type settings struct {
	dataDir     string
	adminSocket string
	adminMode   fs.FileMode

	modemKind string // "ec20" or "sim"
	atPath    string
	pcmPath   string
	callGap   time.Duration
	sim       simConfig

	edge     bool
	phoneURL string
	homeURL  string
	conns    int
	proxy    string
	tlsStd   bool

	lan          bool
	lanListen    string
	lanPublicURL string
	lanAutoURL   bool // lanPublicURL derived from lanListen (port 0 resolved at start)

	apns     bool // pushes enabled (key configured, or dry run)
	apnsKey  string
	apnsKID  string
	apnsTeam string
	bundleID string
	apnsEnv  string
	dryRun   bool

	smsMaxChars    int
	blockEmergency bool

	logLevel  slog.Level
	logFormat string
}

// readConfig parses the file without validating it, for the management
// subcommands that only need the admin socket's path. Unknown fields are
// rejected so a typo does not silently fall back to a default.
func readConfig(path string) (*fileConfig, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var fc fileConfig
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&fc); err != nil {
		return nil, fmt.Errorf("config %s: %w", path, err)
	}
	if dec.More() {
		return nil, fmt.Errorf("config %s: trailing data after the JSON object", path)
	}
	return &fc, nil
}

// dataDir returns the data directory with its default.
func (fc *fileConfig) dataDir() string {
	if fc.DataDir == "" {
		return defaultDataDir
	}
	return fc.DataDir
}

// adminSocketPath returns the admin socket with its default.
func (fc *fileConfig) adminSocketPath() string {
	if fc.AdminSocket == "" {
		return filepath.Join(fc.dataDir(), "admin.sock")
	}
	return fc.AdminSocket
}

// applyEnv overrides secrets from the environment. getenv is os.Getenv
// outside tests.
func (fc *fileConfig) applyEnv(getenv func(string) string) {
	set := func(dst *string, name string) {
		if v := strings.TrimSpace(getenv(name)); v != "" {
			*dst = v
		}
	}
	set(&fc.Edge.PhoneURL, envPhoneURL)
	set(&fc.Edge.HomeURL, envHomeURL)
	set(&fc.Edge.Proxy, envProxy)
	set(&fc.APNs.KeyFile, envAPNsKey)
	set(&fc.APNs.KeyID, envAPNsKeyID)
	set(&fc.APNs.TeamID, envAPNsTeamID)
}

// validate checks everything the daemon needs and fills in defaults. Error
// messages never repeat a URL: phone and home URLs carry secrets.
func (fc *fileConfig) validate() (*settings, error) {
	s := &settings{
		dataDir:        fc.dataDir(),
		adminSocket:    fc.adminSocketPath(),
		adminMode:      0o600,
		smsMaxChars:    fc.SMSMaxChars,
		blockEmergency: fc.BlockEmergency,
	}
	if !filepath.IsAbs(s.dataDir) {
		return nil, errors.New("config: data_dir must be an absolute path")
	}
	if !filepath.IsAbs(s.adminSocket) {
		return nil, errors.New("config: admin_socket must be an absolute path")
	}
	if fc.AdminSocketMode != "" {
		m, err := strconv.ParseUint(fc.AdminSocketMode, 8, 32)
		if err != nil || m > 0o777 {
			return nil, fmt.Errorf("config: admin_socket_mode %q is not an octal mode", fc.AdminSocketMode)
		}
		if m&0o007 != 0 {
			return nil, errors.New("config: admin_socket_mode must not grant access to other users (the admin API can pair devices)")
		}
		s.adminMode = fs.FileMode(m)
	}
	if fc.SMSMaxChars < 0 {
		return nil, errors.New("config: sms_max_chars must not be negative")
	}

	if err := fc.validateModem(s); err != nil {
		return nil, err
	}
	if err := fc.validateEdge(s); err != nil {
		return nil, err
	}
	if err := fc.validateLAN(s); err != nil {
		return nil, err
	}
	if !s.edge && !s.lan {
		return nil, errors.New("config: nothing to serve phones on: configure edge (phone_url and home_url) or enable lan")
	}
	if err := fc.validateAPNs(s); err != nil {
		return nil, err
	}

	switch strings.ToLower(fc.LogLevel) {
	case "", "info":
		s.logLevel = slog.LevelInfo
	case "debug":
		s.logLevel = slog.LevelDebug
	case "warn":
		s.logLevel = slog.LevelWarn
	case "error":
		s.logLevel = slog.LevelError
	default:
		return nil, fmt.Errorf("config: log_level %q (debug, info, warn or error)", fc.LogLevel)
	}
	switch fc.LogFormat {
	case "", "text", "json":
		s.logFormat = fc.LogFormat
	default:
		return nil, fmt.Errorf("config: log_format %q (text or json)", fc.LogFormat)
	}
	return s, nil
}

func (fc *fileConfig) validateModem(s *settings) error {
	m := fc.Modem
	switch m.Kind {
	case "ec20":
		s.modemKind = "ec20"
		s.atPath, s.pcmPath = m.ATPath, m.PCMPath
		if s.atPath == "" {
			s.atPath = defaultATPath
		}
		if s.pcmPath == "" {
			s.pcmPath = defaultPCMPath
		}
		if m.CallGap != "" {
			d, err := time.ParseDuration(m.CallGap)
			if err != nil {
				return fmt.Errorf("config: modem.call_gap: %w", err)
			}
			if d == 0 {
				d = -1 // the driver reads 0 as "default"; an explicit 0 means none
			}
			s.callGap = d
		}
		if m.Sim != (simConfig{}) {
			return errors.New("config: modem.sim only applies to kind \"sim\"")
		}
	case "sim":
		s.modemKind = "sim"
		if m.ATPath != "" || m.PCMPath != "" || m.CallGap != "" {
			return errors.New("config: modem.at_path, pcm_path and call_gap only apply to kind \"ec20\"")
		}
		if m.Sim.TimeScale < 0 {
			return errors.New("config: modem.sim.time_scale must not be negative")
		}
		s.sim = m.Sim
	case "":
		return errors.New("config: modem.kind is required (\"ec20\" or \"sim\")")
	default:
		return fmt.Errorf("config: modem.kind %q (\"ec20\" or \"sim\")", m.Kind)
	}
	return nil
}

func (fc *fileConfig) validateEdge(s *settings) error {
	e := fc.Edge
	if e.PhoneURL == "" && e.HomeURL == "" {
		if e.Proxy != "" || e.Conns != 0 || e.TLS != "" {
			return errors.New("config: edge settings without edge.phone_url and edge.home_url")
		}
		return nil
	}
	if e.PhoneURL == "" || e.HomeURL == "" {
		return errors.New("config: edge needs both phone_url and home_url (or " + envPhoneURL + " and " + envHomeURL + ")")
	}
	pu, err := url.Parse(e.PhoneURL)
	if err != nil || (pu.Scheme != "https" && pu.Scheme != "http") || pu.Host == "" ||
		pu.RawQuery != "" || pu.Fragment != "" || pu.User != nil {
		return errors.New("config: edge.phone_url must be an http(s) URL without query, e.g. https://relay.example.com/a/<phone-secret>")
	}
	segs := strings.Split(strings.Trim(pu.Path, "/"), "/")
	if len(segs) != 2 || segs[0] != "a" || len(segs[1]) < 22 {
		return errors.New("config: edge.phone_url must end in /a/<phone-secret> (at least 128 random bits)")
	}
	hu, err := url.Parse(e.HomeURL)
	if err != nil || (hu.Scheme != "wss" && hu.Scheme != "ws") || hu.Host == "" || hu.RawQuery != "" || hu.User != nil {
		return errors.New("config: edge.home_url must be a wss:// URL, e.g. wss://relay.example.com/a/<home-secret>/h")
	}
	hsegs := strings.Split(strings.Trim(hu.Path, "/"), "/")
	if len(hsegs) != 3 || hsegs[0] != "a" || hsegs[2] != "h" || len(hsegs[1]) < 43 {
		return errors.New("config: edge.home_url must end in /a/<home-secret>/h (at least 256 random bits)")
	}
	if hsegs[1] == segs[1] {
		return errors.New("config: the phone and home secrets must differ")
	}
	if e.Conns < 0 || e.Conns > 8 {
		return errors.New("config: edge.conns must be between 1 and 8")
	}
	switch e.TLS {
	case "", "chrome":
	case "standard":
		s.tlsStd = true
	default:
		return fmt.Errorf("config: edge.tls %q (\"chrome\" or \"standard\")", e.TLS)
	}
	if e.Proxy != "" {
		px, err := url.Parse(e.Proxy)
		if err != nil || (px.Scheme != "http" && px.Scheme != "socks5" && px.Scheme != "socks5h") || px.Host == "" {
			return errors.New("config: edge.proxy must be http://host:port or socks5://host:port")
		}
	}
	s.edge = true
	s.phoneURL = strings.TrimSuffix(e.PhoneURL, "/")
	s.homeURL = e.HomeURL
	s.conns = e.Conns
	if s.conns == 0 {
		s.conns = defaultEdgeConns
	}
	s.proxy = e.Proxy
	return nil
}

func (fc *fileConfig) validateLAN(s *settings) error {
	l := fc.LAN
	if !l.Enabled {
		if l.Listen != "" || l.PublicURL != "" {
			return errors.New("config: lan.listen or lan.public_url set but lan.enabled is false")
		}
		return nil
	}
	s.lan = true
	s.lanListen = l.Listen
	if s.lanListen == "" {
		s.lanListen = defaultLANListen
	}
	host, port, err := net.SplitHostPort(s.lanListen)
	if err != nil {
		return errors.New("config: lan.listen must be HOST:PORT")
	}
	if _, err := strconv.ParseUint(port, 10, 16); err != nil {
		return errors.New("config: lan.listen has an invalid port")
	}
	s.lanPublicURL = strings.TrimSuffix(l.PublicURL, "/")
	if s.lanPublicURL == "" {
		if ip := net.ParseIP(host); host == "" || (ip != nil && ip.IsUnspecified()) {
			return errors.New("config: lan.public_url is required when lan.listen is a wildcard address")
		}
		s.lanPublicURL = "http://" + s.lanListen
		s.lanAutoURL = true
	}
	u, err := url.Parse(s.lanPublicURL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" || u.RawQuery != "" || u.Fragment != "" {
		return errors.New("config: lan.public_url must be an http(s) URL without query")
	}
	return nil
}

func (fc *fileConfig) validateAPNs(s *settings) error {
	a := fc.APNs
	s.bundleID = a.BundleID
	s.dryRun = a.DryRun
	switch a.Env {
	case "", "sandbox", "production":
		s.apnsEnv = a.Env
	default:
		return fmt.Errorf("config: apns.env %q (\"sandbox\" or \"production\")", a.Env)
	}
	if a.KeyFile == "" && !a.DryRun {
		if a.KeyID != "" || a.TeamID != "" {
			return errors.New("config: apns.key_id/team_id set without apns.key_file")
		}
		return nil // pushes off
	}
	if a.KeyFile != "" && (a.KeyID == "" || a.TeamID == "") {
		return errors.New("config: apns needs key_file, key_id and team_id together")
	}
	s.apns = true
	s.apnsKey, s.apnsKID, s.apnsTeam = a.KeyFile, a.KeyID, a.TeamID
	return nil
}

// loadSettings reads, overrides from the environment and validates.
func loadSettings(path string, getenv func(string) string) (*settings, error) {
	fc, err := readConfig(path)
	if err != nil {
		return nil, err
	}
	fc.applyEnv(getenv)
	return fc.validate()
}
