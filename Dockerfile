# The operator's web page. Flutter compiles it to static files that the Go
# stage embeds, so the host needs no Flutter. It runs on the build platform
# because the output is the same whichever architecture the image is for.
#
# Flutter is installed here from the official stable archive, at the version
# CI builds with. The cirruslabs image this used is published up to 3.44.0
# only, whose Dart is older than the 3.13 the console needs (window_manager),
# so the image could not be built from 3.4.0 on. The archive is x64: the
# build platform has to be too. Bump the three together with CI.
FROM --platform=$BUILDPLATFORM debian:bookworm-slim AS web
ARG FLUTTER_VERSION=3.47.0
ARG FLUTTER_SHA256=26cd99d3d94b1367e6b50535a18aeef0282c10a535bbe3ec493534dcdab75296
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl git unzip xz-utils \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL -o /tmp/flutter.tar.xz \
        "https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_${FLUTTER_VERSION}-stable.tar.xz" \
    && echo "${FLUTTER_SHA256}  /tmp/flutter.tar.xz" | sha256sum -c - \
    && tar -xJf /tmp/flutter.tar.xz -C /opt \
    && rm /tmp/flutter.tar.xz \
    # The archive's git checkout belongs to another user than root, and git
    # refuses to read it without this.
    && git config --global --add safe.directory /opt/flutter
ENV PATH=/opt/flutter/bin:$PATH
WORKDIR /src
COPY console/pubspec.yaml console/pubspec.lock console/analysis_options.yaml console/
COPY console/lib console/lib
COPY console/web console/web
COPY console/assets console/assets
COPY console/packages console/packages
COPY console/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_64.png console/macos/Runner/Assets.xcassets/AppIcon.appiconset/
COPY scripts/build-web.sh scripts/build-web.sh
COPY webui webui
RUN scripts/build-web.sh

# Build.
#
# CGO off, because PocketBase uses a pure-Go SQLite. That is what makes the
# runtime image below able to be `scratch`-adjacent: no libc to match, no
# shared objects to carry, and nothing in the image that is not this server.
FROM golang:1.26-alpine AS build

WORKDIR /src

# Dependencies first, so a change to the source does not re-download them.
COPY go.mod go.sum ./
RUN go mod download

COPY . .
COPY --from=web /src/webui ./webui

# Static, stripped, and reproducible enough to compare two builds of the same
# commit. -trimpath keeps the build machine's paths out of the binary.
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /summareader-sync .

# Run.
#
# Alpine rather than distroless or scratch, for one reason: pairing the first
# device is a shell command, and a server nobody can get a shell into is a
# server whose first device can never be paired. `docker compose exec` needs
# something to exec.
FROM alpine:3.21

# curl for the healthcheck below, and CA certificates so the server can reach
# anything over TLS later without a mystery failure.
RUN apk add --no-cache ca-certificates curl \
    && adduser -D -u 10001 -h /data summareader

COPY --from=build /summareader-sync /usr/local/bin/summareader-sync

# The database lives here, and this is the only thing worth backing up. It is
# a volume in compose; declared here so `docker run` without one still keeps
# data across a restart rather than silently losing it.
VOLUME /data
WORKDIR /data
USER summareader

EXPOSE 8099

# 0.0.0.0 rather than 127.0.0.1: inside a container, localhost means the
# container, and a server bound there is unreachable from anywhere including
# the host. Exposure is decided by the port mapping, not by this.
CMD ["summareader-sync", "serve", "--http=0.0.0.0:8099", "--dir=/data"]
