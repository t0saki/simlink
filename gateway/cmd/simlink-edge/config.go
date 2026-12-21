package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"os"
	"strconv"
	"strings"
	"time"

	"simlink/gateway/internal/edge"
)

// fileConfig is the JSON configuration file (see deploy/edge/README.md).
type fileConfig struct {
	// Listen is "tcp:HOST:PORT", "unix:/path.sock" or "HOST:PORT".
	Listen string `json:"listen"`
	// UnixMode (octal string, e.g. "0660") and UnixGroup apply to a unix
	// socket so the front proxy can connect.
	UnixMode  string `json:"unix_mode"`
	UnixGroup string `json:"unix_group"`
	// ProxyProtocol expects a PROXY protocol v1/v2 header on every
	// connection (nginx stream: proxy_protocol on).
	ProxyProtocol bool `json:"proxy_protocol"`

	// TLS is "autocert", "files" or "off".
	TLS           string `json:"tls"`
	Hostname      string `json:"hostname"`
	CertCache     string `json:"cert_cache"`
	ACMEEmail     string `json:"acme_email"`
	ACMEDirectory string `json:"acme_directory"`
	CertFile      string `json:"cert_file"`
	KeyFile       string `json:"key_file"`

	// The secrets as SHA-256 hex (simlink-edge hash).
	PhoneSecretSHA256 string `json:"phone_secret_sha256"`
	HomeSecretSHA256  string `json:"home_secret_sha256"`

	// Limits; zero means the default of docs/transport.md.
	RatePerMinute       int    `json:"rate_per_minute"`
	MaxStreamsPerSource int    `json:"max_streams_per_source"`
	MaxBody             int64  `json:"max_body"`
	UnaryTimeout        string `json:"unary_timeout"`
	MaxHomeConns        int    `json:"max_home_conns"`

	// LogLevel is debug, info (default), warn or error; LogFormat text
	// (default) or json.
	LogLevel  string `json:"log_level"`
	LogFormat string `json:"log_format"`
}

// settings is the validated configuration.
type settings struct {
	listen    edge.ListenOptions
	tls       string
	autocert  edge.AutocertOptions
	certFile  string
	keyFile   string
	edge      edge.Config
	logLevel  slog.Level
	logFormat string
}

func loadConfig(path string) (*settings, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var fc fileConfig
	dec := json.NewDecoder(strings.NewReader(string(b)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&fc); err != nil {
		return nil, fmt.Errorf("config %s: %w", path, err)
	}
	return fc.validate()
}

func (fc fileConfig) validate() (*settings, error) {
	s := &settings{
		listen: edge.ListenOptions{Address: fc.Listen, UnixGroup: fc.UnixGroup, ProxyProtocol: fc.ProxyProtocol},
		tls:    fc.TLS,
	}
	if fc.Listen == "" {
		return nil, errors.New("config: listen is required")
	}
	if fc.UnixMode != "" {
		m, err := strconv.ParseUint(fc.UnixMode, 8, 32)
		if err != nil || m > 0o777 {
			return nil, fmt.Errorf("config: unix_mode %q is not an octal mode", fc.UnixMode)
		}
		s.listen.UnixMode = fs.FileMode(m)
	}
	switch fc.TLS {
	case "autocert":
		if fc.Hostname == "" || fc.CertCache == "" {
			return nil, errors.New("config: tls=autocert needs hostname and cert_cache")
		}
		s.autocert = edge.AutocertOptions{Hostname: fc.Hostname, CacheDir: fc.CertCache, Email: fc.ACMEEmail, DirectoryURL: fc.ACMEDirectory}
	case "files":
		if fc.CertFile == "" || fc.KeyFile == "" {
			return nil, errors.New("config: tls=files needs cert_file and key_file")
		}
		s.certFile, s.keyFile = fc.CertFile, fc.KeyFile
	case "off":
	default:
		return nil, fmt.Errorf("config: tls must be autocert, files or off (got %q)", fc.TLS)
	}
	var err error
	if s.edge.PhoneSecret, err = edge.ParseSecretHash(fc.PhoneSecretSHA256); err != nil {
		return nil, fmt.Errorf("config: phone_secret_sha256: %w", err)
	}
	if s.edge.HomeSecret, err = edge.ParseSecretHash(fc.HomeSecretSHA256); err != nil {
		return nil, fmt.Errorf("config: home_secret_sha256: %w", err)
	}
	if s.edge.PhoneSecret == s.edge.HomeSecret {
		return nil, errors.New("config: phone and home secrets must differ")
	}
	s.edge.RatePerMinute = fc.RatePerMinute
	s.edge.MaxStreamsPerSource = fc.MaxStreamsPerSource
	s.edge.MaxBody = fc.MaxBody
	s.edge.MaxHomeConns = fc.MaxHomeConns
	if fc.UnaryTimeout != "" {
		if s.edge.UnaryTimeout, err = time.ParseDuration(fc.UnaryTimeout); err != nil {
			return nil, fmt.Errorf("config: unary_timeout: %w", err)
		}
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
		return nil, fmt.Errorf("config: log_level %q", fc.LogLevel)
	}
	switch fc.LogFormat {
	case "", "text", "json":
		s.logFormat = fc.LogFormat
	default:
		return nil, fmt.Errorf("config: log_format %q", fc.LogFormat)
	}
	return s, nil
}
