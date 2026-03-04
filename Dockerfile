# syntax=docker/dockerfile:1.7

ARG GO_VERSION=1.25.7
ARG RUST_VERSION=1.88

FROM rust:${RUST_VERSION}-bookworm AS toolchain
ARG GO_VERSION

ENV DEBIAN_FRONTEND=noninteractive
ENV PATH=/usr/local/go/bin:/root/.cargo/bin:${PATH}

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    build-essential \
    ca-certificates \
    clang \
    cmake \
    curl \
    ffmpeg \
    git \
    libclang-dev \
    libolm-dev \
    libssl-dev \
    libunicorn-dev \
    pkg-config \
    protobuf-compiler \
    python3 \
    python3-yaml \
    sqlite3 \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz" -o /tmp/go.tgz \
    && rm -rf /usr/local/go \
    && tar -C /usr/local -xzf /tmp/go.tgz \
    && rm -f /tmp/go.tgz

FROM toolchain AS rustpush-builder
WORKDIR /src

# Keep rustpush in its own stage so Go-only edits don't invalidate this layer.
COPY pkg/rustpushgo /src/pkg/rustpushgo
COPY rustpush /src/rustpush
COPY nac-validation /src/nac-validation

RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/usr/local/cargo/git \
    --mount=type=cache,target=/src/pkg/rustpushgo/target \
    cd pkg/rustpushgo \
    && cargo build --release --features hardware-key \
    && install -Dm644 target/release/librustpushgo.a /out/librustpushgo.a

FROM toolchain AS bbctl-builder
WORKDIR /src

COPY go.mod go.sum /src/
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download

# bbctl compiles from its own source subset for independent caching.
COPY cmd/bbctl /src/cmd/bbctl
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 go build -trimpath -o /out/bbctl ./cmd/bbctl

FROM toolchain AS bridge-builder
WORKDIR /src

COPY go.mod go.sum /src/
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download

COPY cmd/mautrix-imessage /src/cmd/mautrix-imessage
COPY imessage /src/imessage
COPY ipc /src/ipc
COPY pkg /src/pkg
COPY --from=rustpush-builder /out/librustpushgo.a /src/librustpushgo.a

RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_CFLAGS="" CGO_LDFLAGS="-L/src" go build -o /out/mautrix-imessage-v2 ./cmd/mautrix-imessage

FROM ubuntu:24.04 AS runtime
ARG GO_VERSION

ENV DEBIAN_FRONTEND=noninteractive
ENV PATH=/usr/local/go/bin:${PATH}

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    ffmpeg \
    git \
    libolm-dev \
    python3 \
    python3-yaml \
    sqlite3 \
    && rm -rf /var/lib/apt/lists/*

COPY --from=toolchain /usr/local/go /usr/local/go
COPY --from=bridge-builder /out/mautrix-imessage-v2 /usr/local/bin/mautrix-imessage-v2
COPY --from=bbctl-builder /out/bbctl /usr/local/bin/bbctl
COPY scripts/apple_prefill.py /usr/local/bin/apple-prefill
COPY docker/entrypoint.sh /usr/local/bin/imessage-entrypoint

RUN chmod +x /usr/local/bin/mautrix-imessage-v2 \
    /usr/local/bin/bbctl \
    /usr/local/bin/apple-prefill \
    /usr/local/bin/imessage-entrypoint

WORKDIR /var/lib/imessage/data

ENTRYPOINT ["/usr/local/bin/imessage-entrypoint"]
CMD ["run"]
