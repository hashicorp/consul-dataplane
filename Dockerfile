# Copyright (c) HashiCorp, Inc.
# SPDX-License-Identifier: MPL-2.0

# This Dockerfile contains multiple targets.
# Use 'docker build --target=<name> .' to build one.
#
# Every target has a BIN_NAME argument that must be provided via --build-arg=BIN_NAME=<name>
# when building.

# envoy-binary pulls in the latest Envoy binary, as Envoy don't publish
# prebuilt binaries in any other form.
#
ARG GOLANG_VERSION
ARG ENVOY_VERSION=1.38.9
ARG ENVOY_FIPS_SUFFIX=fips1403
ARG OPENSSL_MIN_VERSION=3.0.22-1~deb12u1
ARG TZDATA_MIN_VERSION=2026f-0+deb12u1
ARG CA_CERTIFICATES_MIN_VERSION=20250419~deb12u2
FROM hashicorp/envoy:${ENVOY_VERSION} AS envoy-binary

# Modify the envoy binary to be able to bind to privileged ports (< 1024).
FROM debian:bookworm-slim AS setcap-envoy-binary

ARG BIN_NAME=consul-dataplane
ARG TARGETARCH
ARG TARGETOS

COPY --from=envoy-binary /usr/local/bin/envoy /usr/local/bin/
COPY dist/$TARGETOS/$TARGETARCH/$BIN_NAME /usr/local/bin/

RUN apt-get update && apt-get install -y --no-install-recommends libcap2-bin && \
    setcap CAP_NET_BIND_SERVICE=+ep /usr/local/bin/envoy && \
    setcap CAP_NET_BIND_SERVICE=+ep /usr/local/bin/$BIN_NAME && \
    apt-get clean && rm -rf /var/lib/apt/lists/*

FROM hashicorp/envoy-fips:${ENVOY_VERSION}-${ENVOY_FIPS_SUFFIX} AS envoy-fips-binary

# Modify the envoy-fips binary to be able to bind to privileged ports (< 1024).
FROM debian:bookworm-slim AS setcap-envoy-fips-binary

ARG BIN_NAME=consul-dataplane
ARG TARGETARCH
ARG TARGETOS

COPY --from=envoy-fips-binary /usr/local/bin/envoy /usr/local/bin/
COPY dist/$TARGETOS/$TARGETARCH/$BIN_NAME /usr/local/bin/

RUN apt-get update && apt-get install -y --no-install-recommends libcap2-bin && \
    setcap CAP_NET_BIND_SERVICE=+ep /usr/local/bin/envoy && \
    setcap CAP_NET_BIND_SERVICE=+ep /usr/local/bin/$BIN_NAME && \
    apt-get clean && rm -rf /var/lib/apt/lists/*

# Overlay the latest patched Bookworm OpenSSL, tzdata and ca-certificates packages onto distroless images.
FROM debian:bookworm-slim AS os-packages-security

ARG OPENSSL_MIN_VERSION
ARG TZDATA_MIN_VERSION=2026f-0+deb12u1
ARG CA_CERTIFICATES_MIN_VERSION=20250419~deb12u2

RUN apt-get update && apt-get install -y --no-install-recommends libssl3 tzdata ca-certificates && \
    dpkg --compare-versions "$(dpkg-query -W -f='${Version}' libssl3)" ge "$OPENSSL_MIN_VERSION" && \
    dpkg --compare-versions "$(dpkg-query -W -f='${Version}' tzdata)" ge "$TZDATA_MIN_VERSION" && \
    dpkg --compare-versions "$(dpkg-query -W -f='${Version}' ca-certificates)" ge "$CA_CERTIFICATES_MIN_VERSION" && \
    mkdir -p /os-packages-overlay/var/lib/dpkg/status.d && \
    for pkg in libssl3 tzdata ca-certificates; do \
        dpkg-query -L "$pkg" | while IFS= read -r path; do \
            if [ -f "$path" ] || [ -L "$path" ]; then \
                cp -a --parents "$path" /os-packages-overlay; \
            fi; \
        done && \
        dpkg-query -s "$pkg" > "/os-packages-overlay/var/lib/dpkg/status.d/$pkg" && \
        if [ "$pkg" = "libssl3" ]; then \
            cp /var/lib/dpkg/info/libssl3:*.md5sums /os-packages-overlay/var/lib/dpkg/status.d/libssl3.md5sums; \
        else \
            cp "/var/lib/dpkg/info/$pkg.md5sums" "/os-packages-overlay/var/lib/dpkg/status.d/$pkg.md5sums"; \
        fi; \
    done && \
    find /etc/ssl/certs -mindepth 1 \( -type f -o -type l \) -exec cp -a --parents {} /os-packages-overlay \; && \
    rm -rf /var/lib/apt/lists/*

    
# go-discover builds the discover binary (which we don't currently publish
# either).
ARG GOLANG_VERSION
FROM golang:${GOLANG_VERSION}-alpine AS go-discover
RUN apk add --no-cache git
RUN git clone https://github.com/hashicorp/go-discover.git /src/go-discover && \
    cd /src/go-discover && \
    git checkout ca13b81fe744b323d3730020a898a288ce502069 && \
    go get golang.org/x/net@v0.62.0 && \
    go get golang.org/x/crypto@v0.58.0 && \
    go get google.golang.org/grpc@v1.83.2 && \
    go get go.opentelemetry.io/otel@v1.47.0 && \
    go mod tidy && \
    CGO_ENABLED=0 go build -o /go/bin/discover ./cmd/discover

# Pull in dumb-init from alpine, as our distroless release image doesn't have a
# package manager and there's no RPM package for UBI.
FROM alpine:3.24 AS dumb-init
RUN apk add --no-cache dumb-init

# release-default release image
# -----------------------------------
FROM gcr.io/distroless/base-debian12 AS release-default

COPY --from=os-packages-security /os-packages-overlay/ /

ARG BIN_NAME=consul-dataplane
ENV BIN_NAME=$BIN_NAME
ARG PRODUCT_VERSION
ARG PRODUCT_REVISION
ENV PRODUCT_NAME=$BIN_NAME

# TARGETARCH and TARGETOS are set automatically when --platform is provided.
ARG TARGETOS TARGETARCH

LABEL name=${BIN_NAME}\
      maintainer="Consul Team <consul@hashicorp.com>" \
      vendor="HashiCorp" \
      version=${PRODUCT_VERSION} \
      release=${PRODUCT_REVISION} \
      revision=${PRODUCT_REVISION} \
      summary="Consul dataplane manages the proxy that runs within the data plane layer of Consul Service Mesh." \
      description="Consul dataplane manages the proxy that runs within the data plane layer of Consul Service Mesh." \
      org.opencontainers.image.licenses="MPL-2.0"

COPY LICENSE /usr/share/doc/$PRODUCT_NAME/LICENSE.txt

COPY --from=dumb-init /usr/bin/dumb-init /usr/local/bin/
COPY --from=go-discover /go/bin/discover /usr/local/bin/
COPY --from=setcap-envoy-binary /bin/echo /usr/local/bin/
COPY LICENSE /licenses/copyright.txt

# Since we can't know at build time if a runtime will attempt to bind to privileged ports,
# include a version that supports privileged ports and a version that doesn't.
# Determine at runtime which to use. This prevents a blanket requirement for NET_BIND_SERVICE
# in use cases which actually don't require it.
COPY --from=envoy-binary /usr/local/bin/envoy /usr/local/bin/
COPY dist/$TARGETOS/$TARGETARCH/$BIN_NAME /usr/local/bin/
COPY --from=setcap-envoy-binary /usr/local/bin/envoy /usr/local/bin/privileged-envoy
COPY --from=setcap-envoy-binary /usr/local/bin/$BIN_NAME /usr/local/bin/privileged-$BIN_NAME

USER 100

ENTRYPOINT ["/usr/local/bin/dumb-init", "/usr/local/bin/consul-dataplane"]

# FIPS release-default release image
# -----------------------------------
FROM gcr.io/distroless/base-debian12 AS release-fips-default

COPY --from=os-packages-security /os-packages-overlay/ /

ARG BIN_NAME=consul-dataplane
ENV BIN_NAME=$BIN_NAME
ARG PRODUCT_VERSION
ARG PRODUCT_REVISION
ENV PRODUCT_NAME=$BIN_NAME

# TARGETARCH and TARGETOS are set automatically when --platform is provided.
ARG TARGETOS TARGETARCH

LABEL name=${BIN_NAME}\
      maintainer="Consul Team <consul@hashicorp.com>" \
      vendor="HashiCorp" \
      version=${PRODUCT_VERSION} \
      release=${PRODUCT_REVISION} \
      revision=${PRODUCT_REVISION} \
      summary="Consul dataplane manages the proxy that runs within the data plane layer of Consul Service Mesh." \
      description="Consul dataplane manages the proxy that runs within the data plane layer of Consul Service Mesh." \
      org.opencontainers.image.licenses="MPL-2.0"

COPY LICENSE /usr/share/doc/$PRODUCT_NAME/LICENSE.txt

COPY --from=dumb-init /usr/bin/dumb-init /usr/local/bin/
COPY --from=go-discover /go/bin/discover /usr/local/bin/
COPY --from=setcap-envoy-fips-binary /bin/echo /usr/local/bin/
COPY LICENSE /licenses/copyright.txt

# Since we can't know at build time if a runtime will attempt to bind to privileged ports,
# include a version that supports privileged ports and a version that doesn't.
# Determine at runtime which to use. This prevents a blanket requirement for NET_BIND_SERVICE
# in use cases which actually don't require it.
COPY --from=envoy-fips-binary /usr/local/bin/envoy /usr/local/bin/
COPY dist/$TARGETOS/$TARGETARCH/$BIN_NAME /usr/local/bin/
COPY --from=setcap-envoy-fips-binary /usr/local/bin/envoy /usr/local/bin/privileged-envoy
COPY --from=setcap-envoy-fips-binary /usr/local/bin/$BIN_NAME /usr/local/bin/privileged-$BIN_NAME

USER 100

ENTRYPOINT ["/usr/local/bin/dumb-init", "/usr/local/bin/consul-dataplane"]

# Red Hat UBI-based image
# This image is based on the Red Hat UBI base image, and has the necessary
# labels, license file, and non-root user.
# -----------------------------------
FROM registry.access.redhat.com/ubi9-minimal:9.8 AS release-ubi

ARG BIN_NAME=consul-dataplane
ENV BIN_NAME=$BIN_NAME
ARG PRODUCT_VERSION
ARG PRODUCT_REVISION
ENV PRODUCT_NAME=$BIN_NAME
# TARGETARCH and TARGETOS are set automatically when --platform is provided.
ARG TARGETOS TARGETARCH

LABEL name=${BIN_NAME}\
      maintainer="Consul Team <consul@hashicorp.com>" \
      vendor="HashiCorp" \
      version=${PRODUCT_VERSION} \
      release=${PRODUCT_REVISION} \
      revision=${PRODUCT_REVISION} \
      summary="Consul dataplane connects an application to a Consul service mesh." \
      description="Consul dataplane connects an application to a Consul service mesh." \
      org.opencontainers.image.licenses="MPL-2.0"

COPY LICENSE /usr/share/doc/$PRODUCT_NAME/LICENSE.txt

RUN microdnf update -y && \
    microdnf install -y shadow-utils && \
    microdnf clean all

# Create a non-root user to run the software.
RUN groupadd --gid 1000 $PRODUCT_NAME && \
    adduser --uid 100 --system -g $PRODUCT_NAME $PRODUCT_NAME

COPY --from=dumb-init /usr/bin/dumb-init /usr/local/bin/
COPY --from=go-discover /go/bin/discover /usr/local/bin/
COPY LICENSE /licenses/copyright.txt

# Since we can't know at build time if a runtime will attempt to bind to privileged ports,
# include a version that supports privileged ports and a version that doesn't.
# Determine at runtime which to use. This prevents a blanket requirement for NET_BIND_SERVICE
# in use cases which actually don't require it.
COPY --from=envoy-binary /usr/local/bin/envoy /usr/local/bin/
COPY dist/$TARGETOS/$TARGETARCH/$BIN_NAME /usr/local/bin/
COPY --from=setcap-envoy-binary /usr/local/bin/envoy /usr/local/bin/privileged-envoy
COPY --from=setcap-envoy-binary /usr/local/bin/$BIN_NAME /usr/local/bin/privileged-$BIN_NAME

USER 100
ENTRYPOINT ["/usr/local/bin/dumb-init", "/usr/local/bin/consul-dataplane"]

# FIPS Red Hat UBI-based image
# This image is based on the Red Hat UBI base image, and has the necessary
# labels, license file, and non-root user.
# -----------------------------------
FROM registry.access.redhat.com/ubi9-minimal:9.8 AS release-fips-ubi

ARG BIN_NAME=consul-dataplane
ENV BIN_NAME=$BIN_NAME
ARG PRODUCT_VERSION
ARG PRODUCT_REVISION
ENV PRODUCT_NAME=$BIN_NAME
# TARGETARCH and TARGETOS are set automatically when --platform is provided.
ARG TARGETOS TARGETARCH

LABEL name=${BIN_NAME}\
      maintainer="Consul Team <consul@hashicorp.com>" \
      vendor="HashiCorp" \
      version=${PRODUCT_VERSION} \
      release=${PRODUCT_REVISION} \
      revision=${PRODUCT_REVISION} \
      summary="Consul dataplane connects an application to a Consul service mesh." \
      description="Consul dataplane connects an application to a Consul service mesh." \
      org.opencontainers.image.licenses="MPL-2.0"

COPY LICENSE /usr/share/doc/$PRODUCT_NAME/LICENSE.txt

RUN microdnf update -y && \
    microdnf install -y shadow-utils && \
    microdnf clean all

# Create a non-root user to run the software.
RUN groupadd --gid 1000 $PRODUCT_NAME && \
    adduser --uid 100 --system -g $PRODUCT_NAME $PRODUCT_NAME

COPY --from=dumb-init /usr/bin/dumb-init /usr/local/bin/
COPY --from=go-discover /go/bin/discover /usr/local/bin/
COPY LICENSE /licenses/copyright.txt

# Since we can't know at build time if a runtime will attempt to bind to privileged ports,
# include a version that supports privileged ports and a version that doesn't.
# Determine at runtime which to use. This prevents a blanket requirement for NET_BIND_SERVICE
# in use cases which actually don't require it.
COPY --from=envoy-fips-binary /usr/local/bin/envoy /usr/local/bin/
COPY dist/$TARGETOS/$TARGETARCH/$BIN_NAME /usr/local/bin/
COPY --from=setcap-envoy-fips-binary /usr/local/bin/envoy /usr/local/bin/privileged-envoy
COPY --from=setcap-envoy-fips-binary /usr/local/bin/$BIN_NAME /usr/local/bin/privileged-$BIN_NAME

USER 100
ENTRYPOINT ["/usr/local/bin/dumb-init", "/usr/local/bin/consul-dataplane"]

# ===================================
#
#   Set default target to 'release-default'.
#
# ===================================
FROM release-default
