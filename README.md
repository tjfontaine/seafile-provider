# seafile-provider

A native macOS client for [Seafile](https://www.seafile.com/), built on Apple's File Provider framework.
Your Seafile libraries show up in Finder under Locations, like iCloud Drive: files download when you open
them, can be kept on the Mac, and changes sync both ways.

This is a personal project, not affiliated with Seafile Ltd. It is young: the core is tested against a real
Seafile server on every change, and the macOS side is being brought up now. Expect rough edges.

## Features

- **Finder integration** through `NSFileProviderReplicatedExtension`: one Finder location per account, files
  on demand, Spotlight, Quick Look, Recents, thumbnails from the server.
- **Read and write**: create, edit, rename, move and delete files and folders; new top-level folders become
  libraries.
- **Never loses work**: every write is journaled and checked against the server after a crash or a dropped
  connection; conflicting edits keep both copies (`Report (MacBook, 17 Dec 3.04 pm).pdf`); deletes go to the
  library trash and are refused if the file changed on the server.
- **Fast transfers**: parallel block downloads, partial reads (video scrubbing without downloading the whole
  file), block-level deduplicated uploads for large files (a re-sent upload skips what the server has).
- **Keep downloaded / allow removing download** from Finder's context menu; libraries list lazily, pinned
  folders eagerly (macOS 27 namespace policy).
- **Near-instant updates** when the server runs Seafile's notification server, polling otherwise.
- **Two addresses per account**: a primary URL and an optional alternate (for example a LAN name and a VPN
  name); the client picks whichever answers and says which route it is using.
- **Menu-bar app**: status line, a "Needs a look" list (kept copies, refused deletes, failing uploads,
  encrypted libraries), sync now, diagnostics report.
- **Sign-in** with password or single sign-on (Seafile's client SSO in a system browser sheet); tokens in the
  keychain.
- **Import into Seafile**: copy a local folder into a library (also from Finder's Services menu); resumable,
  skips what's already there, never overwrites.
- **Server search** from Finder and Spotlight (macOS 26+).

Not supported: encrypted libraries (open them in the browser), Seafile's file locking, sharing links from Finder
(planned).

## Requirements

- macOS 26 or later (Apple silicon); the macOS 27 namespace policy applies on 27 only. Xcode 27 to build.
- A Seafile server (developed against Seafile 13 Community Edition). No server changes are required; see
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#optional-server-side-improvements) for optional improvements.

## Build

See [BUILDING.md](BUILDING.md). In short: `swift test` for the core (macOS or Linux), then
`open Apple/SeafileProvider.xcodeproj` and build the `SeafileProvider` scheme in Xcode with your team id set in
`Apple/Config/Signing.local.xcconfig`.

## Test

```sh
swift test                                    # unit tests (Linux or macOS)
scratch/scratch.sh up                         # throwaway Seafile in Docker on 127.0.0.1
eval "$(scratch/scratch.sh env)"; swift test  # adds the integration tests
scratch/scratch.sh down                       # remove it and its data
```

`scratch.sh up --fork` runs the forked server the client is built for instead (built from the public forks; runs on
Apple Silicon), and `up --throttle` slows uploads so one can be cancelled mid-flight. See
[BUILDING.md](BUILDING.md#the-forked-server).

The integration tests refuse any server that is not on 127.0.0.1. Never point them at a server with real data.

### UI previews

Every window has SwiftUI previews (open a view file in Xcode and show the canvas) that need no server, keychain or
File Provider domain. They run on sample scenarios in `Apple/App/Previews/PreviewData.swift`: first launch, two
healthy accounts, setup still to do, everything going wrong, long names and many rows. A preview model
(`AppModel(preview:)`, DEBUG only) holds only that state. Its actions do nothing, and the wording comes from the real
code. Use the canvas's Variants control for dark mode and increased contrast.

## Architecture

SeafileCore (platform-neutral Swift, tested on Linux) makes every decision: protocols, tree diffs, stable item
identity, the write journal, conflict handling, change watching. The extension and app are thin glue.

- **[NARRATIVE.md](NARRATIVE.md)** — What we built, why we built it, and how the client and backend forks fit together.
- **[knowledge/](knowledge/README.md)** — Distilled notes (CC0-1.0) on backend forks, server hardening, `seaf-fuse` vs. `sfro` performance, and Apple File Provider lessons.
- **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)** — `SeafileCore` design decisions and security model.
- **[AGENTS.md](AGENTS.md)** — Operating principles for AI agents maintaining this stack.
- Related repos: [tjfontaine/seafile-server](https://github.com/tjfontaine/seafile-server) (hardened backend fork) and [tjfontaine/ts932px-linux](https://github.com/tjfontaine/ts932px-linux) (the mainline Linux + ZFS NAS this runs on).

## Security

Tokens are kept only in the keychain; passwords are never stored; HTTPS is required unless you opt in to plain
HTTP; the app and extensions are sandboxed with minimal entitlements. To report a security problem, please open
a GitHub security advisory on this repository rather than a public issue.

## License

Code is MIT (see [LICENSE](LICENSE)). All documentation in `knowledge/` and `NARRATIVE.md` is dedicated to the public domain under **CC0-1.0**.
