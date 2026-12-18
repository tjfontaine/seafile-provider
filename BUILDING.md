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
`SEAFILE_TEST_EXPECTED_FILE_ID=1` against a fileserver that has it.

`DOCKER="docker"` overrides the default `sudo docker` if your user can talk to Docker directly.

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

Unit tests for the shared module: `xcodebuild test -project Apple/SeafileProvider.xcodeproj -scheme SeafileProvider`.

CI builds unsigned (`CODE_SIGNING_ALLOWED=NO`), which checks that everything compiles but cannot load the
extension. To debug the extension, attach to `SeafileFileProvider` in Xcode, and use
`log stream --predicate 'subsystem == "org.example.seafile-provider"'`.

Resetting during development: remove the account in Settings (this removes the File Provider domain), or
`fileproviderctl` for low-level inspection.
