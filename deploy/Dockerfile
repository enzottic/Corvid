# syntax=docker/dockerfile:1
# Builds corvid-server for Linux. Build from the repo root (compose.yaml does this for you):
#   docker build -f deploy/Dockerfile -t corvid-server .
# Match SWIFT_VERSION to the compiler you build with on the Mac (`swift --version`).
ARG SWIFT_VERSION=6.4

FROM swift:${SWIFT_VERSION}-noble AS build
# Conversations are stored in SQLite; the build needs its headers.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends libsqlite3-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY . .
# .build lives in a BuildKit cache that outlasts each build, so an update only recompiles what changed
# instead of every dependency. The binary is copied out because the cache isn't part of the image.
RUN --mount=type=cache,target=/src/.build \
    swift build -c release --product corvid-server --static-swift-stdlib \
    && cp "$(swift build -c release --show-bin-path)/corvid-server" /corvid-server

FROM ubuntu:noble
# libcurl backs FoundationNetworking and libsqlite3 stores conversations. The rest is for personas with
# Computer access: run_command uses bash, and git and curl are the tools they reach for most.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       ca-certificates tzdata libcurl4 libxml2 libsqlite3-0 curl git \
    && rm -rf /var/lib/apt/lists/*
RUN useradd --create-home --shell /bin/bash corvid
COPY --from=build /corvid-server /usr/local/bin/corvid-server
COPY deploy/entrypoint.sh /usr/local/bin/corvid-entrypoint
ENV CORVID_HOST=0.0.0.0 \
    CORVID_PORT=8080 \
    CORVID_DATA_DIR=/data
VOLUME ["/data", "/home/corvid"]
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s CMD curl -fsS http://127.0.0.1:8080/health || exit 1
ENTRYPOINT ["/usr/local/bin/corvid-entrypoint"]
