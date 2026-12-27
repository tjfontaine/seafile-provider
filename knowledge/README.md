# Seafile Provider & Backend Knowledge Base

All documentation in `knowledge/` and `../NARRATIVE.md` is dedicated to the public domain under **CC0-1.0**.

## Documents

1. **[Backend Forks: Stable File IDs](backend-forks.md)** — How `tjfontaine/seahub` and `tjfontaine/seafevents` add transactional server-side stable file IDs, change-log endpoints, and upstream case-collation fixes.
2. **[Server Hardening Audit](server-hardening.md)** — Measured integrity, revocation, durability, and observability findings in Seafile 13 CE and the fixes in `tjfontaine/seafile-server`.
3. **[Performance & FUSE](performance-and-fuse.md)** — Why stock `seaf-fuse` hits 32.6x read amplification (10–30 MB/s), Go fileserver GC/OOM tuning, and how a read-only Go FUSE (`sfro`) reaches 105–310 MB/s cold and 590–620 MB/s from ZFS ARC.
4. **[Apple File Provider Lessons](apple-file-provider.md)** — Architecture split (`SeafileCore` vs. Apple glue), macOS 26/27 `NSFileProviderReplicatedExtension` behaviors, and testing strategy.

## Related Repositories

- **[tjfontaine/seafile-server](https://github.com/tjfontaine/seafile-server)** — Hardened Go fileserver fork (`house/13.0.32`).
- **[tjfontaine/ts932px-linux](https://github.com/tjfontaine/ts932px-linux)** — The mainline Linux 7.x + native ZFS + immutable A/B root OS running on the QNAP TS-932PX NAS that hosts this Seafile stack.
