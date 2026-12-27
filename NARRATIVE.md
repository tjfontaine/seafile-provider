# A native Apple File Provider and hardened backend for Seafile

*Note: This document, like much of the work in this repository, was written with AI. Every benchmark, failure mode, and fix described here was measured against a real Seafile 13 CE server and a real macOS File Provider client.*

## What we built and why

I wanted a self-hosted replacement for iCloud Drive and Dropbox that works like a native Mac citizen. Finder should show my libraries under Locations, download files on demand, support Spotlight and Quick Look, handle large media dumps without choking, and never lose work when a connection drops or two devices edit the same file.

Seafile's storage model is solid: content-addressed blocks, deduplication, and clean version history. The gaps were on both ends of the wire. On macOS, I wanted a native `NSFileProviderReplicatedExtension` client written in Swift with a platform-neutral core (`SeafileCore`) that can be tested on Linux against a real Seafile container on every change. On the server side, once we started measuring real workloads and auditing the Go fileserver and Seahub code, we found integrity, security, and performance gaps that were worth fixing properly in public forks.

This stack runs on a QNAP TS-932PX NAS running our own mainline Linux 7.x + native ZFS + immutable A/B root OS, documented separately in [tjfontaine/ts932px-linux](https://github.com/tjfontaine/ts932px-linux).

## Open knowledge and open tooling

Like `ts932px-linux`, the goal of publishing the documentation in `knowledge/` and this write-up is open knowledge and open tooling. All documentation in `knowledge/` and `NARRATIVE.md` is dedicated to the public domain under CC0-1.0 (the Swift codebase remains MIT, and the server forks keep their upstream licenses). Even if you never run my client or my Docker images, the protocol findings, File Provider edge cases, and Seafile server audit notes are yours to use or feed to your own agent.

## The client: native Apple File Provider (`seafile-provider`)

`SeafileCore` is platform-neutral Swift that owns all sync logic: Seafile APIs, tree diffs, stable item identity, the write journal, conflict handling, and change watching. The macOS app and File Provider extension are thin glue around it. That split lets an agent run the full unit and integration test suite on Linux against a throwaway local Seafile server (`scratch/scratch.sh up`) before anything ever touches a Mac.

Key behaviors we built into the client:

- Every write is journaled locally and checked against the server after a crash or dropped connection. Conflicting edits keep both copies with a clear filename suffix. Deletes go to library trash and are refused if the file changed on the server.
- Large files use parallel block downloads, partial range reads (so video scrubbing works without downloading the whole file), and block-level deduplicated uploads.
- On macOS 27, libraries list lazily while pinned folders stay eager.
- Two server addresses per account (such as a LAN address and a VPN address) let the client pick whichever responds.

## The backend: why we forked `seafile-server`, `seahub`, and `seafevents`

The client works against stock Seafile 13 CE, but auditing and benchmarking the server uncovered several things worth fixing in our public forks (`tjfontaine/seafile-server`, `tjfontaine/seahub`, `tjfontaine/seafevents`, branch `house/13.0.32`):

1. **Server-side stable file IDs (`seahub` + `seafevents`):** File Provider works much better when the server tracks stable item identity across renames and moves. We added an ID engine in `seafevents` that diffs commits and updates Seahub's existing `tags_fileuuidmap` table transactionally under a per-library MySQL `GET_LOCK`, plus an online resumable backfill tool (which backfilled 11 libraries and 11,901 distinct IDs in 63 seconds) and change-log endpoints in Seahub. Along the way we fixed upstream case-collation bugs in `change_file_path.py` where renaming `/Pictures` also moved rows for `/pictures`.
2. **Content-hash verification on sync uploads (`seafile-server`):** Stock Seafile's sync protocol (`PUT /repo/<id>/block/<id>`, `recv-fs`, `PUT /commit/<id>`) never hashed uploaded bytes against their content ID, and skipped writes if an ID already existed. We proved on a scratch server that uploading 1 MiB of zeros under a block ID permanently poisoned that block even after uploading the real bytes later. Patch 0009 closes that gap.
3. **Token revocation TTL (`seafile-server`):** The Go fileserver cached sync tokens and permission checks for 7,200 seconds with no invalidation when Seahub revoked a token or made a library read-only. Patch 0010 bounds that to 60 seconds.
4. **Go fileserver memory and GC tuning:** Running the Go fileserver with aggressive GC settings (`GOGC=400`) caused an OOM kill under heavy uploads. Switching to `GOMEMLIMIT=1GiB` inside a 3 GB container memory cap stabilized memory use.
5. **Why `seaf-fuse` was slow (32.6x read amplification):** Measuring `seaf-fuse` on the NAS showed only 10 to 16 MB/s cold and 19 to 30 MB/s even when every byte was in ZFS ARC. Reading `fuse/seaf-fuse.c` showed why: for every 128 KiB libfuse-2 request, it ran ~3.5 MariaDB queries, re-parsed the directory tree, `stat()`ed every prior block, and read-and-discarded every byte from the start of the 8 MiB block up to the requested offset. A small read-only Go FUSE daemon (`sfro`) using 1 MiB requests, cached immutable fs objects, and `pread()` jumped to 105 to 310 MB/s cold and 590 to 620 MB/s from ARC.

## Where to look

- `knowledge/` has the distilled notes on backend forks, server hardening, `seaf-fuse` vs. `sfro` performance, and Apple File Provider lessons.
- `docs/ARCHITECTURE.md` covers `SeafileCore` and the client security model.
- `AGENTS.md` lists the operating rules for agents working across the client and server forks.
- [tjfontaine/ts932px-linux](https://github.com/tjfontaine/ts932px-linux) documents the underlying mainline Linux + ZFS NAS hardware and OS stack.
