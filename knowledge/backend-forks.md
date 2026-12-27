# Backend Forks: Server-Side Stable File IDs

Apple's File Provider framework identifies items by persistent IDs across renames, moves, and edits. Stock Seafile tracks items primarily by path and content hash, which makes rename/move tracking fragile on clients.

Our public forks (`tjfontaine/seahub` and `tjfontaine/seafevents`, branch `house/13.0.32` over `v13.0.32-server`) add server-side stable file IDs gated behind `ENABLE_FILE_ID=true`. When disabled, the server behaves like upstream (except for bug fixes).

## How It Works

### `seafevents` (ID Engine)
- **`seafevents/file_id/`:** After each commit, `differ.py` diffs the last processed root against `HEAD`, `planner.py` determines moves, deletes, adds, and edits, and `sync.py`/`store.py` apply the updates to Seahub's existing `tags_fileuuidmap` table and a change log in a single transaction under a per-library MySQL `GET_LOCK`.
- **Reuses `tags_fileuuidmap.uuid`:** Existing Seafile features (tags, comments, participants, smart links) automatically preserve their IDs and benefit from the engine.
- **Custom differ:** Upstream's `CommitDiffer` with renames drops all but one of several deleted files that share the same content hash; `seafevents/file_id/differ.py` avoids that bug.
- **Online backfill (`backfill.py`):** Rate-limited, resumable backfill for existing libraries. Measured at 200 items/s (11 libraries / 11,901 distinct IDs in 63 s; 3,121-item scratch library in 13.7 s).
- **Upstream `change_file_path.py` fixes:** Fixed `utf8mb3_general_ci` case-collation bugs where renaming `/Pictures` also moved rows for `/pictures`, and renaming `report.txt` also renamed `Report.txt`. Also eliminated the N+1 query pattern where renaming a 500-file folder issued 501 `UPDATE` statements.

### `seahub` (API Surface)
- Returns `file_uuid` / `dir_uuid` in directory listings (`api2` and `v2.1`) and item details (including rename/move responses), creating missing IDs on read.
- Exposes `GET api/v2.1/repos/<repo_id>/file-ids/changes/` and `GET api/v2.1/file-ids/<uuid>/` with standard library permission checks (returning `410` with the last path after deletion).
- Advertises `features: [..., "file-id"]` and `file_id_version: 1` in `api2/server-info` so `seafile-provider` can auto-detect support while remaining compatible with stock Seafile 13 CE.
- Supports per-host OAuth/SSO redirects (`OAUTH_REDIRECT_HOSTS`) for dual-address setups (e.g. LAN + VPN).

## Verification
- `seafevents/tests/file_id`: 98 tests passing on both SQLite and MariaDB (with upstream's `utf8mb3` DDL).
- `seahub`: 12 fork tests + 112 upstream regression tests passing in a live container.
- End-to-end tests with `seaf-cli` covering folder renames, atomic saves, case-only renames (`notes` -> `Notes`) with edits inside, trash restore, and library revert.
