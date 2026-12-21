# Container image of simlink-edge, an alternative to the systemd unit.
# Published by CI as ghcr.io/<owner>/simlink-edge (see
# .github/workflows/images.yml); the build context is the gateway/ directory.
#
# The image runs as uid/gid 65532 without capabilities. Mount the
# configuration at /etc/simlink-edge/config.json and keep
# /var/lib/simlink-edge (the certificate cache) on a volume.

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
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" \
        -o /out/usr/local/bin/simlink-edge ./cmd/simlink-edge \
    && mkdir -p /out/var/lib/simlink-edge /out/run/simlink-edge /out/etc/simlink-edge

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build --chown=65532:65532 /out/var/lib/simlink-edge /var/lib/simlink-edge
COPY --from=build --chown=65532:65532 /out/run/simlink-edge /run/simlink-edge
COPY --from=build /out/etc/simlink-edge /etc/simlink-edge
COPY --from=build /out/usr/local/bin/simlink-edge /usr/local/bin/simlink-edge
USER 65532:65532
VOLUME ["/var/lib/simlink-edge"]
ENTRYPOINT ["/usr/local/bin/simlink-edge"]
CMD ["-config", "/etc/simlink-edge/config.json"]
