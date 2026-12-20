# Building

## SeafileCore (any platform)

Swift 6 toolchain with zlib and SQLite development headers (`zlib1g-dev libsqlite3-dev` on Debian/Ubuntu;
included with Xcode on macOS).

```sh
swift build
swift test
```

### Integration tests

They run against a throwaway Seafile in Docker, published on 127.0.0.1 only, with random credentials written to
`~/.config/seafile-scratch/env` (mode 600):

```sh
scratch/scratch.sh up          # first start takes a few minutes
eval "$(scratch/scratch.sh env)"
swift test                     # unit + integration
scratch/scratch.sh stop        # keep data for next time, or:
scratch/scratch.sh down        # delete containers, volumes and the env file
```

`scratch.sh up --notify` also runs Seafile's notification server (remembered until `up --no-notify`), which
enables the push test. A test of the optional version-checked update (see ARCHITECTURE.md) runs only with
`SEAFILE_TEST_EXPECTED_FILE_ID=1` against a fileserver that has it; `scratch.sh env` exports it when the fork is
selected.

`DOCKER="docker"` overrides the default `sudo docker` if your user can talk to Docker directly.

#### The forked server

The client is built for Seafile 13.0.32 with three public forks: the Go fileserver
([tjfontaine/seafile-server](https://github.com/tjfontaine/seafile-server), tag `house-13.0.32-0010`: version-checked
updates, block and commit verification on the sync protocol, sync-token expiry) and Seahub and seafevents
([tjfontaine/seahub](https://github.com/tjfontaine/seahub), [tjfontaine/seafevents](https://github.com/tjfontaine/seafevents):
stable file ids and their change log). `up --fork` runs that server instead of stock, as a separate instance
(own volumes and secrets in `~/.config/seafile-scratch/fork.env`, port 8092):

```sh
scratch/scratch.sh up --fork   # first time: builds the image from the public sources (a few minutes)
eval "$(scratch/scratch.sh env)"
swift test
scratch/scratch.sh up --stock  # back to the stock instance; stop/down/env/logs act on the one selected
```

`scratch/fork/Dockerfile` builds the fileserver from the tag (checked against its commit) for the host's
architecture, so it runs natively on Apple Silicon, and lays the Seahub/seafevents files the fork commits change
over the pinned `seafile-mc` image (`fork/make-overlay.sh`, checked against a pinned MANIFEST hash).
`compose.fork.yaml` turns on `ENABLE_FILE_ID`. The build needs network access to Docker Hub and GitHub.

#### Holding an upload in flight

`up --throttle` puts a TCP proxy (toxiproxy) in front of the published port and limits uploads (client to server)
to `SCRATCH_UPLOAD_KBPS` KB/s, default 256, so a 20 MB upload takes over a minute: long enough to cancel, delete
or quit during it. Downloads are not limited. Remembered per instance until `up --no-throttle`: `up --fork
--throttle` slows the fork and leaves the stock instance as it was.
`SCRATCH_UPLOAD_KBPS=64 scratch/scratch.sh up` changes the rate. (nginx's `limit_rate` limits only responses, so
it can't slow an upload.)

### Type-checking the Apple sources on Linux

On Linux, `swift build` also compiles `Apple/` against `Apple/Stubs` (AppleStubs), signature-only stand-ins for
the Apple frameworks. This catches Swift and concurrency errors in the app and extension without a Mac. It does
not prove the code matches Apple's SDK; the Xcode build does.

## The Mac app

Requirements: macOS 26.6+ to run Xcode 27; macOS 27 to run the app. An Apple Developer team (File Provider
extensions must be signed for the system to load them).

1. `brew install xcodegen`
2. Create `Apple/Config/Signing.local.xcconfig` (gitignored) with `TEAM_ID = <your team id>` and
   `BUNDLE_PREFIX = <a reverse-DNS prefix you control>`. The App Group and keychain group are derived from these.
3. `cd Apple && xcodegen generate && open SeafileProvider.xcodeproj`
4. Build and run the `SeafileProvider` scheme. The app appears in the menu bar; choose "Set up…".
5. Finder shows the account under Locations once sign-in finishes.

Updates (Sparkle, see ARCHITECTURE.md › Updates) are off in a build from the repository: its feed URLs and
EdDSA public key are placeholders in `Apple/Config/Updates.xcconfig`. To build one that updates itself, add to
`Signing.local.xcconfig` (write `https:/$()/` for `https://`: `//` starts an xcconfig comment):

```
FEED_URL = https:/$()/<host>/<path>/stable/appcast.xml
BETA_FEED_URL = https:/$()/<host>/<path>/beta/appcast.xml
SPARKLE_PUBLIC_ED_KEY = <the base64 key Sparkle's generate_keys prints>
```

A Mac follows the stable feed unless `defaults write <bundle id> SeafileUpdateChannel beta` puts it on beta.

### Releasing

`scripts/release.sh --notary-profile <notarytool profile> --download-base https://<host>/<path>/beta` builds
the commit at HEAD (clean, and on `origin/main`) into a notarized, stapled, EdDSA-signed zip and its appcast
`<item>` under `build/release/`. `--help` lists the other parameters (Sparkle key account, team, output). It needs
a Developer ID Application identity, a `notarytool store-credentials` profile and the EdDSA key in the login
keychain; nothing secret is read from the repository. Check the result on any machine with
`scripts/verify-release.py <zip> <item> --public-key <key> --current-feed <appcast.xml>` (needs Python's
`cryptography`; tests: `python3 -m unittest discover -s scripts/tests`).

Unit tests for the shared module: `xcodebuild test -project Apple/SeafileProvider.xcodeproj -scheme SeafileProvider`.

CI builds unsigned (`CODE_SIGNING_ALLOWED=NO`), which checks that everything compiles but cannot load the
extension. To debug the extension, attach to `SeafileFileProvider` in Xcode, and use
`log stream --predicate 'subsystem == "org.example.seafile-provider"'`.

Resetting during development: remove the account in Settings (this removes the File Provider domain), or
`fileproviderctl` for low-level inspection.

## The iOS & iPadOS app

Requirements: Xcode 27, iOS/iPadOS 26.0+ simulator or device. For signed device/simulator runs with a real
File Provider extension, register the App Group `group.<BUNDLE_PREFIX>` and keychain access group in your
Apple Developer team (configured via `APP_GROUP_ID[sdk=iphone*] = group.$(BUNDLE_PREFIX)` in
`Apple/Config/Signing.xcconfig`).

1. `cd Apple && xcodegen generate && open SeafileProvider.xcodeproj`
2. Select the `SeafileProvider-iOS` scheme and an iPhone or iPad destination.
3. Build and run. After signing in, open the **Files** app and enable **Seafile** under **Browse › ⋯ › Edit**.

Unsigned build check (compiles without provisioning):

```sh
xcodebuild test -project Apple/SeafileProvider.xcodeproj -scheme SeafileProvider-iOS \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' CODE_SIGNING_ALLOWED=NO
```

Note: bulk folder Import, macOS Login Items, Sparkle self-updates, `NSFileProviderSearching`, and
`NSFileProviderPartialContentFetching` are macOS-only in v1. On iOS/iPadOS, removing an account uses
`.removeAll` (there is no `.preserveDirtyUserData` on iOS).
