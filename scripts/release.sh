#!/bin/bash
# Cut a signed, notarized release of the Mac app and its appcast <item> (ARCHITECTURE.md, "Updates").
# Runs on a Mac with Xcode, XcodeGen, a Developer ID Application identity, a notarytool keychain profile
# and Sparkle's EdDSA key in the login keychain. No secret is read from or written to this repository:
# every key is named by a parameter and stays in the keychain.
#
# Usage:
#   scripts/release.sh --notary-profile NAME --download-base URL [options]
#
#   --notary-profile NAME   notarytool keychain profile (xcrun notarytool store-credentials)   [$NOTARY_PROFILE]
#   --download-base URL     https URL the zip is served under; the item's enclosure is URL/<zip>  [$DOWNLOAD_BASE]
#   --sparkle-account NAME  keychain account of the EdDSA key (generate_keys --account; default: Sparkle's default) [$SPARKLE_ACCOUNT]
#   --team-id ID            team for exportArchive (default: the project's DEVELOPMENT_TEAM)     [$TEAM_ID]
#   --out DIR               output directory (default build/release, gitignored)                 [$OUT_DIR]
#   --remote NAME           remote whose main the commit must be on (default origin)             [$REMOTE]
#   --min-system VERSION    sparkle:minimumSystemVersion (default 26.0)                          [$MIN_SYSTEM]
#   --sign-update PATH      Sparkle's sign_update (default: from the SwiftPM artifacts of this build) [$SIGN_UPDATE]
#
# Refuses to run with a dirty tree or a commit that is not on <remote>/main. The build number is
# `git rev-list --count HEAD` and SeafileGitCommit the short sha, passed to xcodebuild (never edited by
# hand). Writes <out>/Seafile-<marketing>-<build>.zip, .item.xml and .sha256. The feed URL and public key
# come from Apple/Config/Signing.local.xcconfig (gitignored); a build without them has no updater.
set -euo pipefail

die() { echo "release: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }

NOTARY_PROFILE=${NOTARY_PROFILE:-}
DOWNLOAD_BASE=${DOWNLOAD_BASE:-}
SPARKLE_ACCOUNT=${SPARKLE_ACCOUNT:-}
TEAM_ID=${TEAM_ID:-}
OUT_DIR=${OUT_DIR:-}
REMOTE=${REMOTE:-origin}
MIN_SYSTEM=${MIN_SYSTEM:-26.0}
SIGN_UPDATE=${SIGN_UPDATE:-}
while [ $# -gt 0 ]; do
  case "$1" in
    --notary-profile) NOTARY_PROFILE=$2; shift 2 ;;
    --download-base) DOWNLOAD_BASE=$2; shift 2 ;;
    --sparkle-account) SPARKLE_ACCOUNT=$2; shift 2 ;;
    --team-id) TEAM_ID=$2; shift 2 ;;
    --out) OUT_DIR=$2; shift 2 ;;
    --remote) REMOTE=$2; shift 2 ;;
    --min-system) MIN_SYSTEM=$2; shift 2 ;;
    --sign-update) SIGN_UPDATE=$2; shift 2 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) die "unknown option $1 (--help)" ;;
  esac
done
[ -n "$NOTARY_PROFILE" ] || die "--notary-profile is required"
case "$DOWNLOAD_BASE" in https://*) ;; *) die "--download-base must be an https URL" ;; esac
DOWNLOAD_BASE=${DOWNLOAD_BASE%/}
[ "$(uname -s)" = Darwin ] || die "runs on a Mac"
for t in xcodebuild xcodegen ditto shasum /usr/libexec/PlistBuddy; do command -v "$t" >/dev/null || die "needs $t"; done

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
OUT_DIR=${OUT_DIR:-$root/build/release}

step "checking the tree"
[ -z "$(git status --porcelain)" ] || { git status --short; die "the tree is dirty: commit or stash first"; }
git fetch --quiet "$REMOTE" main
git merge-base --is-ancestor HEAD "$REMOTE/main" || die "HEAD $(git rev-parse --short HEAD) is not on $REMOTE/main: push it first"
build=$(git rev-list --count HEAD)
sha=$(git rev-parse --short=7 HEAD)
echo "commit $sha, build $build"

rm -rf "$OUT_DIR"; mkdir -p "$OUT_DIR"
archive="$OUT_DIR/Seafile.xcarchive"
export_dir="$OUT_DIR/export"
spm="$OUT_DIR/spm" # Sparkle's tools land in its artifacts

step "archive (Release)"
(cd Apple && xcodegen generate --quiet)
xcodebuild archive -project Apple/SeafileProvider.xcodeproj -scheme SeafileProvider -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$archive" -clonedSourcePackagesDirPath "$spm" \
  -allowProvisioningUpdates CURRENT_PROJECT_VERSION="$build" SEAFILE_GIT_COMMIT="$sha" > "$OUT_DIR/archive.log" 2>&1 \
  || { tail -40 "$OUT_DIR/archive.log"; die "archive failed (log: $OUT_DIR/archive.log)"; }

step "export (Developer ID, automatic signing)"
opts="$OUT_DIR/ExportOptions.plist"
/usr/libexec/PlistBuddy -c "Add :method string developer-id" -c "Add :signingStyle string automatic" "$opts" >/dev/null
[ -n "$TEAM_ID" ] && /usr/libexec/PlistBuddy -c "Add :teamID string $TEAM_ID" "$opts" >/dev/null
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$export_dir" -exportOptionsPlist "$opts" \
  -allowProvisioningUpdates > "$OUT_DIR/export.log" 2>&1 \
  || { tail -40 "$OUT_DIR/export.log"; die "export failed (log: $OUT_DIR/export.log)"; }
app="$export_dir/Seafile.app"
[ -d "$app" ] || die "no $app after export"

plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }
marketing=$(plist "$app" CFBundleShortVersionString)
[ "$(plist "$app" CFBundleVersion)" = "$build" ] || die "the app's CFBundleVersion is not $build"
[ "$(plist "$app" SeafileGitCommit)" = "$sha" ] || die "the app's SeafileGitCommit is not $sha"
for ext in "$app"/Contents/PlugIns/*.appex; do
  [ "$(plist "$ext" CFBundleVersion)" = "$build" ] || die "$(basename "$ext") has another CFBundleVersion"
done
feed=$(plist "$app" SUFeedURL); key=$(plist "$app" SUPublicEDKey)
case "$feed" in *.invalid/*|'') die "SUFeedURL is the placeholder: set FEED_URL in Apple/Config/Signing.local.xcconfig" ;; esac
[ -n "$key" ] || die "SUPublicEDKey is empty: set SPARKLE_PUBLIC_ED_KEY in Apple/Config/Signing.local.xcconfig"
echo "Seafile $marketing ($build, $sha); feed $feed"

step "notarize"
ditto -c -k --keepParent "$app" "$OUT_DIR/notarize.zip"
xcrun notarytool submit "$OUT_DIR/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json \
  > "$OUT_DIR/notary.json" || { cat "$OUT_DIR/notary.json"; die "notarytool failed"; }
status=$(plutil -extract status raw -o - "$OUT_DIR/notary.json" 2>/dev/null || echo "?")
[ "$status" = "Accepted" ] || { cat "$OUT_DIR/notary.json"; die "notarization: $status (xcrun notarytool log <id> --keychain-profile $NOTARY_PROFILE)"; }
rm -f "$OUT_DIR/notarize.zip"

step "staple and check"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute -vv "$app"
codesign --verify --deep --strict "$app"

step "zip"
name="Seafile-$marketing-$build.zip"
zip="$OUT_DIR/$name"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$zip"
length=$(stat -f %z "$zip")
digest=$(shasum -a 256 "$zip" | cut -d' ' -f1)
echo "$digest  $name" > "$OUT_DIR/$name.sha256"

step "EdDSA signature"
if [ -z "$SIGN_UPDATE" ]; then
  SIGN_UPDATE="$spm/artifacts/sparkle/Sparkle/bin/sign_update"
fi
[ -x "$SIGN_UPDATE" ] || die "no sign_update at $SIGN_UPDATE (--sign-update)"
account=(); [ -n "$SPARKLE_ACCOUNT" ] && account=(--account "$SPARKLE_ACCOUNT")
# the keychain's key must be the one the app checks with (SUPublicEDKey), or no Mac would install it
generate_keys="$(dirname "$SIGN_UPDATE")/generate_keys"
[ -x "$generate_keys" ] || die "no generate_keys beside sign_update"
[ "$("$generate_keys" -p ${account[@]+"${account[@]}"})" = "$key" ] || die "the keychain's EdDSA public key is not the app's SUPublicEDKey"
sig=$("$SIGN_UPDATE" -p ${account[@]+"${account[@]}"} "$zip")
[ -n "$sig" ] || die "sign_update printed no signature"
"$SIGN_UPDATE" --verify ${account[@]+"${account[@]}"} "$zip" "$sig" >/dev/null || die "sign_update --verify failed"

step "appcast item"
item="$OUT_DIR/$name.item.xml"
cat > "$item" <<EOF
<item xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:seafile="https://github.com/tjfontaine/seafile-provider/appcast">
  <title>Version $marketing ($build)</title>
  <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
  <sparkle:version>$build</sparkle:version>
  <sparkle:shortVersionString>$marketing</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>$MIN_SYSTEM</sparkle:minimumSystemVersion>
  <seafile:commit>$sha</seafile:commit>
  <seafile:sha256>$digest</seafile:sha256>
  <enclosure url="$DOWNLOAD_BASE/$name" length="$length" type="application/octet-stream" sparkle:edSignature="$sig"/>
</item>
EOF
if command -v xmllint >/dev/null; then xmllint --noout "$item" || die "the item is not well-formed XML"; fi

step "done"
echo "zip:    $zip"
echo "item:   $item"
echo "sha256: $digest"
echo "Tag it once published: git tag -a app-v$marketing-$build -m 'Seafile $marketing ($build)' $sha && git push $REMOTE app-v$marketing-$build"
