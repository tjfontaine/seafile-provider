# Architecture

seafile-provider is a native macOS client for [Seafile](https://www.seafile.com/) built on Apple's File
Provider framework (`NSFileProviderReplicatedExtension`). Libraries appear in Finder under Locations; files
download on demand, can be kept downloaded, and sync both ways.

## Layout

| Part | What it does | Runs on |
| --- | --- | --- |
| `Sources/SeafileCore` | Everything that decides anything: Seafile protocols, object parsing, tree diff, identity, state store, write journal, conflict handling, change watching, import, policies the extension applies | Linux and macOS (Foundation, zlib, SQLite) |
| `Apple/Shared` (ProviderShared) | App Group and keychain plumbing; translation between SeafileCore and FileProvider types | macOS |
| `Apple/Extension` | The File Provider extension: thin glue from system callbacks to `SyncEngine` | macOS |
| `Apple/FileProviderUI` | Finder actions that need UI: open in browser, explain kept copies, error UI | macOS |
| `Apple/App` | Menu-bar app: onboarding and sign-in, status, Needs a look, imports, settings, diagnostics | macOS |
| `Apple/Stubs` (AppleStubs) | Linux only: signature stand-ins so CI can type-check the Apple sources | Linux |

The rule: if it can be decided without an Apple API, it lives in SeafileCore and has a Linux test.

## Protocol choice

Reads use Seafile's sync protocol (`/seafhttp`), writes use the server-built upload and update web APIs.

| Need | Sync protocol | Web API |
| --- | --- | --- |
| What changed since anchor X | Commit id as anchor; diff fs trees, descending only into changed directories | Recursive listing or activity feed |
| Download, partial reads | `block-map` + `block/<id>`: 8 MiB immutable blocks, parallel, ranges map to blocks | Whole-file links |
| Upload | Client must build commits (merge on concurrent change): the data-loss surface | Server builds the commit; simpler, safer |
| Auth | Per-library sync token | Account token |

So: enumerate and download over the sync protocol; upload through `upload-api`/`update-api` (chunked),
and for new files larger than one chunk and large files through `upload-blks-api` with `check-blocks`, so
only new blocks are sent. A create never resumes the server's partial upload, which is keyed by folder and
name only and may hold someone else's bytes (finding 188); a re-sent create skips the blocks the server has.
The client never builds commits itself.

Notes from testing against Seafile 13:
- The block GET ignores `Range`; partial reads fetch whole blocks and slice them.
- `update-api` with `ret-json=1` returns the bare new file id; `upload-api` returns a JSON list.
- `pack-fs` stops after a size cap; ask again for what it left out.
- Paths are NFC-normalized by the server; macOS may hand the extension NFD.
- The empty file and the empty directory both have object id `000…0`: never use it as identity.
- The fileserver uses fixed 8 MiB blocks, so the client can compute the file id the server will assign
  (`ContentHasher`), which makes crash recovery a lookup rather than a guess.

## Decisions

- **D1: a full read-write client**, not a read-only browser.
- **D2: conflicts are always "keep both".** The server's version keeps the name; ours becomes
  `Name (Device, 17 Dec 3.04 pm).ext` in the same folder and is listed under Needs a look. Never a silent
  overwrite: creates never replace, updates carry the version they were based on.
- **D3: writes are journaled.** Every write is recorded (SQLite) before it is sent and read back after. After a
  crash or a dropped connection, `OperationExecutor.recover` asks the server what happened instead of retrying
  blind. Non-idempotent requests are never retried automatically.
- **D4: deletes go to the library trash** (web API delete, which keeps history). Never a hard delete. A delete
  of a file that changed on the server since the person last saw it is refused and the file comes back.
- **D5: macOS 26 minimum** (was 27), using 26 File Provider APIs; the 27-only namespace policy is gated with `@available(macOS 27, *)`, and macOS 26 lists folders as it always has.
  - macOS 26: only the build was tested; the first real run is on the first macOS 26 Mac that uses it. Measured only on macOS 27.4, so
    unproven on 26: package creates with their directory as contents (250) and without (257); a
    .photoslibrary created as public.folder (259); reimportItems(below:) for stuck folders (268); the
    system's replace-on-reuse of an identifier and the " 3" leftovers (269); the held delete of a
    folder whose children's creates are pending (258); Finder putting back a refused Move to Trash
    (251, 269c); excludedFromSync for junk and Don't Upload (42, 202); Local Network privacy (270). Each
    of these paths refuses, holds or keeps a local copy when the system does something else; none
    deletes on the server on a guess.
- **D6: Swift 6 strict concurrency**, async/await, Swift Testing, SwiftUI + Observation.
- **D7: reads over the sync protocol, writes over server-built APIs** (above).

## ADR-001: stable item identifiers

File Provider needs an identifier that survives renames, moves and edits. If a rename arrives as delete +
create, Finder drops the item's state, and a wrong "deleted" makes the system delete the local copy (the
main data-loss risk of any File Provider). Seafile has no file ids: an fs object id names content (shared by
equal files, changed by every edit), and a path names a location.

Decision: mint our own ids and keep a persistent map.
- The domain root lists libraries; a library is `lib:<repo-id>` (repo ids never change).
- Every other item is `i:<uuid>`, minted the first time its path is seen.
- Map row: id, repo, parent, NFC path, dirent snapshot (fs id, mode, mtime, size), dirty flag.
- `contentVersion` = fs object id; `metadataVersion` = hash of name, parent, mode, mtime.

Rules:
1. Remote renames keep the id: `TreeDiff` pairs a deleted and an added entry with the same non-empty object id
   (folders first, carrying their subtree; ties broken by same name, then same parent, then unique anywhere).
   Empty files are never paired; ambiguous duplicates stay add + delete.
2. Diff commit by commit (`ChangeFeed`): Seafile makes one commit per operation, so a folder renamed and changed
   between two polls still pairs. Long gaps, merges or unknown ancestry fall back to one direct diff.
3. Our own renames keep the id; items we create adopt the id the system gave them.
4. An item with local changes is never reported deleted; a server delete or edit of it becomes a keep-both.
5. Names are compared in NFC.

If the map is lost, the domain is re-imported (a re-enumeration, no data loss). Two Macs mint different ids
for the same file; identifiers are local to a domain.

Tests: unit tests per rule, a 60-seed property test (applying the diff to the old tree gives the new tree), a
40-seed history test, and end-to-end renames against a real server.

### Server file ids (finding 186)

A server running the house fork of Seahub and seafevents gives every file and folder a stable id and a
per-library log of id-level changes ("file-id" in server-info, `file_id_version` 1). When it does:

- **The tree diff stays the authority on content.** Paths, kinds, fs ids (`contentVersion`) and folder
  contents still come from fs objects. The log has no fs ids for moves and nothing for folder contents, so it
  cannot replace the diff or build the working set; it decides identity only.
- **The log decides who is who** (`FileIDPairing`). For each commit step, the log entries with that commit id
  are walked backwards from every path the diff adds: a covering move maps the path to where it was, an add
  makes it new. Where the log has evidence, it wins: a file renamed and edited in one commit, a folder moved
  while its contents changed, and items moved out of a moved folder keep their identifiers; two files the
  diff paired only because their content was equal are split. Where the log says nothing about a path (a
  name the server keeps no id for, a commit it has not processed), the diff's own answer stands, so the
  worst case is today's behaviour. A split needs the source's id to be known: a file made and renamed
  inside one span the log took in one go shows only as an add, which is no evidence against the diff
  (finding 244). Changes inside a paired folder that is gone are deleted (rule 4 holds:
  edits under it go through the modified path and still conflict with local edits).
- **A diff across many commits** (long gap, merge) uses the whole log only when it covers exactly the
  synced span (taken at our anchor, processed up to our head). Otherwise, and after `reset_required` or a
  `reset` entry (the server prunes the log after 90 days, or lost history), the client asks the server
  where each deleted item with a known id is now (`GET file-ids/<uuid>/`, at most 32 per step) and pairs
  those. The tree itself needs no re-listing: the fs-object diff is complete whatever the log knows.
- **Ids are recorded, never invented.** They are learned from the log (add, move, modify) and from first
  listings, and stored apart from items (`server_ids`), so learning one never reports a change to the
  system. A `null` id is left empty and the folder is listed again after 2, 8 and 30 s; a superseded id is
  dropped. The cursor is stored per library with the commit the server had processed, and only moves on
  once the log has caught up with what was applied (commits already applied are ignored when read again).
- **Stock servers:** server-info has no "file-id", so no log is read, no id is looked up and nothing is
  stored; the pairing is exactly as before. A 404 from the log turns the feature off until the next check
  (every 10 minutes).

**Migration: map, don't re-register.** Our identifiers stay `i:<uuid>` and the server id is an attribute of
the item. A library that was synced before the server had ids keeps every identifier; its log starts at the
next sync, and ids are learned as items change or folders are listed. The alternative, deriving identifiers
from server ids and bumping DomainFormat to remove and re-add the domain, would re-fetch every downloaded
file (the format 6 lesson: pinned content comes back by download), needs the preserved-folder handling, and
cannot cover items we create (they adopt the identifier the system gives them before any server id exists).
The two Macs still mint different identifiers; identifiers stay local to a domain.

## Sync flow

1. **Change detection.** `ChangeWatcher` listens to Seafile's notification server over a websocket when the
   server has it, and otherwise polls `head-commits-multi` (one request for all libraries). Push falls back
   to polling on any failure and retries later. That watcher lives in the extension, which the system
   stops a few seconds after its last request, so the menu-bar app (a login item, on by default) watches
   too: `ServerWatch` reads the library list every 30 s (one GET; it carries every head) and listens to
   push for the libraries the extension has opened, keeps the heads it last saw in a file of its own, and
   on a change signals the working set. The system then starts the extension, whose change enumeration
   first catches up (`SyncEngine.catchUp`: the list, then every opened library whose head moved). Energy:
   one small request per account per 30 s; after a failure the wait doubles up to 5 minutes; nothing runs
   while the Mac sleeps, and waking polls at once. The app never opens the extension's database.
2. **Apply.** For a changed library, `SyncEngine.sync` walks commits from the stored anchor to the head,
   diffs trees, updates the identity map and appends to a change log (SQLite). If the anchor commit is gone on the
   server (a restore, or history cleaned up), the sync compares the whole library instead: items still at
   their path keep their identifiers, clean ones not in the tree go, local changes stay (finding 192).
3. **Report.** The extension signals the working set; the system asks for changes since its anchor (a change
   log generation) and gets updated and deleted identifiers.
4. **Fetch.** On open, the extension fetches blocks in parallel straight into a file; partial reads fetch only
   the blocks covering the range.
5. **Write.** The system hands over a file; the extension copies it to its staging area, journals the write,
   and runs it: create (never replacing), update (checked against the base version; keep-both on mismatch),
   move/rename (batch move API), delete (to trash, refused if changed). One write per item runs at a time (a second
   waits for the first, finding 191); a write goes to the item's current path, so a rename on the server
   since it was recorded is followed (190); an earlier write of ours that may have landed is asked about
   first, and a version our own writes sent counts as the base (189); a move under way is finished, never
   cancelled under a new write (195). A write that finds nothing at its path asks where the item is (the
   fork's file id, else a sync) before re-creating it or calling a delete done (190b). Of two names that
   differ only in case, a rename that only makes room for the other is not applied (answered with the
   server's name, noted in Needs a look); a name the person chose is (196, 196b). A create the person
   deletes before it finishes (the system then asks again by the create's template identifier: a create
   into the Trash, or a delete) is stopped wherever it runs, its upload session deleted on the server, and
   closed as not sent; one the server already finished is deleted as asked (246). macOS 27.4 sends
   neither: it holds the delete until the create finishes, so such a file goes to the server trash after
   its upload (258). A large file's create is answered before its upload, so its delete can arrive at
   once and stop it ("Large uploads and cancellation").
   A failure a retry can't fix (quota, read-only, a name refused, too large) is final at once: one row in
   Needs a look. When the server has room again, the extension tells the system its insufficientQuota is
   resolved, since the system waits for that before it retries (247).
   A Move to Trash the server refuses (the file changed there) is answered with the item as the server has
   it, back in its folder, with a row (251). A write refused before it is journaled is recorded and shown
   as a row until its item is accepted, deleted or marked resolved, so it is never silent (252). Examples:
   a new item at the top level, or a name this server can't store.
6. **Packages.** The system hands a package (.rtfd, .band, a Photos library) over as one document. Its
   contents URL is the package directory, with no items for what is inside, and fetchContents may answer
   with a directory (Apple DTS). The server keeps a package as a folder with its files. A create makes
   the folder (or a keep-both copy) and sends the tree. A re-run sends only what is missing, and a
   create never replaces or removes anything. An edit sends the changed files against the versions it
   replaces and moves the gone ones to the library trash. A fetch rebuilds the tree in a directory (250).
   Nothing inside a package is ever listed to the system as an item. A change inside reports the
   package, whose content version is a digest of its interior, and a fetch never hands over an empty
   server folder. While a create is in flight, what a sync finds at or under its path is held until it
   finishes, then added under its own parents (257).
   What is a package follows the system, not the name: a folder the system creates as public.folder
   (macOS 27 does this for a .photoslibrary) is a plain folder end to end, recorded per item
   (`plain_folders`): typed public.folder, its children listed and uploaded, never fetched whole (259).
   A folder an earlier build answered as a package, which the system still asks for as a document, is a
   Needs a look row. Its Try Again asks the system to re-import the parent (`reimportItems(below:)`),
   which re-offers the local copy the system kept beside it; nothing is moved or deleted (268).
   Each create's answer records which of the system's templates holds the id (`create_owners`). A
   contents-none create from a template that no longer holds the id is a leftover: excludedFromSync and
   a Needs a look row, and its delete stays local (269). A package handed over for a plain folder makes
   it a package again.
   Each record also says how the id was given: made, contents, adopted (a create with no contents
   answered with a folder that already had files), confirmed, or unknown (recorded by f7f274f, which kept
   no kind). A contents-none directory create is never given a folder with files (map first, else the
   server) when another template is the recorded holder, nor, for a package without contents, unless this
   template is the holder with a known kind. The journal is no witness: a replay that sends a package's
   tree leaves no create entry (269b). A delete or Move to Trash of a folder with files whose holder is
   adopted or unknown is held: refused (Finder puts it back), with a Needs a look row whose Mark as
   Resolved confirms the next delete (269c). Every write logs its start and outcome by op id and kind,
   every file create its template and answer, and a notAllowed its reason as a fixed tag.
   Names that stay on each Mac (NameRules.junk: .DS_Store, ._*, .localized, .~lock.* and the rest) are
   never items, whichever side has them: not in children, the working set or changes (the map keeps
   them, so a folder delete still knows its whole contents). A delete of one is local only; an edit,
   move or trash is excludedFromSync; nothing is renamed to one; a package's are neither sent nor
   pruned. Items an earlier build listed are reported deleted once (`junk_hidden`). A library the
   person doesn't own (api2/repos type other than "repo") is read-only in Finder, and journalled writes
   to it are not sent, unless Settings allows changes to it (`writableSharedLibraries`).

## Large uploads and cancellation

Reproduced on a trial Mac (macOS 27.4, scratch server, build c3170ff), 2026-12-20:

1. While one of our createItem calls ran a 1 GB upload (upload-session PUTs), the system fetched no new
   server item anywhere in the domain: a library made on the server meanwhile logged `force fetch: rule
   fetchUnkown(lib:…) is busy`, then `job locked out of execution … by destination rules BlockedRuleError 1`,
   and appeared 5 s after the extension was killed. The root's capabilities were ruled out by a control.
2. After `rm` of the file being uploaded, PUTs went on every ~33 s for 4 minutes. We logged no cancel and
   fileproviderd logged only fetch-metadata throttles for the item.

### The path before this change (from the code)

- **createItem stayed open until the upload ended.** The extension staged a clone, the engine hashed it
  (`ContentHasher`), journalled a `createFile` entry and ran it inside the call (`create` → `run` →
  `stoppable` → `OperationExecutor.execute` → `uploadInSession` on the fork, 8 MiB PUTs; the block path on a
  stock server). The completion handler was called after the commit and `finish`. modifyItem with contents
  was the same. `ExtensionWake`'s comment said the system is told writes are done before the upload
  finishes; that was not true of any write (corrected: it is now true of large ones).
- **Cancellation was wired, but only half.** The returned Progress's `cancellationHandler` cancelled the
  call's Task; the executor's run is a child registered in `running`; `URLSessionTransport` and
  `BackgroundTransport` cancel the request in flight; `uploadInSession` checks between PUTs. A cancelled
  create was settled by createItem's catch (finding 210): done if it had landed, else its session DELETEd,
  the entry closed as cancelled, the staged copy removed. A cancelled **edit was not settled**: `run` left
  it pending and recovery sent it later. The completion handler went only after the settling requests,
  not from the cancellation handler.
- **Why `rm` did not stop it.** Nothing reached our code: no cancel of the Progress and no deleteItem (the
  system holds a delete until the create ends, 258; the 246 path for a delete named by the template is
  never called on 27.4). Hypothesis: the same per-item ordering in fileproviderd as bug 1.

### What Apple documents

From the `NSFileProviderReplicatedExtension.h` header comments (read from an iOS 18 SDK copy; the protocol
is shared with macOS) and the DocC JSON for createItem, modifyItem, deleteItem and
`NSFileProviderItemProtocol` (developer.apple.com/tutorials/data/documentation/fileprovider/…):

- **modifyItem may complete early.** "The progress returned by modifyItem is expected to include the upload
  progress if any, even if the provider chose to call the completion handler before the upload finishes.
  For example, the provider might decide to call the completion handler as soon as the metadata have been
  stored in a local database."
- **createItem has no such sentence.** DocC calls its handler "a block that you call after uploading the
  item to your remote storage", and the header says its progress "will be presented in the user interface
  until the completion handler is called". But under File ownership: "The file at `url` is owned by the
  system and is unlinked after the completion handler is called. If the extension wishes to keep access to
  the content of file after calling the completion handler, it should clone the file in its container",
  and under Atomicity changes are non-atomic by default ("can be observed … while the call is in
  progress"). So answering createItem before the upload is anticipated, not stated. We do it as modifyItem
  does; VERIFY-ON-MAC.
- **stillPendingFields** is for fields not applied yet: "the system will attempt to modify the item later
  by calling modifyItem with those fields". It is not used for contents: "The filename and contents fields
  should be synced together", and since macOS 12 a returned set identical to the fields passed means the
  fields "are not supported by the provider" and are not sent again until the item changes.
- **isUploaded, isUploading, uploadingError** have one-line docs only ("has been uploaded to your remote
  server", "is currently uploading", "an error that occurred while uploading"). Nothing says how the
  system reacts to them. We report isUploaded false and isUploading true while the write is open (already
  so from `hasLocalChanges`), and the item again through the working set when it lands. uploadingError is
  not set yet: a write that gives up is a Needs a look row (follow-up).
- **Cancellation**: "If the NSProgress returned by this method is cancelled, the extension should call the
  completion handler with (nil, [], NO, NSUserCancelledError) in the NSProgress cancellation handler." The
  system "will grant enough time to the extension to upload the file if content is passed to the call", but
  "will interrupt the call if it stops making progress or if upload takes an unexpectedly long time … The
  extension is then expected to quickly call the completion handler." DocC: "The system automatically calls
  cancel() on the progress object when an error occurs."
- **Concurrency**: per-domain limits for uploads (createItem and modifyItem with content,
  `NSExtensionFileProviderUploadPipelineDepth`), downloads, metadata-only calls, and one working-set
  enumeration at a time. Nothing documents that an open createItem holds fetches of other items; that is
  fileproviderd's scheduler as observed.
- **Delete while a create runs**: nothing documents a cancel of the createItem. deleteItem: "If the
  deletion targets an item that is unknown from the extension … the extension should report a success."
  The header guarantees a child's creation "is called after the creation of the parent completed".
  Observed (258, and bug 2): 27.4 holds the delete until the create answers. Inference: only once
  createItem has answered can the system name our item in a delete.
- **Not documented**: whether the extension is kept running after a completion handler while the
  returned progress is unfinished.

### Design

- **Answer large writes early** (`UploadPolicy.backgroundThreshold`, 64 MiB). Below it a file is sent in
  about a minute even at 10 Mbit/s, and the call keeps its exact answer (keep-both name, merge into an
  item already there). Only a plain file at a name no known item holds is answered early; folders,
  packages, links and `failOnConflict` edits stay in the call. The answer is the item under our own id with
  the template's name and parent, the content id the server will compute (`ContentHasher`), its size and
  whole-second date, and `hasLocalChanges` (isUploaded false). An edit is answered with its new version,
  never the old one while it uploads, which would make the system fetch the old content over the edit.
- **Journalled and resumable.** The entry carries `answered_early` (schema 10). At start the engine lists
  such items (`item`, `children`, the working set's last page, `changes`) and holds their paths, as it did
  for the system's own creates. The upload runs on an engine task, at most two at once (`AsyncLimiter`),
  through the same `run`, upload sessions and recovery as any write; the session id in the journal lets a
  relaunch continue from the server's offset. When it lands, `finish` adopts the record under the same id
  and the change log reports it uploaded (a keep-both copy reports the new name; a merge reports our id
  deleted, its content being the other item's). The system retries a call that failed but not a write it
  was told is done, so the engine retries: after 15 s, doubling to 5 minutes; an unreachable server does
  not use up the entry's five attempts, other failures do. A write that gives up stays listed, not
  uploaded, with its Needs a look row (Try Again); its local copy is never reported deleted.
- **What stops it.** After the answer the system's Progress no longer controls the upload (the system has
  its answer; a cancel then is a no-op). A delete or Move to Trash of the item stops it (`stop`): the task
  and the request in flight are cancelled, the session DELETEd, the entry closed as cancelled, the staged
  copy removed, and the delete is done (nothing is on the server); a create stopped by Move to Trash stays
  in Finder's Trash on this Mac only, as in 246. A delete of a folder stops such uploads inside it instead of
  waiting for them. A rename, move or new content of a create not landed yet aims it at the new name or
  content and starts it again (`retargetEarly`; a session's name is fixed, so the session is dropped). A
  rename or edit of an item whose large edit is uploading waits for it (one write per item, 191).
  Shutdown cancels the task and leaves the entry pending for recovery.
- **Cancellation before the answer (a).** createItem and modifyItem answer `NSUserCancelledError` from the
  cancellation handler, once (`ItemReply`), and cancel the task. A cancelled create is settled as before
  (210); a cancelled edit now is too: done if it landed, else its session DELETEd through the update link,
  closed as cancelled, never re-sent by recovery (the system sends the edit again itself).
- **Rollback.** A build before schema 10 reads the column as absent: its recovery finishes the upload, but
  it does not list the item until it lands, so a working-set re-enumeration in that window could make the
  system drop its local copy (it comes back from the server once the upload finishes).

### Open (VERIFY-ON-MAC)

- That an early answer releases the domain: fetches of new server items go on during a large upload.
- That the system accepts a createItem answer whose item has isUploaded false, and does not fetch or
  rewrite the local file when the working set later reports the same version uploaded.
- ~~That the extension keeps running after the answer while the upload runs.~~ It doesn't (a trial Mac,
  b5a0dab): it is ended about 6 s after each launch. See "Uploads that outlive the extension".
- That `rm` and Move to Trash of a file uploading in the background reach deleteItem or modifyItem at once.
- That the system sends a modifyItem again after we answered its cancel with NSUserCancelledError.

## Uploads that outlive the extension

> Superseded as the main path by "Uploads run by the app" below (a trial Mac, 28d4056: a registered task
> did not keep the extension running, and the upload averaged about 1.1 MB/s on a 4 MB/s link). What
> follows is now the fallback, used when the app isn't running.

### What the Mac showed (b5a0dab, macOS 27.4)

The early answer worked: it came about 3 s after the copy started, and a new library appeared in 10 s
with nothing busy. But once createItem had been answered, the system ended the extension about 6 s
after every launch. The log read "createFile sent (attempt 1)", then about 6 s later "createFile
pending: CancellationError", and then the process was gone. The app's wake (`ExtensionWake`) started it
again about every 2 minutes. Each launch continued from the server's offset, but the upload ran about
6 s in every 120, so a large upload in practice never finished. The attempt counter read 1 on every
launch, because a cancellation gives its attempt back (finding 4).

From the code: the system ends an idle extension (it has no call open), and `invalidate` shuts the
engine down. That cancels the background run, which cancels the PUT under way. That PUT was a
background URLSession task (`RoutingTransport`, bodies of 4 MiB or more), and the task was cancelled with
its call. The next start then cancelled whatever tasks an earlier process had left (`StartedTasks`,
findings 61 and 71) and swept their spool files. So nothing could outlive a launch.

### What Apple documents

- `URLSessionConfiguration.background(withIdentifier:)`: the system's transfer process carries out the
  transfers of a background session. An app that makes a session with the same identifier again, after
  being relaunched, can retrieve the status of transfers that were in progress when it ended. Uploads must
  be from a file.
- `URLSessionConfiguration.sharedContainerIdentifier`: "To create a URL session for use by an app
  extension, set this property to a valid identifier for a container shared between the app extension
  and its containing app." If it is not set, the session is invalidated as soon as it is created. We set
  it to the App Group, as before.
- `NSFileProviderManager.register(_:forItemWithIdentifier:)` (NSFileProviderManager.h, macOS 11+):
  "Registers the given NSURLSessionTask to be responsible for the specified item. A given item can only
  have one task registered at a time. The task must be suspended at the time of calling. The task's
  progress is displayed on the item when the task is executed."
- Not documented: whether a registered task keeps a File Provider extension running, and whether a
  background session's completion relaunches one. `sessionSendsLaunchEvents` and
  `handleEventsForBackgroundURLSession` are described for apps (and, on iOS, an extension's containing
  app). A File Provider extension has no app delegate.

### Choice: detached chunks in the extension (a), not uploads run by the app (b)

Approach (a) can do chunked, resumable uploads. The fork's upload sessions take PUTs at the session's
current offset only, one at a time: the session lock, `offset_mismatch` otherwise, and a failed PUT
truncated back to the last whole chunk. Each chunk can therefore be a self-contained background upload
task whose result is just the server's new offset. The journal, the session id, keep-both, the
conditional commit and cancellation all stay where they are.

Approach (b) would mean moving the executor, the journal writes and the item state into the app. The app
would then have to tell the extension about every change, and the app may not be running either. It is
not needed while (a) works.

Keep-alive tricks (c), such as holding a call open or polling, are not used.

### Design

- **Which uploads.** An upload-session upload of a write answered early (`SessionResume.detach`, set
  from `answered_early` when the engine has a chunk directory). A write whose call is still open keeps
  its in-memory 8 MiB chunks: the system is waiting on that call, and it re-sends the call if the
  extension ends.
- **Chunks are files.** Each chunk is copied, 1 MiB at a time, into
  `<App Group>/chunks/<account>/<key>-<offset>-<uuid>.chunk`. The key is a digest of the session id,
  never the id itself: the id stays out of URLs, logs and task descriptions. A chunk is up to 64 MiB, the
  fork's default `upload_session_max_chunk`. That leaves as much as possible in flight when the extension
  is ended. A server configured with a lower limit answers 413, and the chunk is halved, down to 8 MiB.
- **The transfer.** `BackgroundTransport` creates an upload task from the file and gives it the
  description `sfp-chunk:<key>:<file>`. While the task is still suspended, as the header requires, it
  registers the task for the item with `register(_:forItemWithIdentifier:)`. Then it resumes the task. A
  failed registration is logged, and the chunk is sent anyway. The transport owns the file from then on,
  and removes it when the transfer ends (`DetachableTransport`).
- **The extension ends.** `invalidate` calls `detach()` first. When the engine's shutdown then cancels the
  call, the call ends (the entry is left pending, as before) and the task is left running, with its file
  in place.
- **The next launch.** The startup scan keeps tasks with an `sfp-chunk:` description (it resumes one that
  was left suspended) and cancels every other task, as before. It then removes chunk files that no kept
  task reads and that are older than the process. Recovery runs the entry. `uploadInSession` waits for
  the session's chunk still in flight (`settleEarlier`; for at most 10 minutes, after which a PUT beside
  it waits on the server's session lock and is refused as `offset_mismatch`, which the upload already
  handles). It then asks the server's offset and sends the next chunk. Every offset is accepted once, so
  a chunk never lands twice or out of order. A chunk that ended while no extension ran is reported to the
  new session's delegate, and its file is removed there.
- **What stops it.** A delete, Move to Trash or a cancel without `detach` cancels the task with the call.
  `cancelUploadSession` also cancels this session's chunks in flight from an earlier launch, before it
  DELETEs the session.
- **Chaining (Mac results for fc99e08, item 2).** With the app quit, the extension's own upload detached
  after one chunk, the chunk ended with status 200 ("detached chunk ended with no call waiting"), and
  nothing moved for minutes: no app, so nothing woke the extension. That line was logged, so a process
  holding the background session was running when the chunk ended. That process now sends the next chunk
  itself (`ChunkChain`, SeafileCore; `BackgroundTransport.chain`):
  - Before each detached PUT, `uploadInSession` writes `<key>.chain` beside the chunks: the staged file's
    path, its size, the chunk size and the item. It holds no session id, link or token. The next request
    is the ended task's own `originalRequest` (URL and headers, kept by the system) with a new
    `Upload-Offset`.
  - The new offset is the server's, from the PUT's answer, or else the chunk's offset plus its size. The
    next chunk is cut from the staged file (whose size must still match), registered for the item when a
    runtime is attached, and resumed. Its own end chains the one after it. So every background-session
    event moves the upload on, at the link's speed between events.
  - After the last chunk, or when the chain can't go on (a refused or failed PUT, a changed staged file),
    the record goes and the extension is woken by a working-set signal (the wake is kept after `detach`).
    Its recovery asks the server's offset and commits; the chain never commits, so a session is
    committed only through the journal.
  - Never two senders: a session an upload run of this process has (`settleEarlier` or its own detached
    PUT) isn't chained until `detach`, and a later launch's run waits for the chained chunk in flight like
    any other. An app that takes the write meanwhile is refused at the offset the chain had moved to
    (`offset_mismatch`) and continues from the server's offset; the chain then stops at a 409 and wakes the
    extension. A delete or trash removes the record with the chunks in flight (`cancelDetached`); the
    startup sweep keeps records younger than 26 h.
  - Public lines ("transfer"): "next chunk sent here at X of Y bytes", "last chunk landed; the extension is
    woken to commit", "chunks not chained: <reason>", "chain: working set signalled".
- **Waking.** Each launch moves the upload at least one chunk on. While a chunk file exists for the
  account, the app wakes the extension sooner: when the status is older than 20 s, at most every 30 s
  (otherwise 60 s and 2 minutes). Worst case, if the system neither keeps the extension running for a
  registered task nor relaunches it when the task completes, this is about 64 MiB per 30 to 40 s, plus
  what each launch's own few seconds send.
- **Counting.** `attempts` stays the failure budget: a reaped call still gives its attempt back (finding 4),
  or a long upload would fail after five launches. A new journal column, `sends` (schema 11), counts every
  send across launches and is never lowered. The public line reads "sent (attempt N, send M)". A
  continued session logs "continues at <offset> of <size> bytes" (byte counts only).
- **Seen in the log, not the container.** Checks on a Mac don't read the App Group container, so the
  "transfer" category logs the account's chunk directory as a file count and total bytes (no names) at
  `detach`, at start, and when an upload lands or is cancelled. After a landing or a delete it should
  read 0 files (a cancelled chunk's file goes a moment after the cancel line).
- **Rollback.** A build before schema 11 ignores `sends`. A build before this change cancels the kept
  tasks at its start, and its upload continues from the server's offset with in-memory chunks. That is
  the old, slow behaviour, but nothing is lost or sent twice.

### Open (VERIFY-ON-MAC)

- Whether a registered task keeps the extension running until the task completes. If it does, the 6 s
  reaping stops mattering, and the chunks just follow one another.
- Whether a background task's completion relaunches the extension (`sessionSendsLaunchEvents`). If it
  doesn't, the faster wake carries the upload.
- Whether the system resumes a registered task itself, and whether `register` fails for an item answered
  early ("transfer" log lines).
- That a chunk in flight survives the extension being ended. The next launch logs "upload continues after
  a chunk still in flight from an earlier launch", or "detached chunk ended with no call waiting", and
  then "continues at X of Y bytes" with X growing by a chunk per launch.
- Throughput of a 1 GB copy, against the same copy made with the extension kept busy.
- That `rm` mid-upload still stops it: the task is cancelled, the session DELETEd, nothing is committed,
  and the chunk directory is empty afterwards.

## Uploads run by the app

### What the Mac showed (28d4056, macOS 27.4, a 4 MB/s throttled link)

- A registered task did not keep the extension running. `invalidate` came about 6 s after each launch,
  and `detach` was logged.
- The detached chunk went on: "detached chunk ended with no call waiting: status 200".
- Nothing then ran until the app's 60 s no-status wake. The 30 s "chunk in flight" wake never fired,
  because the chunk's file was removed when it landed, so the app saw no chunk at all.
- Net result: about 16 s of sending and 45 s idle per 64 MiB chunk, about 1.1 MB/s on a 4 MB/s link.
  The bar is iCloud or Dropbox class, so the extension can't be the process that uploads.

### Choice

The menu-bar app runs for the whole session: it is a login item (LoginItem), it already watches the
server (AppWatcher), and the system doesn't end it when idle. It now runs the uploads of writes answered
early. The extension keeps everything else:
- the in-call path for small files and everything that isn't an upload
- answering the system early, staging the file and journalling the write
- the item states, and finishing a write once it has landed
- uploading itself when no app is running: the detached-chunk fallback above, with the existing wake

### What Apple documents

- App Groups: `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)` returns the container
  shared by the apps and extensions in the group. Apple's App Extension Programming Guide, "Sharing Data
  with Your Containing App", says a containing app and its extension have no access to each other's own
  containers, and that an app group's shared container is the way to share data. Our journal (state.db),
  status files and staging are already there, so the app opens the same database file.
- SQLite in WAL mode (sqlite.org/wal.html) works for processes on one host (not over a network
  filesystem), with readers and one writer at a time. `SQLiteDB` already opens every file-backed store in
  WAL mode, with a 5 s busy timeout.
- Nothing Apple documents keeps an idle File Provider extension running, and the Mac showed that a
  registered transfer doesn't either (above).

### Design

- **Who uploads: a lease per write.** A table of its own, `upload_leases(op_id, owner, until, handoff)`
  (schema 12). It isn't journal columns, because journal rows are written whole and that would reset them.
  - A claim is one UPSERT, so it is atomic across the two processes. It succeeds only if no one holds the
    write, the holder is the caller, or the holder's time ran out with no handoff pending.
  - A lease lasts 15 s, and its holder renews it. The app renews every 2 s and checks for a cancel
    request every 250 ms (its own small query, per write). The extension renews every 5 s.
  - Owners are named `app:<uuid>` and `ext:<uuid>`. A write being taken back is held by `yielded`
    (below), which no one can claim.
- **The app's heartbeat.** It is a meta row written at most every 3 s, and fresh for 10 s. The extension
  defers to the app only while it sees the app take the write (Mac results for 3a1786e, item 3: with the
  app quit, a 1 GiB copy logged "left to the app" on a heartbeat the quit had left behind, and nothing
  uploaded for 58 s):
  - App holds the write's lease: "left to the app", and the extension's run keeps checking every 500 ms;
    a lease that runs out (the app died) is taken over at once.
  - Fresh heartbeat, write not taken yet: the extension waits up to 6 s for the app (its tick is 2 s).
    Then it logs "the app didn't take it within 6 s; uploading here" and uploads it itself (the
    fallback), under its own lease.
  - No fresh heartbeat: the fallback at once.

  Recovery (`resume`) does the same: it returns for a write the app holds, and starts the background run
  above for one it doesn't. When an extension is ended, its lease runs out in 15 s, and the app takes the
  write over from the server's offset.
- **The app's executor (`UploadAgent`, SeafileCore).** On every tick (2 s), the app looks for open journal
  entries answered early (createFile or modify) that are:
  - not held by anyone else, and with no handoff pending
  - not waiting out a retry
  - not in a read-only library

  It takes up to two at once and sends each through the same `OperationExecutor`, so upload sessions
  continue from the server's offset, and keep-both and the fork's conditional commit behave as in the
  extension. Chunks are 64 MiB in memory (`SessionResume.largeChunks`; the app has no extension memory
  limit), halved on a 413.
  - It mirrors the extension's `run`: attempts and sends are counted, and a cancellation gives its attempt
    back.
  - An unreachable server doesn't use up attempts. A server error retries after 15 s, doubling to 5
    minutes. After five failures, or a final error, the entry is marked failed (a Needs a look row with Try
    Again in the extension).
  - It writes only the fields a run changes (`journalRunUpdate`), and only while the entry is open, so a
    row the extension closed is never brought back.
- **Landing.** The lease's handoff becomes `landed`, and the app signals the working set. The extension's
  next `changes(after:)` (and its recovery, and an edit or rename waiting on the write) finishes the entry
  through recovery. It asks the server, finds the write done (`recoverOwn`), runs `finish`, and the item is
  reported uploaded. Then the lease row goes with the entry (`closed`).
- **Delete, trash, rename.** The extension asks for `cancel` (`takeBackFromApp`, `StateStore.holdUpload`)
  and polls every 20 ms, up to 10 s, until the app lets go; then "taken back from the app in N ms".
  - The app sees the request within 250 ms, stops that one transfer, and lets go without touching the
    journal row. Letting go under a cancel hands the lease to `yielded` (until 0, handoff cancel) instead
    of deleting it, so the app's next tick can't claim and resend it (Mac results for 3a1786e, item 1:
    the row was deleted, both writes were sent again, and the take-back waited out its 10 s).
  - Only the write asked for stops: each run watches its own lease. In the 3a1786e run the second write
    stopped because it was being renamed at the same moment, which takes it back too.
  - The extension then settles the write as before: the session is DELETEd, the entry closed, the staged
    copy removed. For a rename, the old lease goes (`dropUploadLease`), the create is aimed at the new name
    and left pending, and the app (or the extension, as above) sends it there.
  - If the app doesn't answer in 10 s, the session's DELETE makes its next PUT or commit fail.
  - A run that stops because its entry was closed meanwhile records the entry's upload session for the
    DELETE too (`AbandonedSessions`), on the app's side as well as the extension's (item 2).
- **Progress.** `UploadAgent.progress()` gives each file's bytes sent (what the server accepted, including
  the offset a session continued from) and the bytes left overall. The menu line adds, for example,
  "Uploading 2 files, 1.4 GB left". The app logs the line when it changes: "menu line: Uploading 2 files,
  1.4 GB left" or "menu line: nothing to upload" (category "upload", counts and sizes only; item 5).
- **Logs.** Category "upload" in the app; the lines are public and carry op tags and byte counts only:
  - "write <op> createFile sent by the app (attempt N, send M)"
  - "continues at X of Y bytes"
  - "landed (app); the extension finishes it"

  In the extension:
  - "left to the app"
  - "the app didn't take it within 6 s; uploading here"
  - "uploaded by the app; finished here"
  - "taken back from the app in N ms"

  At quit, in the app: "quit: uploads stopped". At launch: "launch: run (started by launchd)" and the
  other decisions below.

  The fallback's chunk-directory lines (counts only) stay.
- **Abandoned upload sessions (schema 13).** On the trial Mac (28d4056), an `rm` mid-upload sent nothing
  more, but the server logged no DELETE of the session. Its data stays in a temporary file on the server
  until a DELETE or the 24 h expiry. From the code, there are two ways the one-shot, best-effort DELETE
  could be lost:
  - The server runs a DELETE under the session's lock, behind a PUT still streaming. `cancelDetached` ran
    before the startup scan had found the chunk an earlier launch left in flight, so that chunk went on
    holding the lock while the DELETE waited, and the launch could end before the server answered.
  - Its outcome was never logged or retried.

  Superseded writes also dropped their session without any DELETE. Now:
  - Every session a closed write leaves is recorded in `abandoned_sessions` first, then DELETEd. This
    covers delete, trash, a rename that restarts a create, a superseded write, other content, a taken name,
    a changed file, and any entry closed with a session.
  - The record goes only when the server answers that the session is gone (2xx or 404).
  - Sessions still recorded are retried at each extension start (recovery) and every minute in the app.
    After 26 h the record is dropped, since the server has expired the session by then.
  - `cancelDetached` waits for the startup scan.
  - Public lines: "upload session dropped on the server" and "upload session not dropped yet (try N);
    retried later".
- **What is not done.**
  - The fallback's chunks are chained since fc99e08 ("Chaining" in "Uploads that outlive the extension").
  - The 30 s chunk-in-flight wake matters only when the app runs, and then the app uploads. Its signal
    (chunk files exist) misses the gap between chunks, which is what the Mac saw. It is left as it is.
  - An instance the person opened (Finder, Spotlight) right after setup isn't kept alive until its next
    start; see below.
- **Rollback.** A build before schema 12 doesn't read `upload_leases`, and its extension uploads writes
  answered early itself (the 28d4056 behaviour). The app and the extension ship in one bundle, so they don't
  mix builds.

### Quitting, and keeping the app running

- **Quit** (or log out): `applicationShouldTerminate` answers `.terminateLater`, stops every upload (their
  leases go and the heartbeat row is removed), signals the working set of each account that had one, and
  then replies, within 3 s. AppKit: "you might delay termination to finish processing some critical data
  but then terminate the application as soon as you are done by calling the
  `reply(toApplicationShouldTerminate:)` method". The signal launches the extension, whose recovery finds
  no heartbeat and uploads the write itself.
- **A crash or `kill -9`** (item 4: 4 min 19 s with nothing running). Nothing can wake the extension for
  a stale heartbeat, so the app has to come back. Start at login is now the app's own launch agent,
  `SMAppService.agent(plistName: "keepalive.plist")`: "The property list name must correspond to a
  property list in the calling app's Contents/Library/LaunchAgents directory", and SMAppService's
  `register()` for a LaunchAgent replaces "installing property lists in ~/Library/LaunchAgents". The
  property list (template `Apple/App/LaunchAgents/keepalive.plist`, written into the bundle with the
  build's bundle id by the app target's "Launch agent" build phase) runs `Contents/MacOS/Seafile` with
  `KeepAlive = {SuccessfulExit = false}`. launchd.plist(5): with SuccessfulExit false the job is started
  again unless it exited with status 0, and the key implies RunAtLoad. So launchd starts the app at login
  and again after a crash or a kill (ThrottleInterval 10 s), and not after Quit (exit 0). The app then
  takes the write over from the server's offset. Registering the agent removes the older login item; if
  registering fails, the older login item stays (or is registered), and the failure is logged.
- **Applied at every launch** (Mac results for fc99e08, item 1: an upgraded install kept its older login
  item and never registered the agent; `launchctl` had no such job). The app ran the login item only from
  the setting and setup, and read the agent's status first: an agent that was never registered reads
  `.notFound`, which the app took as "this build has no agent". Now every launch with an account runs
  `KeepAlive.loginSteps` (tested): register the agent unless it is enabled or awaiting approval, then
  remove the older login item. Each step's outcome is logged: "login item: launch agent registered
  (enabled)", "login item: older login item removed", "login item: launch agent enabled" when nothing
  had to change, or the failure. When an instance the person opened registers the agent at launch, it
  hands over to launchd's instance (as below), so the session is kept alive from then on.
- **One instance** (`KeepAlive.atLaunch`, SeafileCore, tested). launchd's instance has
  `SEAFILE_KEEPALIVE=1` in its environment, and it is the one that stays: only it is kept alive.
  - Opened by the person while another instance runs: bring that one forward and exit 0.
  - Started by launchd while another instance runs: ask it to quit, with a distributed notification
    named `<bundle id>.keepalive.quit-request` (no user info; a sandboxed app may post only the name), and
    wait up to 30 s. If it is still there, exit with status 75 (EX_TEMPFAIL), never 0, so launchd starts
    this one again after ThrottleInterval and it asks again. Mac results for cd8f1ea: launchd's instance
    used to quit with 0 beside an opened one; launchd then left the job stopped, and killing the opened
    one left nothing running.
  - An instance the person opened quits when asked: it stops its uploads (at most 3 s) and exits 0. With
    a window open (setup, Settings) it waits for the last window to close. It doesn't use
    `terminate(nil)`: from the handover's task that never reached `applicationShouldTerminate` (cd8f1ea:
    "handing over to launchd's instance", then two instances).
  - Opened by the person while the agent is on and no other instance runs (after a Quit): hand over.
    It records the time, asks launchd to start its instance (unregister, then register), and quits once
    that instance is up (launchd's asks it to as well). If launchd's instance doesn't appear in 8 s, the
    opened one keeps running, as before. The same happens when an opened instance registers the agent
    at launch.
  - The app's own relaunch for a hidden menu bar item (finding 164) just runs.
  - Registering the agent during setup starts launchd's instance while setup's window is open. The setup
    instance quits when its window closes; until then launchd's instance asks every 40 s or so (30 s of
    waiting, then launchd's 10 s throttle), and both may show in the menu bar for that time.
- **Not done.** No MDM or App Store path is needed (Developer ID). An instance the app relaunched for the
  menu bar item isn't kept alive until its next start.

### Open (VERIFY-ON-MAC)

- Throughput of a 1 GB copy, at 4 MB/s (it should be close to the link) and on the unthrottled LAN.
- A folder of many large files: two run at once, the menu's files and bytes left go down honestly, and
  every item ends uploaded with nothing sent twice (each file has one "sent by the app" line per attempt).
- The handover: a copy started while the app isn't running is uploaded by the extension. If the app
  starts then, it takes the write over within about 30 s of the extension being ended, from the server's
  offset.
- `rm`, Move to Trash and rename while the app uploads: "taken back from the app" within about 2 s, no
  commit for rm or trash, and the new name for a rename.
- Quitting the app mid-upload, then the extension (or the app relaunched) finishing it.
- That the app can open the account's state.db in the App Group container while the extension has it
  open, with no "database is locked" in either log.
- That a landing shows in Finder promptly: the app's working-set signal, then the extension's "uploaded by
  the app; finished here".
- `rm` mid-upload, in the app and in the fallback: "upload session dropped on the server" in the log, a
  DELETE of the session in the server's log, and no session data left on the server.
- cd8f1ea fixes: `open` of the app while launchd's instance runs: the opened one quits at once and one
  menu bar item stays. After a Quit, `open`: "handing over", then "launch: quitting (handing over to
  launchd's instance)" and "quit: uploads stopped" in the opened one, and one instance. `kill -9` of
  launchd's instance while an opened one runs: launchd's new instance logs "askOthersToQuit", the opened
  one quits, and launchd's stays (never "leaveToOther" with exit 0). Scrubbing a video shows no
  download line after each seek; a read in order still counts down.
- fc99e08 reads: a 1 GiB file read in order (for example `cat` or `dd` with 1 MiB reads) shows partial
  lines growing 16, 32, 64, 128 MiB ("read ahead to"), runs close to the link's speed, and shows "menu
  line: Downloading 1 file, … left" counting down to "nothing to download"; a video scrubbed back and
  forth still gets single blocks; a 300 MiB whole fetch shows its menu line.
- fc99e08 fixes: after upgrading, the first launch logs "login item: launch agent registered", `launchctl
  print gui/<uid>/<bundle id>.keepalive` finds the job, `sfltool dumpbtm` shows the agent and no app-type
  item, and `kill -9` is followed by a relaunch. With the app quit, a 1 GiB copy moves chunk after chunk
  ("next chunk sent here", then "last chunk landed", "chain: working set signalled") and is committed.
- 3a1786e fixes: `rm` of one of two in flight stops only that one, "taken back from the app in N ms" under
  about 2 s, and no resend; app quit, then a 1 GiB copy is uploaded by the extension within about 6 s;
  `kill -9` of the app, then launchd starts it again within about 10 s and it continues from the offset;
  "menu line: …" in the log.

## Pause, eviction and disk space

### The incident (a trial Mac, macOS 26.6.2, build 88)

- A Finder click (an NSFileCoordinator request, consumer Finder) started a recursive download of a
  folder of about 300 GB at up to 111 MB/s. It would have filled the disk.
- Finder offered no Remove Download. `FileManager.evictUbiquitousItem(at:)` failed on a fully downloaded
  file (the error text wasn't captured).
- Turning the extension off with `pluginkit` didn't hold: the system started it again. Only the System
  Settings toggle stopped it.
- The app had no way to stop transfers, nothing guarded the disk, and the menu said nothing about
  downloads.

### Why eviction failed (from the code and Apple's documentation)

- **No item had `allowsEvicting`.** The mapping left it out on purpose ("deprecated since macOS 13,
  eviction is governed by contentPolicy"). Apple still documents the check: `nonEvictable` is thrown "when
  you attempt to evict an item that doesn't have the allowsEvicting capability"
  (NSFileProviderError.Code.nonEvictable). That accounts for both the failed eviction and the missing
  Remove Download. Folders and libraries didn't even have our own `.evict`, so a folder could never be
  evicted.
- **`evictUbiquitousItem(at:)` is the iCloud call**: "Removes the local copy of the specified item that's
  stored in iCloud". For a File Provider domain, the calls are `NSFileProviderManager.evictItem(identifier:)`
  and Finder's Remove Download.
- **contentPolicy and pins.** A pinned item (Keep Downloaded) and everything under it is
  `downloadEagerlyAndKeepDownloaded`, and so isn't evictable by design. That stays. Pinning a large folder
  is also one way to get a recursive download of everything in it (on macOS 27 the folder is
  `materializeEagerly` too). Whether a pin or a Finder operation that read the whole folder started the
  incident isn't known. The fetch log line below records the request's kind and size from now on.
- **Local changes.** Apple: "If the item has local changes, it fails with an NSFileWriteNoPermissionError
  error". For a directory, a nonevictable child stops the eviction with `nonEvictableChildren`, after the
  system "may have evicted other materialized items". Items we report as not uploaded (`isUploaded`
  false) keep their copies. That is correct, and Free Up Space counts them.

### Design

- **Eviction.**
  - Every item that isn't pinned (or in Finder's Trash) gets `.evict`, folders and libraries included,
    read-only ones too, since eviction only removes this Mac's copy.
  - The mapping sets `allowsEvicting` by its value (1 << 6 in NSFileProviderItem.h), so the deprecated
    name raises no warning.
  - **Free Up Space** is in the footer's ⋯ menu, per account, and is also the action of the low-space
    Needs a look row. It calls `evictItem(identifier:)` on each library the account shows; Apple: "When
    called on a directory, the system recursively evicts the directory's content."
  - **Per-library handling** (Mac results for 081c225: 23 of 24 libraries freed; the 24th failed whole
    with only "NSCocoaErrorDomain 256", NSFileReadUnknownError with no underlying error. It held a
    pinned file, a folder the server had replaced minutes before, partly fetched files, and a file the
    system was still reconciling). Which of these the system refused for isn't known: a pinned child
    should give `nonEvictableChildren`, not 256, so the replaced or reconciling item is the likelier
    cause, unproven. So Free Up Space no longer depends on knowing (`EvictionPlan`, tested):
    - Pinned is never an error. `nonEvictable` (-2008 on a trial Mac) counts as one item kept;
      `nonEvictableChildren` sends the library item by item, so the rest is freed and the pinned items
      are counted ("kept 5 items set to Keep Downloaded"). The pin count is kept beside any other reason
      (Mac results for 5ddf70f: five pinned files went uncounted when another item's reason won).
    - A child the item-by-item pass finds no identifier for (`identifierForUserVisibleFile(at:)`
      throws: not yet known to the system, or a name it keeps local) is skipped and counted as busy,
      never the library's whole reason; hidden files aren't listed at all. The log names its kind (file
      or folder, extension) and the error's codes. In 5ddf70f one of 45 items had none, and the panel
      said "macOS didn't say why (no identifier)".
    - The library-level refusal stays a bare "NSCocoaErrorDomain 256" on a trial Mac, with no chain; the
      log now lists the userInfo keys it carries too.
    - A busy (EBUSY) or unknown refusal is tried once more after 2 s (the system may still be
      reconciling a change), then item by item: the library's user-visible URL is listed (security-scoped,
      as for the root), each child's identifier comes from
      `NSFileProviderManager.identifierForUserVisibleFile(at:)`, and each child is evicted on its own. A
      refused folder is opened in turn, at most 3 levels and 2,000 items.
    - The pass counts every item it evicts on its own, by kind (`EvictionSummary.Tally`): pinned,
      changes not yet uploaded, busy, and refused for no named reason ("1 item macOS wouldn't free").
      A pinned folder counts as one item and so does each pinned item inside it (Mac results for
      41b9352: five -2008 refusals, one of them the folder, showed as "4 pinned", and a bare
      NSCocoaErrorDomain 256 on one item wasn't mentioned). The row lists every kind that applied:
      "L144: kept 5 items set to Keep Downloaded, 1 item macOS wouldn't free".
    - A refused folder whose items all went has nothing to explain its refusal: it is evicted once
      more after them and counted by what that gives, so a bare NSCocoaErrorDomain 256 on the folder
      stays "1 item macOS wouldn't free" (Mac results for f3a5357: it was counted as freed, 50 + 5 of
      55). The error mapping is in Core (`EvictionSummary.outcome(of:provider:)`), tested with the bare
      error the completion handler gave (no userInfo). The summary log line counts libraries as the row
      does: "N of M libraries freed whole, K kept items".
    - The count of libraries is of those freed whole; a library that kept items is named after it
      ("Freed up space in 23 libraries; L144: …"), not counted in it.
    - Without an item-by-item pass, what is left is one reason per library, the most actionable first: "has changes not yet uploaded"
      (`unsyncedEdits`, `NSFileWriteNoPermissionError`), "busy syncing, try again in a minute" (EBUSY),
      or "macOS didn't say why (<code>)". No list of guesses.
    - Every refusal is logged publicly with its whole error chain (`Redact.code`: domain and code at each
      `NSUnderlyingErrorKey` and `NSMultipleUnderlyingErrorsKey` level), by item id. Library names stay
      out of the log.
  - **Reporting.** While it runs the panel shows "Freeing up space… 3 of 24 libraries" with a spinner.
    When it ends, a notification says the outcome at once ("Freed 3.2 GB in 23 libraries. They stay on
    the server. Kept: <library>: busy syncing, try again in a minute."), and a result row with a close
    button stays in the panel: a check when every library was freed, an info sign when some kept files.
    Only a run that freed nothing goes in the problem row. The amount is the growth of the home volume's
    free space for important use, read before and 1 s after; it is left out when it didn't grow.
    Without notification permission the panel's rows are the fallback, and the log says so. The result
    row is not a Needs a look item and is never counted as one.
- **Needs a look count and list.** The header's "N items need a look" and the footer's "! N" both open
  the Needs a Look window, which lists the rows of the listed accounts, each with its reason and its
  actions (Retry, Show in Finder, Mark as Resolved and so on). The count is taken from the same accounts
  (`NeedsALookCount`), so it always matches the rows; a status file left by a removed account used to
  count with no row to show for it. Opening the list logs the counted rows by kind and id, no names.
- **Pause (`SyncPause`).**
  - A flag file, `paused.json`, sits in the App Group container, so it holds across launches of the app
    and the extension. It is written by the footer's Pause button (Resume when paused).
  - The engine's gate (`SyncEngine.setPaused`, `admitFetch`, `PausedFetches`, tested). It works the way
    iCloud Drive's pause does: uploads and bulk downloads wait, but a file someone opens comes down.
    - A whole-file fetch the system asks for by itself (`isSystemRequest`: materializing a pinned
      folder, a recursive download) is refused at once with `EngineError.pausedFetch`. It reaches the
      system as Cocoa's `NSFileReadUnknownError` with the sentence "Seafile is paused, so it isn't
      downloading this now…", not as `serverUnreachable`, so it holds nothing else.
    - A whole-file fetch for a person or an app is admitted: at most 3 started in any 30 s and 2 at a
      time, so selecting a folder's files in Finder can't turn into the bulk download Pause is for. The
      next one is refused at once the same way, with the public line "paused: download refused (…)".
    - What the person sees of a refusal: Finder showed only "error -36, The operation can't be
      completed" for the Cocoa read error, not its text (Mac results for 5ddf70f). The error also
      carries a failure reason and a recovery suggestion, in case a presenter reads them; no public
      domain or code is documented to make Finder show a provider's text, and with them set Finder still
      showed only -36 (Mac results for 41b9352). So the notification is the way the person hears it: the
      status file counts the
      refusals since Pause began (`pausedRefusals`), and the app sends one notification per pause per
      account: "Seafile is paused; some files will download after Resume." The log line "to system:
      pausedFetch …" now carries that fixed sentence publicly, and so does the extension's own line
      before it ("pausedFetch EngineError.pausedFetch: pausedFetch").
    - Partial fetches (a video or a large file read in parts) are always admitted; read-ahead still
      limits them to what is read.
    - A download already running when Pause comes stops at its next block with `pausedFetch`, and its
      half-written file is removed, unless it was admitted while paused.
    - Writes (create, modify) are journalled and answered early at once (no in-call upload), so the
      program that saved isn't kept waiting; they are sent after Resume. Renames, moves and deletes go
      ahead: they are metadata, and holding them would make Finder show an error for a change that
      costs nothing.
    - A rename or move of a file whose edit is held by Pause goes ahead of the edit (Mac results for
      5ddf70f: an edit, then a rename and a move, reached the server only at Resume, because the move
      waited here for the edit: one write per item). The move is sent at once with the edit kept open
      (`begin(keeping:)`), and the edit is then aimed at the file's new path (`followMove`; an upload
      session it started for the old path is dropped). It is sent after Resume. A move into another
      library, and a Put Back, still wait for the edit: the server's cross-library move refuses an item
      with changes not yet uploaded. A create not yet sent was already retargeted (`retargetEarly`).
      The scratch-server test `pausedMoveGoesAheadOfAHeldEdit` covers it. If a move still waits on a
      Mac, it is fileproviderd's: there is no public way to make it send a change sooner. A write that can't be answered early (a package's tree, which goes up in the call)
      is refused with `EngineError.paused`, given to the system as `cannotSynchronize`: that item stays
      pending and is retried, and nothing else is held.
    - Background uploads are cancelled at once and left pending, with their upload session kept (no
      DELETE). Resume runs recovery, which continues them from the server's offset.
  - The extension reads the flag at every request (`ready()`), every second while it runs, and before
    recovery at start.
  - **Why no disconnect and no serverUnreachable** (Mac results for 081c225: with Pause on, opening a
    file that wasn't downloaded failed with "Operation timed out" after about 9 s; the app had logged
    "pause: domain disconnected" for both domains). Up to 081c225 the app disconnected each domain
    (`NSFileProviderManager.disconnect(reason:options: .temporary)`; Apple: "the user can continue to
    browse its content, but the extension no longer receives updates about changes"), and a paused
    request was answered `serverUnreachable`, which makes the system hold the domain's requests until
    `signalErrorResolved` ("As soon as you resolve the underlying error, call this method to tell the
    system to retry the original action"). Either one holds every read in the domain, so an open waited
    until it timed out. Pause is now held only in our code. Pause and Resume both call `reconnect()`
    (undoing the disconnect older builds made; an error just means the domain wasn't disconnected) and
    `signalErrorResolved(serverUnreachable)`, both logged publicly ("pause: paused; domain connected …").
    The incident's question, whether the system would relaunch the extension for a transfer, is
    answered by the gate: a relaunched extension reads the flag first and refuses what the system asks
    for itself.
  - The app's uploads (`UploadAgent.setPaused`) stop at once and start nothing until Resume. The heartbeat
    goes on, so the extension's fallback doesn't take them either.
  - While paused, the app's launch-time and back-online `signalErrorResolved` calls and its extension
    wake are skipped.
  - The menu shows Paused at once (`shown(paused:)`), ahead of "Can't reach the server". The app's upload
    line reads "2 files to upload, 1.4 GB left".
- **Disk-space guard (`DiskGuard`).**
  - The margin is 10% of the volume, at most 20 GB.
  - A download is refused before its first byte (`EngineError.lowDiskSpace`, reported as Cocoa's
    `NSFileWriteOutOfSpaceError`) when the bytes still to come for every download in flight, plus this
    one, would leave less than the margin free.
  - Running downloads look again every 64 MiB written (other programs fill the disk too) and stop the
    same way.
  - The free space is `volumeAvailableCapacityForImportantUsageKey` (which counts what the system can
    purge, as Finder does) of the volume holding the system's temporary directory for the domain.
  - A refusal records sizes only in the state store's meta table and adds one Needs a look row: "Downloads
    stopped: this Mac is low on space. X is free and Y more was asked for; Seafile keeps Z free…", with
    Free Up Space and Mark as Resolved. It also adds "· Downloads stopped: low on space" to the account's
    line, and the public log line "download refused|stopped: low on space (X free, Y to download, Z kept
    free)".
  - The row goes by itself once a download at least as large fits again.
- **Downloads in the menu.** The status file carries `downloads` (files and bytes left), updated within
  half a second of each 64 MiB. The account's line adds, for example, "· Downloading 3 files, 2.1 GB
  left". Older status files decode with both new fields nil.
- **Files read in parts** (Mac results for fc99e08: none of a 1 GiB sequential read showed in the menu,
  and the app logged nothing for downloads). A partial fetch counts with its item, one file per item.
  While the item is read in order (`ReadAhead`: the last fetch followed the one before), it counts with
  what is left of it to its end. A read that jumps (scrubbing a video) counts only while its fetch is in
  flight, with that fetch's size (cd8f1ea: "left" jumped with the offset, and a scrubbed file stayed
  counted for 15 s). The status file is written after each partial fetch, and the app logs the line when
  it changes: "menu line: Downloading 1 file, 900 MB left" or "menu line: nothing to download".
- **Read-ahead (`ReadAhead`, tested).** The same read came as 128 partial fetches of one 8 MiB block, one
  after the other ("asked 8388608..<8912896 align 16384, served 8388608..<16777216"), each with its own
  layout lookup and round trips. Apple: the range passed to the completion handler "must contain the
  requested range" (fetchPartialContents), so we may serve more. A partial fetch that starts within one
  block of where this item's last one ended, of the same version, within 15 s, is served twice the last
  one's size: 16 MiB, 32, 64, then 128 MiB at most, aligned as before and cut at the file's end. 1 GiB
  is then about ten fetches, each with six blocks in flight. Any other read (a jump, another version, a
  pause) gets what it asked and starts small again, so scrubbing a video or reading a header costs no
  more than before. The disk guard covers each fetch's full size. Not done: prefetching the next range
  between fetches (it would need a cache the system doesn't know about, in the extension's memory limit).
  The public line is "partial: asked A..<B, served C..<D of N (range), read ahead to E".
- **Fetch log.** "fetch <id>: N bytes for <program> (viewer, system)" is public, with no names. The
  engine's own fetch lines are public too ("whole: N bytes", "partial: …"; fc99e08 showed
  "fetch: <private>").
  `requestingExecutable` is nil unless an MDM profile installed the app (Apple), so the program is mostly
  "unknown". `isFileViewerRequest` and `isSystemRequest` still tell a Finder request from a system one.
- **Not done.**
  - Pause is one switch for all accounts.
  - Free Up Space evicts whole libraries; for one folder, Finder's Remove Download does it.
  - No PrivacyInfo.xcprivacy declares the disk-space API (a required-reason API, reason E174.1). It is
    needed only for App Store distribution; the app ships with Developer ID.

### Open (VERIFY-ON-MAC)

- Finder shows Remove Download on a downloaded file, a folder and a library. It works on each, and the
  item reads as not downloaded afterwards. A pinned item doesn't offer it.
- Free Up Space on an account with a pinned folder and an unsaved edit: the message counts what was kept,
  and the log shows the codes.
- Pause during a large download: it stops within about a second, the menu says Paused, and Finder's item
  isn't left half-downloaded. Resume: the download starts again when the file is opened.
- Pause survives quitting the app and a restart.
- The system's side of Pause: what Finder shows for a disconnected domain, whether opening a dataless
  file is refused at once, and whether `reconnect()` brings everything back.
- The disk guard: on a volume with less free space than a large file plus the margin, the download is
  refused with the row; Free Up Space, then opening the file again, works.
- The fetch log line during a Finder copy of a folder: viewer and system flags, and the sizes.

## App and extension

They share an App Group container (accounts, status files, the per-account state directory) and a keychain
access group (account tokens). The app never syncs files. It signs in, writes the account list, adds the File
Provider domain, shows the status the extension writes, and runs folder imports. It asks the extension to act
(sync now, pin, retry, dismiss, hide libraries) through a command inbox file plus a working-set signal, so
nothing is lost if the extension isn't running.

In the extension process there is one runtime (engine, staging area, watcher) per domain, shared by every
extension instance the system makes for it and torn down by the last one's invalidate; a runtime made while
the previous one is still closing builds its engine only after that close, so one state database never has
two engines (finding 213). A change enumeration waits at most 8 s for the catch-up, really (finding 208).
Finder's Trash uses a small generation anchor; the ids each generation held are kept in state.db (the last
16), and an older anchor is answered syncAnchorExpired (finding 212).

Round 2, daily use (findings 198-207):
- The root (the list of libraries) allows nothing to be added: a folder made there became a library Finder
  could not rename or delete, and a file failed quietly. Libraries are created in the app (Settings, New
  Library…); the extension refuses a create at the root unless it names an existing library, which a
  re-import does (205, 82).
- The status file is written after every journal transition and at the end of each request, not only on
  the 15 s loop; the app takes a "Syncing" file with nothing waiting that is over 3 minutes old as up to
  date, and counts the system's pending set (enumerated at most every 30 s) (203). The file carries the
  journal by state and the open and failed writes, for Diagnostics, which can also be saved to a file (204).
- A failed write has one Needs a look row (no second conflict row), with a public failure category
  (quota, read-only, name, too large, unreachable, server error, refused) and a sentence for it; writes
  that keep failing make the state "Can't upload N items", not "Syncing" (200, 201). Don't Upload is kept
  per path and content: the same content offered again is answered excluded-from-sync (202).
- Only libraries the system opened are watched (notification tokens, polls); a search reads hits only
  from them, never loads a whole library, and stops when the system invalidates it; failing polls back off
  up to 16x, and the wait ends as soon as push connects or another request answers (206, 207, 266). Packages (.rtfd, Pages, .band…) are directories, created and shown as such (198).

### Platform limits in the app

- **Finder's Trash** (findings 151, 160, 167, 175-177). The domain syncs the trash (`supportsSyncingTrash`),
  so Move to Trash reaches the extension as a reparent to `.trashContainer`. The item goes to the
  library's trash on the server, which keeps it for its retention period. The FileProvider SDK header
  (27.1 SDK) says of `supportsSyncingTrash`: "On macOS, this is surfaced to the user as the Trash in
  Finder … defaults to YES". Nextcloud's client sets only that, and its users see trashed items in the
  Mac's Trash. The earlier note here that no documented setting exists was wrong.
  - Status: works for a freshly registered domain (seen on macOS 27 on af4c6f4). Its `.Trash` is
    writable and Move to Trash asks for nothing. The trashed item shows in Finder's Trash window with its
    tags, and older items trashed in that account showed too.
  - A domain registered before the container had its current capabilities stays read-only: dr-x------,
    with a Touch ID prompt on Move to Trash. A change-log reset and a trash container signal (format 5)
    didn't change it.
  - So format 6 registers each older domain again, once:
    - It is removed (edits not yet uploaded kept) and added back under the same identifier and the same
      display name the system has, so its folder keeps its path. Today's naming rules are not applied.
    - It is then re-imported and its trash container signalled.
    - This runs only when nothing is pending (the system's pending set, our open and failed writes);
      otherwise it waits for a later launch, and the log says so.
    - Our own state (identifiers, keep-downloaded pins, Finder tags, Needs a Look, trash records) lives
      in the app group and is untouched.
    - Downloaded file contents are not kept: the new domain fetches them again when opened, and pinned
      items download again.
    - The remove (`.preserveDirtyUserData`) returned a folder on every domain on the Mac, although
      nothing was pending. Apple's documentation doesn't describe the returned URL. A returned folder
      that holds no files is removed. One that holds files, or can't be read, is left where it is, and
      the menu shows it with Show in Finder (finding 184).
    - A domain added again may start turned off on some systems. It is then turned back on in System
      Settings (Setup notices).
  - The trash container has Nextcloud's capabilities (enumerate, delete, rename, reparent, write,
    trash), plus adding items, and says it is owner-writable. A rename or write of the container itself
    changes nothing. Deleting it forgets our records and keeps the container. Nothing can be created in
    it.
  - What a trashed folder held is kept at the moment of the trash, under the identifiers the system
    knows (177). The system was never seen to list a trashed folder.
  - The extension logs publicly when the system asks for the trash container item, when it creates the
    trash enumerator and when it lists a trashed folder.
  - Fallback, and the documented way back until the Trash window shows our items: Settings › Accounts ›
    Restore Deleted Files, which opens the library's trash on the website.
- **Keep-both copy names carry the device name** (finding 169c). A copy this Mac makes is named
  "<name> (<device name>, <date>)<.ext>". The device name defaults to the Mac's computer name and can be
  changed under Options when signing in. The copy is uploaded, so anyone the library is shared with sees
  that name. Copies the server makes use the account's username instead ("SFConflict <user> <date>").

- **A hidden menu bar item** (finding 157). macOS 26 lets a person hide any app's item under System
  Settings › Menu Bar. No API reports that switch. The app infers it from its own status bar window
  (`NSStatusBarWindow` visible and not occluded) and logs what it saw. When that reads hidden at launch
  and there are accounts, Settings opens, as a reopen does. When the window can't be found, the app does
  nothing (no Settings at every login on a guess). Measured on the Mac (finding 164): a hidden item's
  status window is visible but occluded, and an item turned back on stays occluded in the running
  process; removing and re-adding it (`MenuBarExtra(isInserted:)`) didn't bring it back. So a reopen with
  the item still reading hidden starts the app again (not within a minute of starting, so there is no
  loop), and the new process opens Settings, which is what the reopen asked for (handoff VERIFY 94).
- **Keyboard navigation** (finding 150). Tab reaches buttons, checkboxes and pop-up menus only when
  System Settings › Keyboard › Keyboard navigation is on; otherwise it moves between text fields and
  lists only. The app adds focus sections (each account, each footer row, the Settings list and detail)
  and makes the menu panel key when it opens, but cannot change that setting.
- **Window activation** (findings 168, 172). Since macOS 14 activation is cooperative. Apple documents
  that `NSApplication.activate()` and `NSRunningApplication.activate(from:options:)` are requests that
  don't guarantee activation, and that the app in front should yield first; Finder doesn't. As a
  menu-bar-only (accessory) app, our requests made after the menu panel closed were refused, and windows
  opened behind Finder. The app now asks during the person's click, before the panel closes. If the
  first check (150 ms) still finds it inactive, it switches to the regular policy, so a Dock icon shows
  while one of its windows is open, and asks again. It returns to accessory when the last window closes.
  The open panel for Import goes the same way. `activate(ignoringOtherApps:)` is deprecated in macOS 27
  and isn't used. Every check logs `activation <window>: path=click|request|regular active= key=`.

### When the Finder extension is missing or off

A Mac check found the extension unregistered after an install. The same state comes from turning it off
in System Settings. Every Free Up Space library then failed with "NSFileProviderErrorDomain -2001 <
-2014" (providerNotFound, with -2014 under it), the orange row listed all 24, and the header still said
"Up to date" from the extension's last status file. The sandboxed app can't run `pluginkit`, so it asks
the system (`ExtensionHealth`, tested):

- **Detection.** At launch, every 30 s, and when the app becomes active, `checkSetup` reads the domain
  list (`NSFileProviderManager.domains()`: a domain with `userEnabled` false is off) and calls
  `getUserVisibleURL(for: .rootContainer)` on the domain's manager. This call goes to the system for the
  domain and doesn't start the extension. An error that is, or has under it, NSFileProviderErrorDomain
  -2001 or -2014 means the extension isn't there. Free Up Space reports the same when evictItem fails that
  way. Changes are logged publicly: "finder extension: off for <account ids>".
- **What the person sees.** One notice for the account, with Open System Settings: "Seafile's Finder
  extension isn't running. Turn it on in System Settings › General › Login Items & Extensions › File
  Providers, or reinstall Seafile." The account's line reads "Not syncing: Finder extension is off",
  whatever its last status file said. The header shows the same line ("1 account not syncing: …" when only
  some accounts are off), ahead of "N items need a look", and the icon shows can't-sync. It clears at the
  next check after the extension is back, within 30 s.
- **What the Mac check showed (6eac60c).** Turned off in System Settings, the domain list's
  `userEnabled` went false and was seen within a minute. The root-folder probe never failed, so it
  produced no "missing" line. The unregistered state couldn't be reproduced with `pluginkit -r` or
  `lsregister -u`; it seems to come only from deleting the registered build's copy in the middle of an
  install. Whether the probe sees it is unknown. Kept for it are the probe and Free Up Space's
  -2001/-2014 handling.
- **Free Up Space** stops at the first library refused that way. It shows the one sentence above as its
  problem, with Open System Settings, instead of a reason per library. With the extension only turned
  off, it still works: `evictItem` goes through NSFileProviderManager, which doesn't need the domain
  `userEnabled` (the app's `manager(_:)` doesn't check it), so it frees as usual.
- A library or folder freed when it is evicted again logs "freed on the second try". A folder that is still
  refused logs "still refused on the second try". A refused folder with kept items inside (pins) isn't
  tried again: its refusal is counted through those items, and the log says "refused because of N kept
  item(s) inside it". That was L144's top-level folder in 980115f and 6eac60c. Its 256 came with the five
  pinned items under it, so the tally of 50 freed and 5 pinned was right, and no retry ran.
- **Notice layout.** A notice's words sit on their own line with the button under them, and the
  account's text column takes the width before the trailing buttons. Side by side, the words were squeezed
  to two or three letters a line (6eac60c). There is no SwiftUI layout test on Linux; the Mac check covers
  it.

## Updates

The app updates itself with [Sparkle 2](https://sparkle-project.org) (pinned exactly, 2.11.0, in
`Apple/project.yml`; 2.7.3 is the floor for its security fixes). Sparkle is linked into the app target only;
the extensions never update anything. Linux type-checks `Apple/App/Updater.swift` against a Sparkle stub
(`Apple/Stubs/Sparkle`).

- **Feeds and keys.** `SUFeedURL` (stable), `SeafileBetaFeedURL` and `SUPublicEDKey` come from
  `Apple/Config/Updates.xcconfig`. The repository has placeholders (an `.invalid` host, an empty key); the
  real values go in the gitignored `Signing.local.xcconfig`. A build without them never starts the updater
  (`UpdateFeed`), so a build from a fresh clone checks nothing. The private EdDSA key stays in the
  releasing Mac's keychain.
- **Sandbox.** As Sparkle's sandboxing guide says: `SUEnableInstallerLauncherService` on, and the
  `com.apple.security.temporary-exception.mach-lookup.global-name` entitlement with
  `$(PRODUCT_BUNDLE_IDENTIFIER)-spks` and `-spki`. The Downloader service is off: the app already has
  `network.client`.
- **Checks and installs, without asking.** `SUEnableAutomaticChecks`, `SUAutomaticallyUpdate` and
  `SUScheduledCheckInterval` 86400 (daily); `SUVerifyUpdateBeforeExtraction` on. Sparkle verifies the
  update's EdDSA signature and its Apple code signature against the installed app.
- **Channels.** `SeafileUpdateChannel` (xcconfig `UPDATE_CHANNEL`, default stable) is the build's default;
  a Mac's own user default of the same name overrides it (`UpdateChannel.resolve`). A promotion copies the
  same signed build from beta to stable, so the channel can't live only in the bundle. Beta Macs get the
  beta feed through `feedURLString(for:)`.
- **When it installs** (`UpdateGate`, `UpdatePolicy`, in SeafileCore and tested). The gate is clear when
  no domain has pending writes (the journal's pending or sent entries, or what the system still holds), a
  transfer in flight (a status file older than 180 s doesn't count: the extension has stopped), or a held
  delete in Needs a look. After a background download, `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`
  takes the install over. Beta installs as soon as the gate is clear; stable installs between 02:00 and
  06:00 local time with the gate clear. A held install looks again every minute.
  `updater(_:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)` holds any relaunch until the gate is
  clear. Sparkle still installs a downloaded update when the app quits; that path doesn't go through the
  gate. It's safe because pending writes, the staging area and the store live in the App Group, not in the
  bundle, and every write is journaled and conditional, so a cut-off write is retried, not duplicated.
- **After an update.** The first launch of a new build logs `updated from <old> to <new> (<sha>)` and asks
  each domain to sync. The existing domain-format upgrade runs as at every launch.
- **Versions.** `CFBundleVersion` is `git rev-list --count HEAD` on the public main (linear, so it only
  rises), and `SeafileGitCommit` is the short sha. `scripts/release.sh` passes both to xcodebuild; they
  are never edited by hand. A build from Xcode says build 1, commit `dev`. Every request's User-Agent is
  `seafile-provider/<marketing> (<build>; <sha>)` (`BuildInfo`), from the app and the extensions alike, so
  the server log shows which build each Mac runs. Settings › General and Diagnostics show the same.
- **Rollback.** Sparkle never downgrades. A rollback is the old code under a new build number: a revert
  commit on main. That build then opens the store the newer one wrote, so store changes must be additive:
  new tables, and new columns that are nullable or have a default. Every insert and select names its
  columns, so a column added later doesn't break an earlier build. `meta.schema` is the highest schema
  that wrote the store, and no build lowers it. `meta.schema_compat` is the oldest schema that can read it.
  A change an older build would misread raises `StateStore.compatVersion`. An older build then refuses the
  store before changing anything (`StateStore.OpenError.newerStore`), and the menu says "Update Seafile to
  keep syncing". `StoreCompatibilityTests` covers all three cases: the previous schema opens, a newer
  additive store opens, and a newer incompatible one is refused.
- **Releasing.** `scripts/release.sh` runs on the Mac. It refuses a dirty tree and a commit not on
  `origin/main`. It archives Release, exports Developer ID (automatic signing), notarizes
  (`notarytool --keychain-profile`), staples, zips with `ditto --norsrc --noextattr --keepParent`, and
  checks that the keychain's EdDSA public key is the app's. It then signs with Sparkle's `sign_update`
  from the SwiftPM artifacts and writes the appcast `<item>`. The item has `sparkle:version`,
  `sparkle:shortVersionString`, `sparkle:minimumSystemVersion` 26.0, the commit, the sha256, and the
  enclosure's length and `sparkle:edSignature`. Every key is named by a parameter. Before publishing,
  `scripts/verify-release.py` checks the zip against the item: sha256, the ed25519 signature with the
  public key, and the version above the current feed's. It also checks that the XML is well-formed and
  has no DTD.

## Security model

- Account tokens live only in the keychain (data-protection keychain, shared access group). Never in files,
  logs, or the status file. Sign-out deletes the token.
- Passwords are sent once to obtain a token and not stored. SSO uses Seafile's client SSO flow in an
  `ASWebAuthenticationSession`; the app polls for the token.
- HTTPS is required unless the person explicitly allows plain HTTP; loopback is exempt for testing.
- App and extensions are sandboxed with the minimum entitlements: network client, App Group, keychain group
  (the app also has Sparkle's two mach-lookup exceptions for its installer, see Updates);
  the app also has access to files and folders the person picks (user-selected read-write): folders for
  import (read only in practice; security-scoped bookmarks) and the file "Save Diagnostics…" writes (finding
  204).
- Diagnostics redact tokens and query strings; the diagnostics report contains host names and counts, never
  file contents or credentials.
- Encrypted libraries are not synced (their keys would have to live on the Mac); they are listed with an
  "open in browser" action.
- Nothing is ever deleted locally because of an ambiguous server state (ADR-001, rule 4). A re-import
  never answers nil for an item the server never had (the system would delete it), and the app's
  whole-domain re-import waits while anything is not on the server yet (finding 85).
- Downloaded files and Gatekeeper: macOS quarantine marks files from elsewhere, so Gatekeeper and Terminal
  ask before opening an executable or a .command. The extension cannot set the attribute itself:
  setxattr fails in the sandbox. The system's clone of a fetched temp file drops its attributes, so
  `LSFileQuarantineEnabled` alone does not reach Finder. What remains is the item's
  `extendedAttributes`, with `com.apple.quarantine` declared in
  `NSExtensionFileProviderAdditionalSyncableExtendedAttributes` (Apple, NSFileProviderItem.h). Whether the
  system applies that name is unconfirmed (handoff VERIFY 40). If it does not, files from a shared
  library open without the "downloaded from the internet" prompt: a platform limit. The proposed
  alternative is a notice in the app for executables in shared libraries (not built).

## Optional server-side improvements

The client works with a stock Seafile server. These make it better; none is required.

- **Notification server** (`ENABLE_NOTIFICATION_SERVER=true`, its container, a websocket route in the reverse
  proxy). Changes appear in seconds instead of at the next poll; less polling load.
- **HTTP/2** on the reverse proxy: fewer TLS handshakes for parallel block downloads.
- **A version-checked update** (the "expected_file_id extension"): an `update-api` that takes the expected current
  file id and answers 409 when it differs. Without it the client checks the version just before uploading, which
  leaves a small race window; with it the server enforces the check atomically. The client speaks this protocol:
  - form field `expected_file_id` (40 hex) on the update upload; a stock server ignores it;
  - match: the normal answer (the bare new file id);
  - mismatch, checked both before indexing and again at commit time: `409`, header
    `X-Seafile-Current-File-Id: <id>`, message `file changed on the server; current_file_id=<id>`;
  - malformed id: `400`.
  The client turns the 409 into a conflict and keeps both copies (the server's stays; the local one is uploaded
  under a conflict name).
  What is guaranteed, with and without it (finding 153):
  - With the extension (patch 0008), nothing is overwritten: an update whose base isn't the current version is
    refused at commit time, and the client keeps both (the server's version keeps the name).
  - Without it, a version saved elsewhere between the client's check and its commit is replaced by ours, but
    it is not lost. After every update the client reads the library's commit chain (not the file history API,
    which scans a fixed number of commits). Every version between the one it edited and its own is committed
    again beside the file, named after whoever saved it and when (`name (editor, date).ext`), from the same
    file object, so the bytes are theirs. Each copy gets a Needs a Look "kept both" item and the batched
    notification. Journal recovery runs the same check again before an interrupted update is finished, and a
    version already in the folder under any name (an earlier copy, or Seafile's own SFConflict copy) is not
    copied twice. Nothing is deleted. The window itself is one round trip: the version is checked again just
    before the commit. The remaining difference is who holds the name: without the extension the latest
    commit (ours) does; with it, the server's version does.
- **Video thumbnails** (server option + ffmpeg) for Finder previews of videos.

### The house fork's features (finding 245, tag house-13.0.32-0011)

The client targets our fork (owner decision, 2026-12-19) and uses each of these only when `api2/server-info/` lists it
(re-read with the file-id check, at most every 10 minutes); without it the earlier paths stay as the
fallback. Contract: the fork's client contract (seafile-server fork, branch house/13.0.32).

- **conditional-ops**: renames, moves (including into another library) and deletes of a file name its base
  version in `expected_id` (`expected_ids` for sync-batch-move); a delete of a file or folder names the id it
  just compared (a folder's is its fs id, so anything added or changed inside since refuses it). A 412
  `precondition_failed` becomes the same conflict the client-side check raises (a delete: refused, "changed
  on the server"), or done when `current_id` is null (gone). The check-then-act guards of 189-191 and 190b
  run first as before; the server closes the window between check and act. Folder renames and moves are
  unconditional (a folder's id changes with anything inside, which is no reason to refuse a rename).
- **upload-sessions**: a create or update over one chunk (8 MiB) goes through `seafhttp/upload-session`:
  created with `expected_file_id` for an update (`replace: false` for a create), sent by offset, committed,
  verified against the locally computed file id. The session id is recorded in the journal entry
  (`upload_session`, schema 9) before any byte is sent, so a retry or relaunch continues from the server's
  offset; it is cleared at commit, and a spent session (file changed, name taken) is deleted. A create
  whose name is taken falls back to the block path, which keeps both. Large creates no longer take the
  block path (188) on such a server; stock servers still do.
- **case-insensitive-names**: per library (`case_insensitive_names` in each library-list entry, else repo
  info, cached 10 minutes; for a move into another library, the target's). Moves and new folders look the
  target up ignoring case (NFC of the folded name, matching the fork's fold vectors, Cherokee left apart): a
  rename or move onto a name held in another case is refused (Finder's name-taken), a new folder merges into
  the one there, and a case-only rename of the item itself is allowed. A server `409 name_collision` maps to
  Finder's name-taken and the Needs a look reason `nameCollision`. When the server refuses first (a twin made
  since the look): a new folder is handled as if the twin had been seen (merge, or keep both), and a move
  puts the item back where it was (out of its parking name, back to the source folder or library) before
  reporting the refusal, as a refused rename leaves things. (Without the lookup, Seahub picked "Name (1)" and
  the client recorded the name it asked for.)
- **non-bmp-names**: a new folder, rename or move to a name with emoji (U+1F300...U+1FAD6, the range
  upstream Seahub refuses there; uploads are not checked) is refused locally with a sentence unless the
  server lists it; with it they go through as any other name.
