#!/bin/bash
# Archive and export (or upload) App Store / TestFlight builds for iOS/iPadOS and macOS.
#
# Uses SeafileProvider-iOS (universal iPhone + iPad .ipa) and SeafileProvider-MacAppStore (macOS .pkg,
# sandboxed without Sparkle or its Mach lookup exception). The Developer ID + Sparkle Mac release flow
# stays in scripts/release.sh.
#
# Usage:
#   scripts/release-testflight.sh [options]
#
#   --platform NAME   ios | macos | all (default: all)
#   --upload          upload to App Store Connect instead of exporting locally
#   --team-id ID      team for exportArchive (default: project's DEVELOPMENT_TEAM)
#   --out DIR         output directory (default: build/testflight, gitignored)
#   --allow-dirty     allow archiving with uncommitted changes (for local smoke tests)
set -euo pipefail

die() { echo "release-testflight: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }

PLATFORM=${PLATFORM:-all}
UPLOAD=0
TEAM_ID=${TEAM_ID:-}
OUT_DIR=${OUT_DIR:-}
ALLOW_DIRTY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --platform) PLATFORM=$2; shift 2 ;;
    --upload) UPLOAD=1; shift ;;
    --team-id) TEAM_ID=$2; shift 2 ;;
    --out) OUT_DIR=$2; shift 2 ;;
    --allow-dirty) ALLOW_DIRTY=1; shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) die "unknown option $1 (--help)" ;;
  esac
done

case "$PLATFORM" in
  ios|macos|all) ;;
  *) die "--platform must be ios, macos, or all" ;;
esac

[ "$(uname -s)" = Darwin ] || die "runs on a Mac"
for t in xcodebuild xcodegen /usr/libexec/PlistBuddy; do
  command -v "$t" >/dev/null || die "needs $t"
done

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
OUT_DIR=${OUT_DIR:-$root/build/testflight}

step "checking the tree"
if [ "$ALLOW_DIRTY" -eq 0 ] && [ -n "$(git status --porcelain)" ]; then
  git status --short
  die "the tree is dirty: commit, stash, or pass --allow-dirty"
fi
build=$(git rev-list --count HEAD)
sha=$(git rev-parse --short=7 HEAD)
echo "commit $sha, build $build, platform $PLATFORM, upload=$UPLOAD"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

step "generating Xcode project"
(cd Apple && xcodegen generate --quiet)

archive_and_export() {
  local label="$1"
  local scheme="$2"
  local destination="$3"
  local archive="$OUT_DIR/Seafile-$label.xcarchive"
  local export_dir="$OUT_DIR/export-$label"
  local opts="$OUT_DIR/ExportOptions-$label.plist"
  local mode="export"
  [ "$UPLOAD" -eq 1 ] && mode="upload"

  step "archive $label ($scheme, Release)"
  xcodebuild archive \
    -project Apple/SeafileProvider.xcodeproj \
    -scheme "$scheme" \
    -configuration Release \
    -destination "$destination" \
    -archivePath "$archive" \
    -allowProvisioningUpdates \
    CURRENT_PROJECT_VERSION="$build" \
    SEAFILE_GIT_COMMIT="$sha" \
    > "$OUT_DIR/archive-$label.log" 2>&1 \
    || { tail -40 "$OUT_DIR/archive-$label.log"; die "archive $label failed (log: $OUT_DIR/archive-$label.log)"; }

  step "verify embedded extensions ($label)"
  if [ "$label" = "iOS" ]; then
    for ext in SeafileFileProvider.appex SeafileActions.appex SeafileShare.appex SeafileWidgets.appex; do
      [ -d "$archive/Products/Applications/Seafile.app/PlugIns/$ext" ] || die "missing embedded $ext in $label archive"
    done
  else
    for ext in SeafileFileProvider.appex SeafileActions.appex SeafileShare.appex; do
      [ -d "$archive/Products/Applications/Seafile.app/Contents/PlugIns/$ext" ] || die "missing embedded $ext in $label archive"
    done
  fi

  step "$mode $label (app-store-connect, automatic signing)"
  /usr/libexec/PlistBuddy \
    -c "Add :method string app-store-connect" \
    -c "Add :signingStyle string automatic" \
    -c "Add :destination string $mode" \
    "$opts" >/dev/null
  if [ -n "$TEAM_ID" ]; then
    /usr/libexec/PlistBuddy -c "Add :teamID string $TEAM_ID" "$opts" >/dev/null
  fi
  xcodebuild -exportArchive \
    -archivePath "$archive" \
    -exportPath "$export_dir" \
    -exportOptionsPlist "$opts" \
    -allowProvisioningUpdates \
    > "$OUT_DIR/export-$label.log" 2>&1 \
    || { tail -40 "$OUT_DIR/export-$label.log"; die "$mode $label failed (log: $OUT_DIR/export-$label.log)"; }

  echo "done: $label ($export_dir)"
}

if [ "$PLATFORM" = "ios" ] || [ "$PLATFORM" = "all" ]; then
  archive_and_export "iOS" "SeafileProvider-iOS" "generic/platform=iOS"
fi
if [ "$PLATFORM" = "macos" ] || [ "$PLATFORM" = "all" ]; then
  archive_and_export "macOS" "SeafileProvider-MacAppStore" "generic/platform=macOS"
fi
