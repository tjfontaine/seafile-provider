# Optional whole-file SHA-256

`SeafileClient.serverInfo()` enables checksums only when `features` contains `file-sha256-v1`.
The engine and app upload agent use their existing capability probes. A standalone client
must call `serverInfo()` before using this extension. Encrypted libraries use the existing
encrypted block path, not plaintext digests. A known encrypted library without its key
cannot fall back to a plaintext upload.

* Single-file multipart `upload-api` and `update-api` send `X-Seafile-Content-SHA256`:
  lowercase hex over the file bytes, not the multipart framing. Legacy Content-Range
  updates omit this header; only upload sessions bind the entire resumable file.
  Block commits keep their existing object-ID checks.
* Upload session creation sends `sha256` in JSON. The journal saves the session ID and
  digest together. Before resuming, rehash the staged source and require the same binding,
  session ID, size and a valid offset. A legacy unbound session on a capable server or a
  changed source starts over, even if the length is unchanged. No digest goes on PUTs.
* `fileSHA256(_:expected:)` posts `{"paths":["/file"]}` in batches of at most 100 to
  `seafhttp/repo/{repoid}/file-sha256/` with repo sync authentication. `files` entries
  contain `path`, `file_id` (40 hex), `size` and `sha256` (64 hex). Only requested paths
  with matching content IDs and valid metadata are returned. Missing is unknown.
* Whole-file `SyncEngine.fetchContents` verifies the completed temporary file before
  returning it. A matching version with the wrong size or digest fails as corrupt and
  the temporary file is removed. Stale, missing or unavailable checksum metadata leaves
  the existing verified-block checks in force. Partial reads do not claim whole-file
  verification. This is a consistency check, not proof against a dishonest server.

Run `swift test --filter FileChecksumTests` for the local transport and journal tests.
