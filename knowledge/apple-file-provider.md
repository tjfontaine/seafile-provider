# Apple File Provider Lessons

Architectural lessons from building a native macOS 26/27 `NSFileProviderReplicatedExtension` client for Seafile (`seafile-provider`).

## Keep Sync Logic Platform-Neutral (`SeafileCore`)
- Put all protocol handling, tree diffing, stable item identity, write journaling, conflict resolution, and change watching in a pure Swift package (`SeafileCore`) that builds and runs on Linux.
- Keep the macOS app and File Provider extension as thin glue over `SeafileCore`.
- **Why this pays off:** An agent can run `swift test` and full Docker integration tests (`scratch/scratch.sh up`) on Linux in seconds on every change, catching protocol and state-machine bugs before anything ever runs on a Mac.

## Data-Safety Invariants
- **Write journal:** Every local write is journaled and reconciled against the server after a crash or dropped connection.
- **Conflict preservation:** Conflicting edits never overwrite silently; both copies are kept with a human-readable conflict suffix (`Report (MacBook, 17 Dec 3.04 pm).pdf`).
- **Safe deletes:** Deletes move items to the library trash and are refused if the server version changed since the client last saw it.
- **Guardrails on integration tests:** Integration tests refuse any server not bound to `127.0.0.1` so a test run can never touch a production library.

## Transfers & macOS 27 Namespace Policy
- **Parallel block downloads & partial reads:** Supports range reads so video scrubbing in Quick Look / Finder works without materializing the entire file.
- **Block-level deduplicated uploads:** Re-sending or resuming a large upload skips blocks the server already has.
- **Lazy vs. eager enumeration:** On macOS 27, libraries enumerate lazily while pinned ("Keep Downloaded") folders enumerate eagerly.
- **Dual-endpoint accounts:** Supporting a primary URL and an alternate URL (e.g. LAN + VPN) lets the client automatically pick the working route without user intervention.
- **SwiftUI previews without live dependencies:** A `DEBUG`-only `AppModel(preview:)` drives every window state (first launch, healthy accounts, conflicts, errors) with zero server, keychain, or File Provider domain setup.
