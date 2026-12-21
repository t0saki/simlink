package link

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"net"

	utls "github.com/refraction-networking/utls"
)

// chromeHello is the uTLS preset the home connections imitate.
//
// HelloChrome_Auto is uTLS's alias for its newest Chrome fingerprint; in
// the pinned uTLS v1.8.2 it is HelloChrome_133 (GREASE, X25519MLKEM768
// key share, shuffled extensions, ECH GREASE, Brotli certificate
// compression). Using the alias means a uTLS upgrade moves the fingerprint
// forward with Chrome without touching this code.
//
// Two changes are made to the spec, matching what Chrome itself sends on a
// connection it opens for a WebSocket handshake (docs/transport.md section
// 3: "ALPN only http/1.1, as browsers do for WebSocket"):
//
//   - ALPN lists only "http/1.1" (the preset offers "h2", "http/1.1"; an
//     h2 answer would break the HTTP/1.1 Upgrade the WebSocket needs);
//   - the ALPS (application_settings) extension is dropped: it carries
//     HTTP/2 settings and Chrome only sends it when it offers h2.
var chromeHello = utls.HelloChrome_Auto

// chromeSpec returns the ClientHello spec described above.
func chromeSpec() (utls.ClientHelloSpec, error) {
	spec, err := utls.UTLSIdToSpec(chromeHello)
	if err != nil {
		return spec, err
	}
	exts := spec.Extensions[:0]
	for _, ext := range spec.Extensions {
		switch e := ext.(type) {
		case *utls.ALPNExtension:
			e.AlpnProtocols = []string{"http/1.1"}
		case *utls.ApplicationSettingsExtension, *utls.ApplicationSettingsExtensionNew:
			continue
		}
		exts = append(exts, ext)
	}
	spec.Extensions = exts
	return spec, nil
}

// chromeHandshake runs a uTLS client handshake on raw with SNI = host and
// normal certificate verification (system roots unless roots is set).
func chromeHandshake(ctx context.Context, raw net.Conn, host string, roots *x509.CertPool, insecure bool) (net.Conn, error) {
	spec, err := chromeSpec()
	if err != nil {
		return nil, fmt.Errorf("link: uTLS spec: %w", err)
	}
	uc := utls.UClient(raw, &utls.Config{
		ServerName:         host,
		RootCAs:            roots,
		InsecureSkipVerify: insecure,
		NextProtos:         []string{"http/1.1"},
	}, utls.HelloCustom)
	if err := uc.ApplyPreset(&spec); err != nil {
		return nil, fmt.Errorf("link: uTLS preset: %w", err)
	}
	if err := uc.HandshakeContext(ctx); err != nil {
		return nil, err
	}
	if p := uc.ConnectionState().NegotiatedProtocol; p != "" && p != "http/1.1" {
		uc.Close()
		return nil, fmt.Errorf("link: server negotiated %q, need http/1.1", p)
	}
	return uc, nil
}

// standardHandshake is the crypto/tls variant (TLSStandard).
func standardHandshake(ctx context.Context, raw net.Conn, host string, roots *x509.CertPool, insecure bool) (net.Conn, error) {
	c := tls.Client(raw, &tls.Config{
		ServerName:         host,
		RootCAs:            roots,
		InsecureSkipVerify: insecure,
		NextProtos:         []string{"http/1.1"},
		MinVersion:         tls.VersionTLS12,
	})
	if err := c.HandshakeContext(ctx); err != nil {
		return nil, err
	}
	if p := c.ConnectionState().NegotiatedProtocol; p != "" && p != "http/1.1" {
		c.Close()
		return nil, fmt.Errorf("link: server negotiated %q, need http/1.1", p)
	}
	return c, nil
}
