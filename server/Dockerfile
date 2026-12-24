FROM --platform=$BUILDPLATFORM golang:1.26-bookworm@sha256:d82c8c8dab5c865232fec0667bc1d1e7796800739ec1cac0c9ba88dd744adeb0 AS build
WORKDIR /src
ENV GOWORK=off GOTOOLCHAIN=local
COPY go.mod go.sum ./
RUN go mod download && go mod verify
COPY api ./api
COPY store ./store
COPY cmd ./cmd
ARG TARGETOS TARGETARCH
ARG VERSION=dev
RUN CGO_ENABLED=0 GOOS="$TARGETOS" GOARCH="$TARGETARCH" go build -mod=readonly -trimpath -buildvcs=false \
    -ldflags="-s -w -X main.version=$VERSION" -o /cheerio-server ./cmd/cheerio-server

# Keep notices for the runtime, CA bundle and the modules compiled for
# this target. Collect them before switching to the shell-free final stage.
RUN set -eu; \
    mkdir -p /notices/go /notices/ca-certificates; \
    cp "$(go env GOROOT)/LICENSE" /notices/go/; \
    cp /usr/share/doc/ca-certificates/copyright /notices/ca-certificates/; \
    CGO_ENABLED=0 GOOS="$TARGETOS" GOARCH="$TARGETARCH" go list -mod=readonly -deps \
      -f '{{with .Module}}{{if not .Main}}{{.Path}}@{{.Version}} {{.Dir}}{{end}}{{end}}' \
      ./cmd/cheerio-server > /tmp/modules; \
    sort -u /tmp/modules > /tmp/deps; \
    while read -r module dir; do \
      [ -n "$module" ] || continue; \
      mkdir -p "/notices/$module"; \
      cp "$dir/LICENSE" "/notices/$module/"; \
      for file in NOTICE PATENTS; do \
        if [ -f "$dir/$file" ]; then cp "$dir/$file" "/notices/$module/"; fi; \
      done; \
    done < /tmp/deps

FROM scratch
ARG VERSION=dev
LABEL org.opencontainers.image.title="Cheerio Server" \
      org.opencontainers.image.source="https://github.com/ObviosCo/cheerio" \
      org.opencontainers.image.version="$VERSION" \
      org.opencontainers.image.licenses="MIT"
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /cheerio-server /cheerio-server
COPY LICENSE /usr/share/doc/cheerio-server/LICENSE
COPY --from=build /notices/ /usr/share/doc/cheerio-server/third-party/
USER 65532:65532
ENV LISTEN_ADDR=0.0.0.0:8080
EXPOSE 8080
HEALTHCHECK --interval=30s --start-period=35s --timeout=5s --retries=3 CMD ["/cheerio-server","healthcheck"]
ENTRYPOINT ["/cheerio-server"]
