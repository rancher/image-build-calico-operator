ARG GO_IMAGE=rancher/hardened-build-base:v1.27.5b1
ARG BCI_IMAGE=registry.suse.com/bci/bci-nano:16.0

# Image that provides cross compilation tooling.
FROM --platform=$BUILDPLATFORM rancher/mirrored-tonistiigi-xx:1.6.1 AS xx

FROM --platform=$BUILDPLATFORM ${GO_IMAGE} AS operator-dev
# copy xx scripts to the build stage
COPY --from=xx / /
RUN apk add --no-cache file make git clang llvm lld curl
ARG TARGETPLATFORM
ARG TARGETARCH
ARG BUILDARCH
RUN set -x && xx-apk --no-cache add musl-dev gcc lld

ARG PKG=github.com/tigera/operator
ARG TAG
RUN git clone --depth=1 https://${PKG}.git $GOPATH/src/${PKG}
WORKDIR $GOPATH/src/${PKG}
RUN git fetch --all --tags --prune
RUN git checkout tags/${TAG} -b ${TAG} && \
    git update-ref refs/patch-base HEAD
COPY patches/ /tmp/operator-patches/
RUN git apply --check /tmp/operator-patches/*.patch && \
    git apply --intent-to-add /tmp/operator-patches/*.patch
RUN go mod download

# Fetch the archives embedded by upstream. Read their versions from the checked-out
# Makefile so changing TAG also changes the required build inputs.
RUN set -eu; \
    ISTIO_VERSION="$(sed -nE 's/^ISTIO_VERSION[[:space:]]*\?=[[:space:]]*([^[:space:]#]+).*/\1/p' Makefile | head -n1)"; \
    HELM3_VERSION="$(sed -nE 's/^HELM3_VERSION[[:space:]]*=[[:space:]]*([^[:space:]#]+).*/\1/p' Makefile | head -n1)"; \
    ENVOY_GATEWAY_VERSION="$(sed -nE 's/^ENVOY_GATEWAY_VERSION[[:space:]]*\?=[[:space:]]*([^[:space:]#]+).*/\1/p' Makefile | head -n1)"; \
    printf 'ISTIO_VERSION=%s\nHELM3_VERSION=%s\nENVOY_GATEWAY_VERSION=%s\n' \
        "$ISTIO_VERSION" "$HELM3_VERSION" "$ENVOY_GATEWAY_VERSION"; \
    printf '%s\n' "$ISTIO_VERSION" > /tmp/istio-version; \
    printf '%s\n' "$HELM3_VERSION" > /tmp/helm-version; \
    printf '%s\n' "$ENVOY_GATEWAY_VERSION" > /tmp/gateway-version

RUN set -eu; \
    ISTIO_VERSION="$(cat /tmp/istio-version)"; \
    for chart in base istiod cni ztunnel; do \
        echo "Downloading Istio chart $chart-$ISTIO_VERSION"; \
        curl -fsSL -o "pkg/render/istio/$chart.tgz" \
            "https://istio-release.storage.googleapis.com/charts/$chart-$ISTIO_VERSION.tgz"; \
    done

RUN set -eu; \
    HELM3_VERSION="$(cat /tmp/helm-version)"; \
    curl -fsSL -o /tmp/helm.tar.gz "https://get.helm.sh/helm-$HELM3_VERSION-linux-$BUILDARCH.tar.gz"; \
    tar -xzOf /tmp/helm.tar.gz "linux-$BUILDARCH/helm" > /usr/local/bin/helm; \
    chmod +x /usr/local/bin/helm; \
    rm /tmp/helm.tar.gz

RUN set -eu; \
    ENVOY_GATEWAY_VERSION="$(cat /tmp/gateway-version)"; \
    helm pull oci://docker.io/envoyproxy/gateway-helm \
        --version "$ENVOY_GATEWAY_VERSION" \
        --destination pkg/render/gatewayapi; \
    mv "pkg/render/gatewayapi/gateway-helm-$ENVOY_GATEWAY_VERSION.tgz" \
        pkg/render/gatewayapi/gateway-helm.tgz

COPY scripts/export-operator-patch.sh /usr/local/bin/export-operator-patch
RUN chmod +x /usr/local/bin/export-operator-patch
CMD ["/bin/sh"]

FROM operator-dev AS builder
RUN go test -p 2 ./pkg/components ./pkg/render ./pkg/render/kubecontrollers \
    ./pkg/render/whisker ./pkg/controller/utils/imageset

# cross-compilation setup
ARG TARGETARCH
RUN set -eu; \
    build_version="$(git describe --tags --dirty --always --abbrev=12)"; \
    xx-go --wrap; \
    GO_LDFLAGS="-X github.com/tigera/operator/version.VERSION=$build_version" go-build-static.sh \
        -buildvcs=false \
        -tags=osusergo,netgo \
        -gcflags=-trimpath=${GOPATH}/src \
        -o /usr/local/bin/operator ./cmd; \
    if [ "$TARGETARCH" = "amd64" ]; then \
        go-assert-boring.sh /usr/local/bin/operator; \
    fi; \
    xx-verify --static /usr/local/bin/operator; \
    llvm-strip /usr/local/bin/operator

FROM ${BCI_IMAGE} AS hardened-calico-operator
LABEL org.opencontainers.image.description="Calico operator (Tigera operator)"
# Chart expects the operator to be in PATH
COPY --from=builder /usr/local/bin/operator /usr/local/bin/operator
ENTRYPOINT ["/usr/local/bin/operator"]
