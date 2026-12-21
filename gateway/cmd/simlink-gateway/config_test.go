package main

import (
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const (
	testPhoneURL = "https://relay.example.com/a/phone-secret-0123456789abcdef"
	testHomeURL  = "wss://relay.example.com/a/home-secret-0123456789abcdef0123456789abcdef01234/h"
)

func writeConfig(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "config.json")
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func noEnv(string) string { return "" }

func TestConfigValidation(t *testing.T) {
	edge := `"edge": {"phone_url": "` + testPhoneURL + `", "home_url": "` + testHomeURL + `"}`
	tests := []struct {
		name    string
		body    string
		env     map[string]string
		wantErr string
		check   func(t *testing.T, s *settings)
	}{
		{
			name: "ec20 with edge and defaults",
			body: `{"modem": {"kind": "ec20"}, ` + edge + `}`,
			check: func(t *testing.T, s *settings) {
				if s.modemKind != "ec20" || s.atPath != "/dev/ec20/at" || s.pcmPath != "/dev/ec20/pcm" {
					t.Errorf("modem: %+v", s)
				}
				if !s.edge || s.conns != 2 || s.phoneURL != testPhoneURL || s.homeURL != testHomeURL || s.tlsStd {
					t.Errorf("edge: %+v", s)
				}
				if s.lan || s.apns || s.dataDir != "/var/lib/simlink-gateway" ||
					s.adminSocket != "/var/lib/simlink-gateway/admin.sock" || s.adminMode != 0o600 {
					t.Errorf("defaults: %+v", s)
				}
				if s.logLevel != slog.LevelInfo || s.callGap != 0 {
					t.Errorf("defaults: %+v", s)
				}
			},
		},
		{
			name: "sim with lan, apns dry run and options",
			body: `{"data_dir": "/srv/sg", "admin_socket": "/run/sg/admin.sock", "admin_socket_mode": "0660",
				"modem": {"kind": "sim", "sim": {"echo": true, "time_scale": 0.1}},
				"lan": {"enabled": true}, "apns": {"dry_run": true, "bundle_id": "com.example.simlink"},
				"sms_max_chars": 500, "block_emergency": true, "log_level": "debug", "log_format": "json"}`,
			check: func(t *testing.T, s *settings) {
				if s.modemKind != "sim" || !s.sim.Echo || s.sim.TimeScale != 0.1 {
					t.Errorf("sim: %+v", s.sim)
				}
				if !s.lan || s.lanListen != "127.0.0.1:8080" || s.lanPublicURL != "http://127.0.0.1:8080" {
					t.Errorf("lan: %+v", s)
				}
				if !s.apns || !s.dryRun || s.bundleID != "com.example.simlink" || s.adminMode != 0o660 {
					t.Errorf("apns: %+v", s)
				}
				if s.smsMaxChars != 500 || !s.blockEmergency || s.logLevel != slog.LevelDebug || s.logFormat != "json" {
					t.Errorf("misc: %+v", s)
				}
			},
		},
		{
			name: "secrets from the environment",
			body: `{"modem": {"kind": "ec20", "call_gap": "0s"}, "edge": {"conns": 3, "tls": "standard"},
				"apns": {"bundle_id": "com.example.simlink"}}`,
			env: map[string]string{envPhoneURL: testPhoneURL, envHomeURL: testHomeURL,
				envProxy: "socks5://127.0.0.1:1080", envAPNsKey: "/etc/sg/AuthKey.p8",
				envAPNsKeyID: "KEY0000000", envAPNsTeamID: "TEAM000000"},
			check: func(t *testing.T, s *settings) {
				if !s.edge || s.conns != 3 || !s.tlsStd || s.proxy != "socks5://127.0.0.1:1080" {
					t.Errorf("edge: %+v", s)
				}
				if !s.apns || s.dryRun || s.apnsKey != "/etc/sg/AuthKey.p8" || s.apnsKID != "KEY0000000" {
					t.Errorf("apns: %+v", s)
				}
				if s.callGap != -1 {
					t.Errorf("call_gap 0s should disable the gap, got %v", s.callGap)
				}
			},
		},
		{
			name: "lan on a wildcard address with a public URL",
			body: `{"modem": {"kind": "sim"}, "lan": {"enabled": true, "listen": "0.0.0.0:8800", "public_url": "http://192.0.2.10:8800/"}}`,
			check: func(t *testing.T, s *settings) {
				if s.lanListen != "0.0.0.0:8800" || s.lanPublicURL != "http://192.0.2.10:8800" {
					t.Errorf("lan: %+v", s)
				}
			},
		},
		{name: "modem kind missing", body: `{"lan": {"enabled": true}}`, wantErr: "modem.kind is required"},
		{name: "modem kind unknown", body: `{"modem": {"kind": "usb"}, "lan": {"enabled": true}}`, wantErr: "modem.kind"},
		{name: "sim options with ec20", body: `{"modem": {"kind": "ec20", "sim": {"echo": true}}, ` + edge + `}`, wantErr: "modem.sim"},
		{name: "ports with sim", body: `{"modem": {"kind": "sim", "at_path": "/dev/x"}, "lan": {"enabled": true}}`, wantErr: "only apply"},
		{name: "nothing to serve", body: `{"modem": {"kind": "sim"}}`, wantErr: "nothing to serve"},
		{name: "half an edge", body: `{"modem": {"kind": "sim"}, "edge": {"phone_url": "` + testPhoneURL + `"}}`, wantErr: "both phone_url and home_url"},
		{name: "phone url without secret", body: `{"modem": {"kind": "sim"}, "edge": {"phone_url": "https://relay.example.com/", "home_url": "` + testHomeURL + `"}}`, wantErr: "/a/<phone-secret>"},
		{name: "short home secret", body: `{"modem": {"kind": "sim"}, "edge": {"phone_url": "` + testPhoneURL + `", "home_url": "wss://relay.example.com/a/short/h"}}`, wantErr: "256 random bits"},
		{name: "home url not websocket", body: `{"modem": {"kind": "sim"}, "edge": {"phone_url": "` + testPhoneURL + `", "home_url": "https://relay.example.com/a/home-secret-0123456789abcdef0123456789abcdef01234/h"}}`, wantErr: "wss://"},
		{name: "same secret twice", body: `{"modem": {"kind": "sim"}, "edge": {"phone_url": "https://relay.example.com/a/home-secret-0123456789abcdef0123456789abcdef01234", "home_url": "` + testHomeURL + `"}}`, wantErr: "must differ"},
		{name: "bad proxy", body: `{"modem": {"kind": "sim"}, "edge": {"phone_url": "` + testPhoneURL + `", "home_url": "` + testHomeURL + `", "proxy": "ftp://x"}}`, wantErr: "edge.proxy"},
		{name: "edge settings without urls", body: `{"modem": {"kind": "sim"}, "edge": {"conns": 2}, "lan": {"enabled": true}}`, wantErr: "without edge.phone_url"},
		{name: "lan settings while off", body: `{"modem": {"kind": "sim"}, "lan": {"listen": "127.0.0.1:1"}}`, wantErr: "lan.enabled is false"},
		{name: "lan wildcard without public url", body: `{"modem": {"kind": "sim"}, "lan": {"enabled": true, "listen": ":8080"}}`, wantErr: "public_url is required"},
		{name: "apns key without ids", body: `{"modem": {"kind": "sim"}, "lan": {"enabled": true}, "apns": {"key_file": "/x.p8"}}`, wantErr: "together"},
		{name: "apns env", body: `{"modem": {"kind": "sim"}, "lan": {"enabled": true}, "apns": {"env": "prod"}}`, wantErr: "apns.env"},
		{name: "socket open to others", body: `{"modem": {"kind": "sim"}, "lan": {"enabled": true}, "admin_socket_mode": "0666"}`, wantErr: "other users"},
		{name: "relative data dir", body: `{"data_dir": "data", "modem": {"kind": "sim"}, "lan": {"enabled": true}}`, wantErr: "absolute"},
		{name: "log level", body: `{"modem": {"kind": "sim"}, "lan": {"enabled": true}, "log_level": "loud"}`, wantErr: "log_level"},
		{name: "unknown field", body: `{"modem": {"kind": "sim"}, "lan": {"enabled": true}, "lan_port": 1}`, wantErr: "unknown field"},
		{name: "trailing data", body: `{"modem": {"kind": "sim"}, "lan": {"enabled": true}} {}`, wantErr: "trailing"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			getenv := noEnv
			if tt.env != nil {
				getenv = func(k string) string { return tt.env[k] }
			}
			s, err := loadSettings(writeConfig(t, tt.body), getenv)
			if tt.wantErr != "" {
				if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
					t.Fatalf("err = %v, want it to mention %q", err, tt.wantErr)
				}
				// Errors never repeat a secret-bearing URL.
				if strings.Contains(err.Error(), "secret-0123") {
					t.Fatalf("error leaks a secret: %v", err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			tt.check(t, s)
		})
	}
}

func TestExampleConfigIsValid(t *testing.T) {
	p := filepath.Join("..", "..", "deploy", "gateway", "config.example.json")
	s, err := loadSettings(p, func(k string) string {
		return map[string]string{envPhoneURL: testPhoneURL, envHomeURL: testHomeURL,
			envAPNsKeyID: "ABCDE12345", envAPNsTeamID: "ABCDE12345"}[k]
	})
	if err != nil {
		t.Fatal(err)
	}
	if s.modemKind != "ec20" || !s.edge || s.lan || !s.apns || s.adminMode != 0o660 {
		t.Fatalf("example: %+v", s)
	}
}
