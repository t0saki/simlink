# simlink-edge

The edge is the public relay between phones and home (the gateway). It
implements `docs/transport.md` sections 2 and 3:

- phones use `https://<host>/a/<phone-secret>/x` (POST, one request, one
  answer), `/e` (POST, streamed answer) and `/c` (WebSocket);
- home dials out to `wss://<host>/a/<home-secret>/h` and keeps a few
  WebSocket connections open, so home needs no inbound port.

The edge only copies opaque Noise ciphertext. It cannot read or forge
anything; the worst it can do is drop traffic and see its timing and size.
It answers everything it does not serve with the same bland 404 page, and
the only statuses it makes up are 404, 413, 429, 503 (with
`X-Relay: offline` when home is not connected) and 504 — never 401.

## Build

```
cd gateway
GOOS=linux GOARCH=amd64 go build -trimpath -o simlink-edge ./cmd/simlink-edge
```

## Secrets

Two random path secrets are needed: the phone secret (part of the root
address in every pairing link, shared by all phones) and the home secret
(only in home's configuration). The edge stores only their SHA-256.

```
simlink-edge secret      # prints "secret: …" and "sha256: …"; run it twice
echo "$SECRET" | simlink-edge hash
```

Put the two `sha256` values into the edge configuration. The phone secret
goes into the root address home puts into pairing links
(`https://relay.example.com/a/<phone-secret>`); the home secret goes into
home's link URL (`wss://relay.example.com/a/<home-secret>/h`). Both
secrets must differ. Keep the home secret private: whoever holds it can
take home's place at the edge (a denial of service, not a compromise — the
Noise layer still authenticates both ends).

## Configuration

A JSON file, by default `/etc/simlink-edge/config.json`
(`-config <path>` to change; `-check` validates and exits). Unknown fields
are rejected. See `config.example.json`.

| Field | Default | Meaning |
|---|---|---|
| `listen` | required | `tcp:HOST:PORT`, `HOST:PORT`, or `unix:/path.sock` |
| `unix_mode`, `unix_group` | — | permissions of a unix socket, e.g. `"0660"` and nginx's group (a name, or a numeric id where names cannot be resolved, as in the container image). Without privileges the edge can only give the socket to a group it is a member of |
| `proxy_protocol` | `false` | expect a PROXY protocol v1/v2 header on every connection and take the client address from it; connections without one are dropped |
| `tls` | required | `autocert`, `files` or `off` |
| `hostname`, `cert_cache` | — | `autocert`: the one name certificates are issued for, and the cache directory |
| `acme_email`, `acme_directory` | — | `autocert`: optional ACME contact and CA directory URL (default Let's Encrypt production) |
| `cert_file`, `key_file` | — | `files`: PEM certificate chain and key; re-read when the file changes (checked at most once a minute) |
| `phone_secret_sha256`, `home_secret_sha256` | required | hex SHA-256 of the two secrets |
| `rate_per_minute` | 600 | requests per source per minute (x, e and c together); IPv6 sources are grouped by /64 |
| `max_streams_per_source` | 8 | concurrent `/e` and `/c` streams per source |
| `max_body` | 1048576 | request body limit for `/x` and `/e` (413 beyond) |
| `unary_timeout` | `15s` | how long `/x` waits for home (504 beyond) |
| `max_home_conns` | 16 | home connections accepted at once |
| `log_level`, `log_format` | `info`, `text` | `debug`/`info`/`warn`/`error`; `text`/`json` |

### TLS modes

- **`autocert`**: certificates from Let's Encrypt through the TLS-ALPN-01
  challenge, which is answered inside the TLS handshake on the same port.
  That is why it works behind an SNI-passthrough proxy (below): no port 80
  is needed. The host policy only allows `hostname`, so random SNI values
  never trigger certificate requests. ALPN offered: `h2`, `http/1.1`
  (and `acme-tls/1` for the challenge). Phones get HTTP/2 for `/x` and
  `/e`; WebSocket upgrades (`/c`, home's `/h`) use HTTP/1.1.
- **`files`**: a certificate you manage yourself.
- **`off`**: plain HTTP, for tests or behind another TLS terminator. A
  warning is logged when the listen address is not loopback or a unix
  socket.

### Client addresses

Rate limits and the address passed on to home (for its own logs and rate
limits) use the TCP peer, or with `proxy_protocol` the address from the
PROXY header. Behind a unix socket without PROXY protocol every client
looks the same, so enable it there.

## Deployment behind nginx (SNI passthrough)

When the host already serves other sites on 443, let nginx route by SNI
without terminating TLS: `nginx-stream.conf.example` sends connections for
the relay's name to the edge's unix socket with PROXY protocol, and
everything else to the existing HTTPS server. Note that `proxy_protocol on`
applies to every upstream of that `server` block, so the existing HTTPS
server must accept PROXY protocol on its new listen address too.

Without nginx, listen on `tcp:0.0.0.0:443` (and `[::]:443`) directly and
give the service `CAP_NET_BIND_SERVICE` (see the unit file).

## systemd

```
install -m 0755 simlink-edge /usr/local/bin/
install -d -m 0755 /etc/simlink-edge
install -m 0644 config.json /etc/simlink-edge/
install -m 0644 simlink-edge.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now simlink-edge
journalctl -u simlink-edge -f
```

The unit runs the edge as a dynamic user with a read-only system, private
`/tmp`, no capabilities and a system call filter. systemd creates
`/var/lib/simlink-edge` (certificate cache) and `/run/simlink-edge`
(socket). The configuration contains no secrets (only hashes), so it may
be world-readable.

On SIGTERM the edge ends all home connections and phone streams and exits
within a few seconds; home reconnects with backoff, and the app treats the
dropped streams as transport errors and reconnects too.

An HTTP/2 connection on which the phone has sent nothing for 30 s gets a
PING, and is closed when no answer comes within 15 s. This ends the event
streams of a phone that vanished without closing its connection (a
network change, say) and frees their `max_streams_per_source` slots,
instead of leaving them to the kernel's retransmission timeout. The PING
travels inside TLS, so it works the same behind an SNI-passthrough proxy.

The edge tells systemd when it has started (`sd_notify` `READY=1`, once
the configuration, TLS settings and listener are in place; it does not
wait for a certificate or for home) and when it stops. It only does so
when `$NOTIFY_SOCKET` is set: under the plain unit (`Type=simple`) nothing
changes.

## Containers

CI publishes the image as `ghcr.io/<owner>/simlink-edge` (`linux/amd64`
and `linux/arm64`; `X.Y.Z`, `X.Y` and `latest` for a version tag, `main`
for the default branch). It runs as uid 65532 without capabilities on a
read-only root; mount the configuration at
`/etc/simlink-edge/config.json` and keep `/var/lib/simlink-edge` (the
certificate cache) on a volume or a host directory owned by that user.

- `simlink-edge.container`: a Podman Quadlet unit. The image runs as an
  ordinary systemd service (`systemctl status simlink-edge`,
  `journalctl -u simlink-edge`), and `podman-auto-update.timer` upgrades
  it when the tag moves. As shipped the unit leaves `Notify=true`
  commented out, and auto-update rolls back only an image whose container
  cannot be created or started. Enabling it buys more: a restart then only
  succeeds once the edge has reported `READY=1`, so a new image whose
  daemon fails during start-up (a configuration it rejects, a socket it
  cannot bind, unreadable certificate files) is rolled back to the
  previous one too. A crash after `READY=1` is not. Precondition: an image
  newer than 0.1.0, both the running one and any it could be rolled back
  to (0.1.0 never reports ready). After enabling it, `systemctl
  daemon-reload && systemctl restart simlink-edge`, then check that
  `systemctl show -p ActiveState simlink-edge` says `active` (not
  `activating`) and that `journalctl -u simlink-edge` has no
  `NOTIFY_SOCKET is set but writing READY failed` error. If `READY=1`
  never arrives (an image that does not send it, or a notify socket the
  container cannot write), systemd kills the edge when `TimeoutStartSec`
  runs out and, with `Restart=always`, starts it again: a loop that
  restarts it every `TimeoutStartSec`, cutting home's link and dropping
  any call in progress each time. Comment the line out again if that
  happens.
- `compose.example.yaml`: docker compose. For automatic upgrades run an
  updater such as watchtower next to it. The file is set up for listening
  directly (`"listen": "tcp:0.0.0.0:8443"`, `"proxy_protocol": false`,
  published on 443); its header lists what to change for the unix socket.

Behind an SNI-passthrough proxy the socket must be the proxy's to open:
run the container with the proxy's group as its group (`Group=33` in the
Quadlet unit, `user: "65532:33"` in compose, 33 being www-data on Debian)
and leave `"unix_group"` out; the socket then gets that group by itself.
An unprivileged process can only give the socket to a group it is a
member of, so naming any other group fails the start. The socket's
directory (`/run/simlink-edge`) must exist and be writable by uid 65532:
the Quadlet unit creates it, with compose use tmpfiles.d (see the
compose file). Listening directly on TCP instead, set `"proxy_protocol":
false`: with `true` every connection without a PROXY header is dropped.

## Logs

One line per request: time, source address, entry (`x`, `e`, `c`, `h`;
`-` for 404s, logged at debug level only), status, bytes in and out,
duration. No payload, path secret, header or body is ever logged.
Home connections are logged when they come and go.

## Home side

Home runs `internal/link`: N (default 2) connections, a Chrome-like TLS
ClientHello (uTLS) with ALPN `http/1.1`, SNI = the edge's name and normal
certificate verification; reconnects with jittered exponential backoff
(1 s to 30 s); optional fallback through an HTTP CONNECT or SOCKS5 proxy
after three consecutive direct failures, with a direct attempt every ten
minutes.
