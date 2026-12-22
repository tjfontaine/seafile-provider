#!/bin/bash
# The shared project already exists. Supply only per-build settings.
set -euo pipefail
export LC_ALL=C
fail() { echo "Xcode Cloud: invalid $1" >&2; exit 1; }
team_id=${TEAM_ID:-${DEVELOPMENT_TEAM:-${CI_TEAM_ID:-}}}
[[ $team_id =~ ^[A-Z0-9]{10}$ && $team_id != XXXXXXXXXX ]] || fail "TEAM_ID (set 10-char Apple Developer Team ID in workflow Environment; CI_TEAM_ID is a UUID)"
[[ ${CI_BUNDLE_ID:-} =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ && $CI_BUNDLE_ID != org.example.seafile-provider ]] || fail CI_BUNDLE_ID
[[ ${CI_BUILD_NUMBER:-} =~ ^[1-9][0-9]*$ ]] || fail CI_BUILD_NUMBER
[[ ${CI_COMMIT:-} =~ ^[a-fA-F0-9]{40}$ ]] || fail CI_COMMIT
set -C # never overwrite local signing settings
cat > "${CI_PRIMARY_REPOSITORY_PATH:?}/Apple/Config/Signing.local.xcconfig" <<EOF
TEAM_ID = $team_id
BUNDLE_PREFIX = $CI_BUNDLE_ID
SEAFILE_BUILD_NUMBER = $CI_BUILD_NUMBER
SEAFILE_GIT_COMMIT = ${CI_COMMIT:0:7}
EOF
