# AGENTS.md

Operating principles for AI agents maintaining `seafile-provider` and its coordinated Seafile backend forks (`tjfontaine/seafile-server`, `tjfontaine/seahub`, `tjfontaine/seafevents`).

## Mission & Boundary

1. **Open knowledge and open tooling first.** Keep `knowledge/` and `docs/` updated with measured findings, protocol quirks, and refuted hypotheses so any human or agent can reproduce or build on this work.
2. **Keep this repo generic and public-safe.** Never commit private domains, house IPs, Tailscale addresses, credentials, personal library names, or user accounts. Run `./scripts/leak-check` before every commit.

## Development & Verification Discipline

3. **Keep `SeafileCore` platform-neutral and Linux-testable.** All sync, diff, identity, journal, and conflict logic belongs in `SeafileCore` so `swift test` and Docker integration tests (`scratch/scratch.sh`) run fast on Linux before macOS/Xcode verification.
4. **Never point integration tests at a real server.** Integration tests must only run against throwaway `127.0.0.1` scratch containers (`scratch/scratch.sh up`).
5. **Judge performance changes on measured benchmarks.** iCloud Drive and Dropbox are the floor for large folder dumps. Separate what is measured from what is read in source or hypothesized.
6. **Never lose user data.** Writes must be journaled and verified against the server; conflicts must keep both copies; deletes must go to library trash and be refused if the server version changed.
7. **Coordinate client and backend fork changes cleanly.** Keep `seafile-provider` compatible with stock Seafile 13 CE while auto-detecting fork capabilities (such as `features: ["file-id"]` in `api2/server-info`).
8. **Separate app and OS concerns.** Underlying NAS hardware, mainline Linux kernel, ZFS, and immutable A/B root OS work belongs in [tjfontaine/ts932px-linux](https://github.com/tjfontaine/ts932px-linux), not here.
