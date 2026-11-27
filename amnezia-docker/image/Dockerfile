FROM golang:1.26-alpine@sha256:ecb67f987aa1a57794c91d19ade7ae0209f2f0f5496aaef9e6ae85ddf92d02ab AS build
RUN CGO_ENABLED=0 GOTOOLCHAIN=local GOBIN=/out \
    go install github.com/artem-russkikh/wireproxy-awg/cmd/wireproxy@v1.0.18

FROM scratch
COPY --from=build /out/wireproxy /wireproxy
ENTRYPOINT ["/wireproxy", "--config", "/etc/amnezia/proxy.conf"]
