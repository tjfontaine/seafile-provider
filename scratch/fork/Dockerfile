# Scratch Seafile running the forks this client is built for, from public sources only:
#   - the Go fileserver from github.com/tjfontaine/seafile-server, tag FILESERVER_TAG (default 0010; pins
#     for later tags in pins/<tag>.env, chosen with scratch.sh up --fork --fork-tag <tag>)
#     (upstream v13.0.32 + file-id fixes: expected_file_id on update-api and commit-blocks, block,
#     fs object and commit verification on the sync protocol, sync-token expiry), built the same way
#     the deployed binary is (static, -trimpath, no build id);
#   - Seahub and seafevents from github.com/tjfontaine/seahub and .../seafevents (stable file ids and
#     the change log), as an overlay of only the files the fork commits change (make-overlay.sh).
# Builds for the host's architecture (linux/arm64 on Apple Silicon, linux/amd64 elsewhere).
# Base images pinned by digest; the fork tag and commits are checked.
ARG BASE=seafileltd/seafile-mc@sha256:8d9c9a2c74baefff86ca77a48f639130c14ebd07a4f3ef2f278caf0650084672
ARG GO_IMAGE=golang@sha256:d4287285014a0f2664e06158c254c19ac707abbdc2120e66cf6a5b6b6d29ed8f
ARG UBUNTU=ubuntu@sha256:b70dd3c4c01054b2d52f59986b17a9b070612a0a8eee1bc8a8dde885bd120e18
# C_SERVER=build also builds the fork's C seaf-server, seafserv-gc and seaf-fsck from FILESERVER_TAG
# and installs them with the fork's python seaserv/seafile (conditional ops and case-insensitive
# names need them, tag 0011 and later); none keeps upstream's. Same recipe as the
# separate C build script used for the server (Ubuntu 24.04 like the image: glibc <= 2.39; libmariadb).
ARG C_SERVER=none

FROM ${GO_IMAGE} AS fileserver
ARG FILESERVER_TAG=house-13.0.32-0010
ARG FILESERVER_COMMIT=c131dac3145c969d76fa0bf27797c1974f630b01
ARG TARGETARCH
RUN set -e; git init -q /src; cd /src; \
    git fetch -q --depth 1 https://github.com/tjfontaine/seafile-server "refs/tags/${FILESERVER_TAG}:refs/tags/${FILESERVER_TAG}"; \
    git checkout -q "refs/tags/${FILESERVER_TAG}"; \
    test "$(git rev-parse HEAD)" = "${FILESERVER_COMMIT}" || { echo "tag ${FILESERVER_TAG} is not ${FILESERVER_COMMIT}" >&2; exit 1; }; \
    cd fileserver; \
    CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH:-arm64} GOFLAGS=-mod=readonly \
      go build -trimpath -buildvcs=false -ldflags "-s -w -buildid=" -o /out/fileserver .; \
    sha256sum /out/fileserver

FROM ${GO_IMAGE} AS c-none
RUN mkdir -p /out

FROM ${UBUNTU} AS c-build
ARG FILESERVER_TAG=house-13.0.32-0010
ARG FILESERVER_COMMIT=c131dac3145c969d76fa0bf27797c1974f630b01
ARG SEARPC=3a4548697a498c951bd421248bcbdb1873f7616d
ARG EVHTP=18c649203f009ef1d77d6f8301eba09af3777adf
RUN set -e; export DEBIAN_FRONTEND=noninteractive; apt-get update -q; \
    apt-get install -y -q build-essential autoconf automake libtool pkg-config intltool git python3 cmake \
      libarchive-dev libcurl4-openssl-dev libevent-dev libglib2.0-dev libjansson-dev \
      libmariadb-dev libmariadb-dev-compat libonig-dev sqlite3 libsqlite3-dev uuid-dev valac \
      libargon2-dev libssl-dev libjwt-dev libhiredis-dev >/dev/null
RUN set -e; fetch() { git init -q "$1" && git -C "$1" fetch -q --depth 1 "$2" "$3" && git -C "$1" checkout -q FETCH_HEAD; }; \
    fetch /opt/libsearpc https://github.com/haiwen/libsearpc.git "$SEARPC"; \
    (cd /opt/libsearpc && ./autogen.sh && ./configure --prefix=/usr/local && make -j"$(nproc)" && make install) >/dev/null; \
    fetch /opt/libevhtp https://github.com/haiwen/libevhtp.git "$EVHTP"; \
    (cd /opt/libevhtp && cmake -DEVHTP_DISABLE_SSL=ON -DEVHTP_BUILD_SHARED=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5 . \
      && make -j"$(nproc)" && make install) >/dev/null; ldconfig
RUN set -e; git init -q /build; cd /build; \
    git fetch -q --depth 1 https://github.com/tjfontaine/seafile-server "refs/tags/${FILESERVER_TAG}:refs/tags/${FILESERVER_TAG}"; \
    git checkout -q "refs/tags/${FILESERVER_TAG}"; \
    test "$(git rev-parse HEAD)" = "${FILESERVER_COMMIT}" || { echo "tag ${FILESERVER_TAG} is not ${FILESERVER_COMMIT}" >&2; exit 1; }; \
    ./autogen.sh >/dev/null && ./configure --prefix=/usr/local --disable-fuse >/dev/null; \
    make -C lib -j1 >/dev/null && make -j"$(nproc)" >/dev/null; \
    objdump -p server/seaf-server | grep -q 'NEEDED *libmariadb.so.3'; \
    mkdir -p /out/bin /out/python; cp server/seaf-server server/gc/seafserv-gc server/gc/seaf-fsck /out/bin/; \
    cp -r python/seaserv python/seafile /out/python/

FROM c-${C_SERVER} AS cserver

FROM ${GO_IMAGE} AS overlay
ARG SEAHUB_COMMIT=ffc47e10060ff365d6cfa606a346ed98bd77d823
ARG SEAFEVENTS_COMMIT=127261ddf27e1d7ab7f8de93384f4216b5ecbf6c
ARG OVERLAY_SHA256=3b5de036940f2aaef9f838c0db60d5d05fe8d18e5600b9798584c407e2338f39
COPY make-overlay.sh /make-overlay.sh
RUN set -e; got=$(bash /make-overlay.sh "${SEAHUB_COMMIT}" "${SEAFEVENTS_COMMIT}" /overlay | tail -1); \
    test "$got" = "${OVERLAY_SHA256}" || { echo "overlay MANIFEST is $got, expected ${OVERLAY_SHA256}" >&2; exit 1; }

FROM ${BASE}
ARG SEAFILE_VERSION=13.0.32
COPY --from=fileserver /out/fileserver /tmp/fileserver
COPY --from=overlay /overlay /tmp/fork-overlay
COPY --from=cserver /out /tmp/cserver
RUN set -e; v=/opt/seafile/seafile-server-${SEAFILE_VERSION}; d=$v/seafile/bin; \
    test -x "$d/fileserver" -a -d "$v/seahub/seahub" -a -d "$v/pro/python/seafevents" \
      || { echo "base image is not Seafile ${SEAFILE_VERSION}" >&2; exit 1; }; \
    mv "$d/fileserver" "$d/fileserver.upstream"; install -m 0755 /tmp/fileserver "$d/fileserver"; \
    cd /tmp/fork-overlay; sha256sum -c --quiet MANIFEST; \
    cp -r seahub/. "$v/seahub/"; cp -r seafevents/. "$v/pro/python/seafevents/"; \
    install -D -m 0644 SOURCE /opt/seafile/fork-overlay.SOURCE; \
    python3 -m compileall -q "$v/seahub/seahub" "$v/pro/python/seafevents" >/dev/null; \
    if [ -d /tmp/cserver/bin ]; then \
      for b in seaf-server seafserv-gc seaf-fsck; do mv "$d/$b" "$d/$b.upstream"; install -m 0755 "/tmp/cserver/bin/$b" "$d/$b"; done; \
      py=$v/seafile/lib/python3/site-packages; cp -r /tmp/cserver/python/seaserv/. "$py/seaserv/"; cp -r /tmp/cserver/python/seafile/. "$py/seafile/"; \
    fi; \
    rm -rf /tmp/fork-overlay /tmp/fileserver /tmp/cserver
