#!/bin/bash
# Build the overlay of our Seahub and seafevents forks for the seafile-mc image.
#
#   make-overlay.sh SEAHUB_COMMIT SEAFEVENTS_COMMIT [OUT_DIR]
#
# Fetches github.com/tjfontaine/seahub and github.com/tjfontaine/seafevents at the given full
# commit ids (SEAHUB_REPO / SEAFEVENTS_REPO override the source, e.g. a local clone), checks
# that each commit descends from the upstream tag the image was built from, and copies only
# the files that differ from that tag (tests, CI and docs left out) into OUT_DIR
# (default ./overlay):
#   overlay/seahub/...      -> /opt/seafile/seafile-server-$V/seahub/...
#   overlay/seafevents/...  -> /opt/seafile/seafile-server-$V/pro/python/seafevents/...
#   overlay/MANIFEST        sha256 of every file (the Dockerfile checks it)
#   overlay/SOURCE          the commits and upstream tags
# Prints the sha256 of MANIFEST: pin it as OVERLAY_SHA256 in the Dockerfile build args.
# Refuses deletions or renames in the diff, and any change to seahub/settings.py (the image
# appends SEAFILE_VERSION to it).
set -euo pipefail
sh_commit=${1:?seahub commit}; se_commit=${2:?seafevents commit}; out=${3:-overlay}
TAG=${UPSTREAM_TAG:-v13.0.32-server}
SEAHUB_REPO=${SEAHUB_REPO:-https://github.com/tjfontaine/seahub.git}
SEAFEVENTS_REPO=${SEAFEVENTS_REPO:-https://github.com/tjfontaine/seafevents.git}
UPSTREAM_SEAHUB=${UPSTREAM_SEAHUB:-https://github.com/haiwen/seahub.git}
UPSTREAM_SEAFEVENTS=${UPSTREAM_SEAFEVENTS:-https://github.com/haiwen/seafevents.git}
for c in "$sh_commit" "$se_commit"; do
  [[ $c =~ ^[0-9a-f]{40}$ ]] || { echo "need full 40-hex commit ids, got $c" >&2; exit 2; }
done
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
rm -rf "$out"; mkdir -p "$out"

take() {  # name repo upstream commit dest-prefix
  local name=$1 repo=$2 up=$3 commit=$4 dest=$5 d=$work/$1
  git init -q "$d"
  git -C "$d" remote add fork "$repo"
  git -C "$d" remote add upstream "$up"
  # no blobs up front (git fetches the few we read); the fork commit must be within 100
  # commits of the upstream tag
  git -C "$d" fetch -q --filter=blob:none --depth=100 fork "$commit"
  git -C "$d" fetch -q --filter=blob:none --depth=1 upstream "refs/tags/$TAG:refs/tags/$TAG"
  git -C "$d" merge-base --is-ancestor "$TAG" "$commit" || {
    echo "$name: $commit does not descend from $TAG" >&2; exit 1; }
  local bad
  bad=$(git -C "$d" diff --name-status --no-renames "$TAG" "$commit" | awk '$1 != "M" && $1 != "A"')
  [ -z "$bad" ] || { echo "$name: only additions and modifications supported:" >&2; echo "$bad" >&2; exit 1; }
  git -C "$d" diff --name-only --no-renames "$TAG" "$commit" \
    | grep -vE '^(tests/|ci/|\.github/|README|docs/)' > "$work/$name.files" || true
  if grep -qx 'seahub/settings.py' "$work/$name.files"; then
    echo "$name: seahub/settings.py changed; not supported by the overlay" >&2; exit 1
  fi
  while read -r f; do
    mkdir -p "$out/$dest/$(dirname "$f")"
    git -C "$d" show "$commit:$f" > "$out/$dest/$f"
  done < "$work/$name.files"
  echo "$name $commit (upstream $TAG, $(wc -l < "$work/$name.files") files)" >> "$out/SOURCE"
}
take seahub "$SEAHUB_REPO" "$UPSTREAM_SEAHUB" "$sh_commit" seahub
take seafevents "$SEAFEVENTS_REPO" "$UPSTREAM_SEAFEVENTS" "$se_commit" seafevents
(cd "$out" && find seahub seafevents -type f | LC_ALL=C sort | xargs sha256sum > MANIFEST)
sha256sum "$out/MANIFEST" | cut -d' ' -f1
