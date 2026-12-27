# Seafile Server Hardening Audit

Measured audit of Seafile CE 13.0.32 (`haiwen/seafile-server` `v13.0.32-server`), with fixes maintained in `tjfontaine/seafile-server` (branch `house/13.0.32`).

## Key Findings (Measured on Scratch Seafile 13.0.32)

### 1. Sync Protocol Uploads Never Verified Content Hashes (Fixed: Patch 0009)
- **What we found:** Stock Seafile's web upload paths (`upload-api`, `update-api`) and `upload-raw-blks-api` compute or verify SHA-1 IDs. However, the sync protocol paths (`PUT /repo/<id>/block/<id>`, `recv-fs`, and `PUT /commit/<id>`) streamed bytes to disk under the client-supplied ID without hashing the body.
- **Why it mattered:** Writes skip any object ID that already exists on disk. On a scratch server, uploading 1 MiB of zeros under block ID `X`, then uploading the real bytes under `X`, caused the second write to be silently skipped — and downloads kept returning 1 MiB of zeros with HTTP 200 permanently.
- **Fix:** Patch 0009 verifies block/object hashes on sync upload.

### 2. Revoked Sync Tokens Worked for Up to 2 Hours (Fixed: Patch 0010)
- **What we found:** The Go fileserver cached sync-token and permission checks for `7200 s` with no invalidation when Seahub revoked a token, removed a share, or changed a library to read-only.
- **Fix:** Patch 0010 bounds cache TTL so revoked tokens stop working within 60 seconds.

### 3. `commit-blocks` Trusted Client-Supplied `file_size`
- **What we found:** `upload-blks-api` commit-only checked that referenced blocks existed, but did not compare the declared `file_size` against the sum of block sizes. Committing `file_size = 5 MiB` over 1 MiB of blocks caused downloads to declare 5 MiB and truncate at 1 MiB.

### 4. Go Fileserver `fsync` & Durability Across Separate Pools
- **What we found:** The Go fileserver port dropped the C server's `fsync` on commit objects. If MariaDB (library `HEAD`) commits durably while the object store sits on a ZFS pool with a 5 s transaction group timeout (`zfs_txg_timeout=5`), a sudden power cut can leave `HEAD` pointing at a commit that never hit disk.
- **Mitigation:** Pair with a UPS, run scheduled `seaf-fsck` integrity checks, and recover with `seaf-fsck --repair` if needed.

### 5. Go Fileserver Memory & OOM Behavior
- **What we found:** Running the Go fileserver with `GOGC=400` caused an OOM kill under heavy uploads.
- **Fix:** Set `GOMEMLIMIT=1GiB` inside a 3 GB container memory limit and alert on `container_memory_oom_total` / `node_vmstat_oom_kill`.
