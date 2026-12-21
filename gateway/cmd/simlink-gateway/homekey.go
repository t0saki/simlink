package main

import (
	"encoding/base64"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"strings"

	"simlink/gateway/internal/noise"
)

// homeKeyFile is home's Noise static private key inside the data directory.
// Its public half is the k of every sealed pairing link; losing the file
// means re-pairing every phone, so it is generated once and never rotated
// implicitly.
const homeKeyFile = "home_static.key"

// loadHomeKey reads the static key, generating it on first run. The file
// holds the 32-byte private key in standard base64 and is created 0600 with
// O_EXCL, so two starts racing cannot end up with different keys. The key
// itself is never logged.
func loadHomeKey(dataDir string, log *slog.Logger) (noise.KeyPair, error) {
	path := filepath.Join(dataDir, homeKeyFile)
	kp, err := readHomeKey(path, log)
	if err == nil || !errors.Is(err, fs.ErrNotExist) {
		return kp, err
	}
	kp, err = noise.GenerateKeyPair()
	if err != nil {
		return noise.KeyPair{}, err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if errors.Is(err, fs.ErrExist) {
		return readHomeKey(path, log) // another process won the race
	}
	if err != nil {
		return noise.KeyPair{}, fmt.Errorf("home key: %w", err)
	}
	_, werr := f.WriteString(base64.StdEncoding.EncodeToString(kp.Private[:]) + "\n")
	if werr == nil {
		werr = f.Sync()
	}
	if cerr := f.Close(); werr == nil {
		werr = cerr
	}
	if werr != nil {
		_ = os.Remove(path)
		return noise.KeyPair{}, fmt.Errorf("home key: %w", werr)
	}
	log.Info("generated home static key; back up the data directory, losing it means pairing every phone again",
		"file", path)
	return kp, nil
}

func readHomeKey(path string, log *slog.Logger) (noise.KeyPair, error) {
	fi, err := os.Stat(path)
	if err != nil {
		return noise.KeyPair{}, err
	}
	if fi.Mode().Perm()&0o077 != 0 {
		log.Warn("home static key is readable by other users; chmod 600 it", "file", path, "mode", fi.Mode().Perm().String())
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return noise.KeyPair{}, fmt.Errorf("home key: %w", err)
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(b)))
	if err != nil || len(raw) != 32 {
		return noise.KeyPair{}, fmt.Errorf("home key %s: not a base64 32-byte key", path)
	}
	kp, err := noise.NewKeyPair(raw)
	if err != nil {
		return noise.KeyPair{}, fmt.Errorf("home key %s: %w", path, err)
	}
	return kp, nil
}
