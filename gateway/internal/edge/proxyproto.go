package edge

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"time"
)

// PROXY protocol (HAProxy's spec, versions 1 and 2) lets a TCP-level proxy
// in front of the edge, such as nginx "stream" with proxy_protocol on,
// pass on the client's address. With it enabled every connection must
// start with a header; a connection without one is dropped, because
// trusting a missing header would let any client choose its address.

// v2Signature starts every version 2 header.
var v2Signature = []byte("\r\n\r\n\x00\r\nQUIT\n")

// ErrProxyHeader is returned by reads on a connection whose PROXY header
// is missing or malformed.
var ErrProxyHeader = errors.New("edge: missing or malformed PROXY protocol header")

// ProxyListener wraps a listener whose peer is a proxy speaking the PROXY
// protocol. The header is parsed lazily, on the connection's first Read or
// RemoteAddr call, so a slow client cannot stall Accept; net/http asks for
// RemoteAddr from the connection's own goroutine.
type ProxyListener struct {
	net.Listener
	// HeaderTimeout bounds reading the header (default 10 s).
	HeaderTimeout time.Duration
}

// Accept implements net.Listener.
func (l *ProxyListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	t := l.HeaderTimeout
	if t <= 0 {
		t = 10 * time.Second
	}
	return &proxyConn{Conn: c, timeout: t}, nil
}

type proxyConn struct {
	net.Conn
	timeout time.Duration

	once   sync.Once
	br     *bufio.Reader
	remote net.Addr // from the header; nil means use the socket's
	err    error
}

func (c *proxyConn) init() {
	c.once.Do(func() {
		_ = c.Conn.SetReadDeadline(time.Now().Add(c.timeout))
		c.br = bufio.NewReaderSize(c.Conn, 256)
		c.remote, c.err = readProxyHeader(c.br)
		_ = c.Conn.SetReadDeadline(time.Time{})
		if c.err != nil {
			_ = c.Conn.Close()
		}
	})
}

func (c *proxyConn) Read(p []byte) (int, error) {
	c.init()
	if c.err != nil {
		return 0, c.err
	}
	return c.br.Read(p)
}

func (c *proxyConn) RemoteAddr() net.Addr {
	c.init()
	if c.remote != nil {
		return c.remote
	}
	return c.Conn.RemoteAddr()
}

// readProxyHeader consumes a v1 or v2 header. It returns a nil address for
// headers that carry none (v1 UNKNOWN, v2 LOCAL, non-IP families): the
// connection is then attributed to the socket peer.
func readProxyHeader(br *bufio.Reader) (net.Addr, error) {
	first, err := br.Peek(len(v2Signature))
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrProxyHeader, err)
	}
	if bytes.Equal(first, v2Signature) {
		return readProxyV2(br)
	}
	if bytes.HasPrefix(first, []byte("PROXY ")) {
		return readProxyV1(br)
	}
	return nil, ErrProxyHeader
}

// readProxyV1 parses "PROXY TCP4|TCP6|UNKNOWN src dst sport dport\r\n",
// at most 107 bytes.
func readProxyV1(br *bufio.Reader) (net.Addr, error) {
	var line []byte
	for len(line) < 107 {
		b, err := br.ReadByte()
		if err != nil {
			return nil, fmt.Errorf("%w: %v", ErrProxyHeader, err)
		}
		line = append(line, b)
		if b == '\n' {
			break
		}
	}
	s, ok := strings.CutSuffix(string(line), "\r\n")
	if !ok {
		return nil, fmt.Errorf("%w: v1 line not terminated", ErrProxyHeader)
	}
	f := strings.Split(s, " ")
	if len(f) >= 2 && f[1] == "UNKNOWN" {
		return nil, nil
	}
	if len(f) != 6 || (f[1] != "TCP4" && f[1] != "TCP6") {
		return nil, fmt.Errorf("%w: v1 fields", ErrProxyHeader)
	}
	ip, err := netip.ParseAddr(f[2])
	if err != nil || (f[1] == "TCP4") != ip.Is4() {
		return nil, fmt.Errorf("%w: v1 source address", ErrProxyHeader)
	}
	port, err := strconv.ParseUint(f[4], 10, 16)
	if err != nil {
		return nil, fmt.Errorf("%w: v1 source port", ErrProxyHeader)
	}
	return net.TCPAddrFromAddrPort(netip.AddrPortFrom(ip, uint16(port))), nil
}

// readProxyV2 parses the binary header: signature(12) ‖ ver_cmd(1) ‖
// family(1) ‖ length(2) ‖ addresses and TLVs.
func readProxyV2(br *bufio.Reader) (net.Addr, error) {
	var hdr [16]byte
	if _, err := io.ReadFull(br, hdr[:]); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrProxyHeader, err)
	}
	verCmd, fam := hdr[12], hdr[13]
	n := int(binary.BigEndian.Uint16(hdr[14:16]))
	if verCmd>>4 != 2 {
		return nil, fmt.Errorf("%w: v2 version", ErrProxyHeader)
	}
	body := make([]byte, n)
	if _, err := io.ReadFull(br, body); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrProxyHeader, err)
	}
	switch verCmd & 0x0F {
	case 0x0: // LOCAL: the proxy's own connection (health check)
		return nil, nil
	case 0x1: // PROXY
	default:
		return nil, fmt.Errorf("%w: v2 command", ErrProxyHeader)
	}
	switch fam >> 4 {
	case 0x1: // AF_INET: src(4) dst(4) sport(2) dport(2)
		if n < 12 {
			return nil, fmt.Errorf("%w: v2 short IPv4 block", ErrProxyHeader)
		}
		ip := netip.AddrFrom4([4]byte(body[0:4]))
		return net.TCPAddrFromAddrPort(netip.AddrPortFrom(ip, binary.BigEndian.Uint16(body[8:10]))), nil
	case 0x2: // AF_INET6: src(16) dst(16) sport(2) dport(2)
		if n < 36 {
			return nil, fmt.Errorf("%w: v2 short IPv6 block", ErrProxyHeader)
		}
		ip := netip.AddrFrom16([16]byte(body[0:16]))
		return net.TCPAddrFromAddrPort(netip.AddrPortFrom(ip, binary.BigEndian.Uint16(body[32:34]))), nil
	default: // AF_UNSPEC, AF_UNIX: no usable client address
		return nil, nil
	}
}
