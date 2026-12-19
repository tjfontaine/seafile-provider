# Scratch Seafile running the forks this client is built for, from public sources only:
#   - the Go fileserver from github.com/tjfontaine/seafile-server, tag house-13.0.32-0010
#     (upstream v13.0.32 + file-id fixes: expected_file_id on update-api and commit-blocks, block,
#     fs object and commit verification on the sync protocol, sync-token expiry), built the same way
#     the deployed binary is (static, -trimpath, no build id);
#   - Seahub and seafevents from github.com/tjfontaine/seahub and .../seafevents (stable file ids and
#     the change log), as an overlay of only the files the fork commits change (make-overlay.sh).
# Builds for the host's architecture (linux/arm64 on Apple Silicon, linux/amd64 elsewhere).
# Base images pinned by digest; the fork tag and commits are checked.
ARG BASE=seafileltd/seafile-mc@sha256:8d9c9a2c74baefff86ca77a48f639130c14ebd07a4f3ef2f278caf0650084672
ARG GO_IMAGE=golang@sha256:d4287285014a0f2664e06158c254c19ac707abbdc2120e66cf6a5b6b6d29ed8f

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
RUN set -e; v=/opt/seafile/seafile-server-${SEAFILE_VERSION}; d=$v/seafile/bin; \
    test -x "$d/fileserver" -a -d "$v/seahub/seahub" -a -d "$v/pro/python/seafevents" \
      || { echo "base image is not Seafile ${SEAFILE_VERSION}" >&2; exit 1; }; \
    mv "$d/fileserver" "$d/fileserver.upstream"; install -m 0755 /tmp/fileserver "$d/fileserver"; \
    cd /tmp/fork-overlay; sha256sum -c --quiet MANIFEST; \
    cp -r seahub/. "$v/seahub/"; cp -r seafevents/. "$v/pro/python/seafevents/"; \
    install -D -m 0644 SOURCE /opt/seafile/fork-overlay.SOURCE; \
    python3 -m compileall -q "$v/seahub/seahub" "$v/pro/python/seafevents" >/dev/null; \
    rm -rf /tmp/fork-overlay /tmp/fileserver
