# Container image of simlink-gateway, an alternative to the systemd unit.
# Published by CI as ghcr.io/<owner>/simlink-gateway (see
# .github/workflows/images.yml); the build context is the gateway/ directory.
#
# The image runs as uid/gid 65532 without capabilities. The module's ports
# come from the host as /dev/ec20/at and /dev/ec20/pcm (see
# 99-simlink-ec20.rules and compose.example.yaml).

ARG GO_VERSION=1.27

# The compiler runs on the build machine and cross-compiles for the target,
# so multi-arch builds need no emulation.
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION} AS build
ARG TARGETOS TARGETARCH
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
ARG VERSION=dev
# No cgo: the SQLite driver is pure Go, so the binary is static.
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" \
        -o /out/usr/local/bin/simlink-gateway ./cmd/simlink-gateway \
    && mkdir -p /out/var/lib/simlink-gateway /out/run/simlink-gateway /out/etc/simlink-gateway

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build --chown=65532:65532 /out/var/lib/simlink-gateway /var/lib/simlink-gateway
COPY --from=build --chown=65532:65532 /out/run/simlink-gateway /run/simlink-gateway
COPY --from=build /out/etc/simlink-gateway /etc/simlink-gateway
COPY --from=build /out/usr/local/bin/simlink-gateway /usr/local/bin/simlink-gateway
USER 65532:65532
VOLUME ["/var/lib/simlink-gateway"]
ENTRYPOINT ["/usr/local/bin/simlink-gateway"]
CMD ["run", "-config", "/etc/simlink-gateway/config.json"]
