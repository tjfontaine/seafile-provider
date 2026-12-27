# Performance & FUSE Findings

Measured on Seafile CE 13.0.32 running on our QNAP TS-932PX NAS (4x ARM Cortex-A57, 16 GB RAM, 8 GiB ZFS ARC, 5-HDD raidz2 with ARMv8 AES-GCM acceleration — see [tjfontaine/ts932px-linux](https://github.com/tjfontaine/ts932px-linux)).

## Why Stock `seaf-fuse` Was Slow (10–30 MB/s)

Measured throughput reading large files through `seaf-fuse`:
- **Cold (from HDDs):** 10–16 MB/s (1.9–2.3 CPU cores busy)
- **Warm (100% in ZFS ARC, 0 misses):** 19–30 MB/s (2.3–2.7 CPU cores busy)
- **Direct block-store read on the same pool:** 160–345 MB/s cold, ~2 GB/s from ARC

Inspecting `fuse/seaf-fuse.c` and `fuse/file.c` explained the gap. Because `seaf-fuse` links `libfuse 2.9.9`, every kernel read is capped at **128 KiB** (no `max_pages` negotiation). On *every single 128 KiB request*, `seaf_fuse_read()`:
1. Queries MariaDB (~3.5 queries per request: 1,776 queries for 512 requests / 64 MiB).
2. Walks the path from the library root, reading, inflating, and JSON-parsing every directory's fs object (no cache).
3. Reads, inflates, and parses the file's block list (commit/fs caches are disabled or commented out).
4. `stat()`s every block from block 0 up to the target offset (`O(block index)` — deeper offsets get progressively slower).
5. Opens the 8 MiB block, allocates `offset - block_start`, and **reads and discards** all preceding bytes instead of seeking.

Measured via `/proc/<pid>/io`, this produced **32.6x–33.5x read amplification** (14.8 TB read from disk to deliver 0.44 TB to the kernel). Mount options (`kernel_cache`, `read_ahead_kb`, `-s`) cannot fix it because the cost is inside the daemon.

## Replacing `seaf-fuse` with a Read-Only Go FUSE (`sfro`)

We prototyped a minimal read-only Go FUSE daemon (`go-fuse v2`, mounted directly on the host with `O_RDONLY` and `DirectMount`):
- Fixes each library to a commit ID (`repo_id:commit_id`) and caches immutable content-addressed fs objects in memory.
- Loads a file's block list and cumulative offsets once on `open()`, then uses binary search + `pread()` for exact byte ranges.
- Negotiates **1 MiB FUSE requests** and sets `FOPEN_KEEP_CACHE`, with optional `fadvise(WILLNEED)` prefetching.
- Lets the Seafile container drop `SYS_ADMIN` and `/dev/fuse`.

### Measured Speedup
| Path | Cold (HDD) | Warm (ZFS ARC) | Page Cache | CPU |
| --- | --- | --- | --- | --- |
| Stock `seaf-fuse` | 10–16 MB/s | 19–30 MB/s | — | 1.9–2.7 cores |
| Read-only Go FUSE (`sfro`) | **105–310 MB/s** | **590–620 MB/s** | **2.3 GB/s** | 0.3–1.2 cores |
