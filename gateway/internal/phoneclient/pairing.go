package phoneclient

import (
	"encoding/base64"
	"errors"
	"fmt"
	"net/url"
	"strings"

	"simlink/gateway/internal/noise"
)

// PairingLink is simlink://pair?u=<base64url(root)>&c=<code>[&k=<base64url(home key)>]
// (docs/transport.md section 7). With k the gateway is reached in sealed
// mode through an edge; without it the root is a plaintext gateway.
type PairingLink struct {
	Root    string           // https://relay.example.com/a/<phone-secret>, or a LAN gateway
	Code    string           // one-time pairing code
	HomeKey *noise.PublicKey // nil: plaintext mode
}

// ParsePairingLink parses a pairing link. Base64 is accepted with or
// without padding, URL-safe or standard, as the app does.
func ParsePairingLink(s string) (PairingLink, error) {
	u, err := url.Parse(s)
	if err != nil || u.Scheme != "simlink" || u.Host != "pair" {
		return PairingLink{}, errors.New("phoneclient: not a simlink://pair link")
	}
	q := u.Query()
	rootRaw, err := decodeB64(q.Get("u"))
	if err != nil || len(rootRaw) == 0 {
		return PairingLink{}, errors.New("phoneclient: pairing link has no valid u")
	}
	root := string(rootRaw)
	ru, err := url.Parse(root)
	if err != nil || (ru.Scheme != "http" && ru.Scheme != "https") || ru.Host == "" {
		return PairingLink{}, errors.New("phoneclient: pairing link root is not an http(s) URL")
	}
	l := PairingLink{Root: strings.TrimSuffix(root, "/"), Code: q.Get("c")}
	if l.Code == "" {
		return PairingLink{}, errors.New("phoneclient: pairing link has no code")
	}
	if q.Has("k") {
		kb, err := decodeB64(q.Get("k"))
		if err != nil {
			return PairingLink{}, errors.New("phoneclient: pairing link k is not base64url")
		}
		k, err := noise.ParsePublicKey(kb)
		if err != nil {
			return PairingLink{}, fmt.Errorf("phoneclient: pairing link k: %w", err)
		}
		l.HomeKey = &k
	}
	return l, nil
}

// String formats the link (unpadded base64url).
func (l PairingLink) String() string {
	q := url.Values{}
	q.Set("u", base64.RawURLEncoding.EncodeToString([]byte(l.Root)))
	q.Set("c", l.Code)
	if l.HomeKey != nil {
		q.Set("k", base64.RawURLEncoding.EncodeToString(l.HomeKey[:]))
	}
	return "simlink://pair?" + q.Encode()
}

func decodeB64(s string) ([]byte, error) {
	s = strings.TrimRight(s, "=")
	s = strings.NewReplacer("+", "-", "/", "_").Replace(s)
	return base64.RawURLEncoding.DecodeString(s)
}
