/// The replicated File Provider extension: one instance per domain (account). Every call is translated
/// into a SyncEngine call on a Task; the returned Progress cancels that Task. Decisions live in SeafileCore.
///
/// Signatures follow Apple's declarations (Apple/Stubs/APPLE-DECLARATIONS.md). The replicated-extension
/// completion handlers are not `@Sendable` there, so they are wrapped in `Unchecked` to cross into Tasks.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    let domain: NSFileProviderDomain
    let runtime: ExtensionRuntime
    /// invalidate releases the shared runtime once, however often it is called.
    private let released = Mutexed(false)

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        // shared with an instance for the same domain that is still alive or closing (finding 213)
        let id = domain.identifier, name = domain.displayName
        runtime = ExtensionRuntime.shared.acquire(id.rawValue) { previous in
            ExtensionRuntime(domainID: id, displayName: name, previousClose: previous)
        }
        super.init()
        let rt = runtime
        Task {
            do { _ = try await rt.engine() }
            catch {
                await rt.noteError(error) // logged with its case name and code in the clear (finding 74)
                if ProviderErrors.classify(error) == .notAuthenticated { await rt.writeSignedOut() }
            }
        }
    }

    /// The system finished a re-import (reimportItems, or the domain's own; finding 96). Held signals fire
    /// once now. Logged publicly with how long the hold had been on.
    func importDidFinish() async {
        let s = runtime.workingSetSignal
        let held = await s.isHeld
        await s.release()
        Logger(subsystem: AppGroup.bundlePrefix, category: "extension").info("import did finish (signals were held: \(held, privacy: .public))")
    }

    func invalidate() {
        guard !released.with({ let was = $0; $0 = true; return was }) else { return }
        // the last instance of the domain tears the runtime down; a new one waits for that (finding 213)
        ExtensionRuntime.shared.release(domain.identifier.rawValue) { await $0.invalidate() }
    }

    /// Runs `body` on a Task, reports progress as one unit, and lets the system cancel it.
    func run(_ body: @escaping @Sendable () async -> Void) -> Progress {
        let p = Progress(totalUnitCount: 1)
        let t = Task { await body() }
        p.cancellationHandler = { t.cancel() }
        return p
    }

    // MARK: items

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), rt = runtime, id = ItemID(identifier)
        return run {
            do {
                let engine = try await rt.engine()
                if id == .root {
                    done.value(RootItem(), nil); return
                }
                // the trash container is an item too (finding 160: noSuchItem here, and Finder's Trash
                // window never showed what we had trashed)
                if id == .trash {
                    // public, with the domain: whether the system asks at all (finding 175)
                    rt.log.notice("trash container item requested: domain=\(rt.accountID, privacy: .public)")
                    done.value(TrashContainerItem(), nil); return
                }
                guard let item = await engine.item(id) else { done.value(nil, ProviderErrorMapping.nsError(.noSuchItem)); return }
                done.value(FileProviderItem(item), nil)
            } catch {
                done.value(nil, ProviderErrorMapping.nsError(error))
            }
        }
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), rt = runtime, id = ItemID(itemIdentifier)
        let progress = Progress(totalUnitCount: 100)
        // who asked, in the clear (the incident on a trial Mac: a ~300 GB folder came down for one Finder
        // request): the request's kind and size, never a path. The program is named only on a Mac whose
        // MDM profile installed the app (Apple: requestingExecutable is nil otherwise), so it is mostly "unknown".
        #if os(macOS) || os(Linux)
        let who = request.requestingExecutable?.lastPathComponent ?? "unknown"
        #else
        let who = "unknown"
        #endif
        let viewer = request.isFileViewerRequest, system = request.isSystemRequest
        let t = Task {
            do {
                let engine = try await rt.ready()
                guard let item = await engine.item(id) else { throw EngineError.noSuchItem(id) }
                rt.log.notice("fetch \(id.raw, privacy: .public): \(item.size, privacy: .public) bytes for \(who, privacy: .public) (viewer \(viewer, privacy: .public), system \(system, privacy: .public))")
                let dir = rt.temporaryDirectory()
                let url = dir.appendingPathComponent(UUID().uuidString)
                // a plain folder has no contents to fetch (259): only a package is rebuilt here
                if item.kind == .folder, !item.isPackage {
                    rt.log.notice("fetch of folder \(id.raw, privacy: .public) refused: a folder, not a package")
                    // the system still holds it as a document from an earlier build: a row says so (268)
                    await engine.noteStuckFolder(id)
                    throw EngineError.notAllowed("a folder")
                }
                if item.kind == .folder {
                    // only a package is fetched as a whole: its tree, rebuilt in a directory (finding 250;
                    // Apple DTS: a directory URL is a supported package handoff)
                    let fetched = try await rt.track { try await engine.fetchPackage(id, to: url, asker: system ? .system : .person, progress: { n in progress.completedUnitCount += n }) }
                    rt.log.notice("package fetched: \(id.raw, privacy: .public)")
                    done.value(url, FileProviderItem(fetched), nil); return
                }
                guard item.kind == .file else { throw EngineError.noSuchItem(id) }
                progress.totalUnitCount = max(item.size, 1)
                let fetched = try await rt.track {
                    // paused: what the system fetches by itself waits for Resume; a file someone opens comes down
                    try await engine.fetchContents(id, to: url, asker: system ? .system : .person, progress: { n in progress.completedUnitCount += n })
                }
                done.value(url, FileProviderItem(fetched), nil)
            } catch {
                done.value(nil, nil, ProviderErrorMapping.nsError(error))
            }
        }
        progress.cancellationHandler = { t.cancel() }
        return progress
    }

    // MARK: writes

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void) -> Progress {
        let done = ItemReply(completionHandler), rt = runtime
        let name = itemTemplate.filename, parent = ItemID(itemTemplate.parentItemIdentifier)
        let type: UTType? = itemTemplate.contentType
        // public.directory, not public.folder: a package (.rtfd, Pages, .band, a Photos or iMovie library)
        // is a directory that is not a folder, and comes without contents like any directory (finding 198)
        // contents that are a directory are a package whatever type came with them (257): sent as a file,
        // a directory body has nowhere to go
        let bodyIsDirectory = url.map { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true } ?? false
        let isFolder = (type?.conforms(to: .directory) ?? false) || bodyIsDirectory
        // a package comes as a document: with its directory as contents (finding 250), logged publicly
        if isFolder, url != nil { runtime.log.notice("create: package \(type?.identifier ?? "?", privacy: .public) with contents") }
        // every directory create in the clear, with whether contents came and the system's template, so a
        // package that arrives without them can be told (finding 257, the photoslibrary on the Mac)
        if isFolder {
            runtime.log.notice("create: directory type \(type?.identifier ?? "none", privacy: .public) contents \(url == nil ? "none" : "given", privacy: .public) template \(itemTemplate.itemIdentifier.rawValue, privacy: .public)")
        }
        let isLink = type?.conforms(to: .symbolicLink) ?? false
        let mtime = flatten(itemTemplate.contentModificationDate)
        let mayExist = options.contains(.mayAlreadyExist)
        // file creates too, by template, with how each was answered (269c: two files in a folder never
        // finished and left no public line)
        if !isFolder {
            runtime.log.notice("create: file contents \(url == nil ? "none" : "given", privacy: .public) mayExist \(mayExist, privacy: .public) template \(itemTemplate.itemIdentifier.rawValue, privacy: .public)")
        }
        // a re-import is running: no working-set signals until importDidFinish (finding 96)
        if mayExist { let s = runtime.workingSetSignal; Task { await s.hold() } }
        let local = StateStore.LocalMetadata(tagData: flatten(itemTemplate.tagData), lastUsedDate: flatten(itemTemplate.lastUsedDate))
        // The system's URL is only valid during this call: stage our own copy first.
        let staged: String?
        do { staged = try url.map { try rt.staging.stage($0) } } catch {
            completionHandler(nil, [], false, ProviderErrorMapping.nsError(error)); return Progress(totalUnitCount: 0)
        }
        let size = staged.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? NSNumber)?.int64Value } ?? 0
        let progress = Progress(totalUnitCount: max(size, 1))
        // the system keeps the template's identifier when it replays this call after a crash (Apple:
        // createItem): the engine finds the create it repeats by it (finding 81)
        let template = itemTemplate.itemIdentifier.rawValue
        let t = Task {
            // Until the engine takes the staged copy, it is ours to remove (finding 49).
            var handedOff = false
            var body = staged
            defer {
                if !handedOff, let body { try? FileManager.default.removeItem(atPath: body) }
                if let body { rt.staging.release(body) }
                if let staged, staged != body { rt.staging.release(staged) }
            }
            do {
                // stays on this Mac without an error badge (review finding 42); junk names likewise (engine)
                if isLink { throw EngineError.excludedFromSync }
                let engine = try await rt.ready()
                // A re-import with no local content (Apple: mayAlreadyExist, url nil): matched by name, as
                // there is nothing local to lose; no match means nil, and the system drops its empty copy.
                // With content, the engine matches by content (finding 11) and by the replayed template.
                // An item the server never had (the system's own identifier: a create that failed) is
                // never answered nil, which would make the system delete it (finding 85): it is kept
                // and retried.
                if mayExist, url == nil, !isFolder {
                    let match = try await engine.existing(in: parent, name: name, isDirectory: false)
                    let answer = ReimportMatch.noContent(match: match, template: template)
                    rt.log.info("re-import without content: \(String(describing: answer), privacy: .public)")
                    switch answer {
                    case .existing: done.value(match.map { FileProviderItem($0) }, [], false, nil)
                    case .drop: done.value(nil, [], false, nil)
                    case .keep: throw EngineError.keptLocal
                    }
                    return
                }
                if mayExist, url != nil { rt.log.info("re-import with content: matched by name and content, else created") }
                // A create into the Trash with the template of a create still under way: the person moved
                // the file to the Trash while it uploaded (VERIFY 132, finding 246). That upload stops and
                // is not committed; the file stays in Finder's Trash on this Mac only. If the server had it
                // already, it goes to the library trash as any Move to Trash.
                if parent == .trash {
                    switch await engine.dropCreate(template: template) {
                    case .none: break // nothing of ours: refused below, as before (finding 175)
                    case .notSent:
                        rt.log.notice("create into the Trash: the upload under way was stopped, not sent")
                        throw EngineError.excludedFromSync
                    case .landed(let id):
                        rt.log.notice("create into the Trash: it had landed; moved to the library trash: \(id.raw, privacy: .public)")
                        let t = try await rt.track { try await engine.trash(id) }
                        done.value(FileProviderItem(t), [], false, nil); rt.signalWorkingSetSoon(); return
                    }
                }
                // never fail a create for a missing staged body while the system's URL is there (finding 81)
                if let s = body, let url { body = try rt.staging.ensure(s, from: url) }
                handedOff = true
                let file = body
                let item = try await rt.track {
                    // as the system hands it over (259): a package only when its type says so or contents came
                    // a large file is answered as soon as it is journalled, as not yet uploaded, and sent in the
                    // background ("Large uploads and cancellation", ARCHITECTURE.md): an open createItem held
                    // every fetch in the domain and the person's delete of the file; progress keeps counting
                    try await engine.create(in: parent, name: name, isDirectory: isFolder, stagedFile: file, mtime: mtime,
                                            template: template, systemPackage: isFolder ? ((type?.conforms(to: .package) ?? false) || url != nil) : nil,
                                            mayAlreadyExist: mayExist, background: true, progress: { n in progress.completedUnitCount += n })
                }
                if !local.isEmpty { try? await engine.setLocalMetadata(item.id, local) }
                // Fields the server can't keep are reported as handled so the system stops retrying them.
                done.value(FileProviderItem(await engine.item(item.id) ?? item), [], false, nil)
                rt.log.notice("create answered: template \(template, privacy: .public) is \(item.id.raw, privacy: .public)\(item.hasLocalChanges ? " (upload continues in the background)" : "", privacy: .public)")
                rt.signalWorkingSetSoon()
                if parent == .root { await rt.signalRootContainer() }
            } catch {
                rt.log.notice("create answered with an error: template \(template, privacy: .public) \(Redact.code(error), privacy: .public)")
                done.value(nil, [], false, ProviderErrorMapping.nsError(error))
            }
        }
        // upload progress by bytes accepted (review finding 40). Cancelled before it was answered: the
        // answer goes at once (Apple, createItem: "call the completion handler with (nil, [], NO,
        // NSUserCancelledError) in the NSProgress cancellation handler"), and the task stops the upload,
        // drops its session and closes the create. Answered early, the upload is the engine's: a cancel
        // then changes nothing (the system has its answer; a delete of the file stops it).
        progress.cancellationHandler = { done.cancelled(); t.cancel() }
        return progress
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
                    contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void) -> Progress {
        let done = ItemReply(completionHandler), rt = runtime
        let id = ItemID(item.itemIdentifier), name = item.filename, parent = ItemID(item.parentItemIdentifier)
        let changed = ItemFields(changedFields), base = version.contentVersion
        let mtime = flatten(item.contentModificationDate)
        let local = StateStore.LocalMetadata(tagData: flatten(item.tagData), lastUsedDate: flatten(item.lastUsedDate))
        let failOnConflict = Self.failOnConflict(options)
        // macOS 26: an app asked for this upload now (e.g. Save). We never batch uploads, so every upload
        // already goes out immediately; noted for the log only.
        if options.contains(.isImmediateUploadRequestByPresentingApplication) { runtime.log.debug("immediate upload requested") }
        // into or out of Finder's Trash, logged publicly with the time (findings 160, 161)
        if changed.contains(.parent), parent == .trash { runtime.log.notice("move to trash requested: \(id.raw, privacy: .public)") }
        // the trash container itself (a rename, a write): nothing changes, it is answered as it is (175)
        if id == .trash {
            runtime.log.notice("trash container modify ignored: fields=\(changedFields.rawValue)")
            completionHandler(TrashContainerItem(), [], false, nil); return Progress(totalUnitCount: 0)
        }
        let staged: String?
        do { staged = changed.contains(.contents) ? try newContents.map { try rt.staging.stage($0) } : nil } catch {
            completionHandler(nil, [], false, ProviderErrorMapping.nsError(error)); return Progress(totalUnitCount: 0)
        }
        let size = staged.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? NSNumber)?.int64Value } ?? 0
        let progress = Progress(totalUnitCount: max(size, 1))
        let t = Task {
            var handedOff = false
            defer { if !handedOff, let staged { try? FileManager.default.removeItem(atPath: staged) } }
            do {
                let engine = try await rt.ready()
                guard var current = await engine.item(id) else { throw EngineError.noSuchItem(id) }
                let plan = ModifyPlan.make(current: current, changed: changed, newName: name, newParent: parent, hasContents: staged != nil)
                if failOnConflict, plan.uploadContents, !current.contentVersion.isEmpty, current.contentVersion != base {
                    done.value(nil, [], false, Self.conflictError()); return
                }
                let move: (() async throws -> ProviderItem)? = plan.move.map { m in
                    { try await rt.track { try await engine.move(id, toParent: m.parent, newName: m.name) } }
                }
                var upload: (() async throws -> ProviderItem)?
                if plan.uploadContents, let staged {
                    // failOnConflict is checked against the server too, not only our map (finding 47)
                    upload = {
                        try await rt.track {
                            // large: answered once journalled, sent in the background (as createItem)
                            try await engine.modifyContents(id, baseContentVersion: base, stagedFile: staged, mtime: mtime, failOnConflict: failOnConflict,
                                                            background: true, progress: { n in progress.completedUnitCount += n })
                        }
                    }
                }
                // a move that went through stays visible even when the upload after it fails (finding 64);
                // the staged copy is ModifySteps' from here, the engine's once the upload starts (finding 70)
                handedOff = true
                current = try await ModifySteps.run(current: current, move: move, upload: upload, staged: staged,
                                                    movedButFailed: { _ in rt.signalWorkingSetSoon() })
                // tags, last-used date, favourite rank: kept here so they read back (review finding 46)
                if plan.setsLocalMetadata {
                    var m = current.localMetadata
                    if changed.contains(.tagData) { m.tagData = local.tagData }
                    if changed.contains(.lastUsedDate) { m.lastUsedDate = local.lastUsedDate }
                    try await engine.setLocalMetadata(id, m)
                    current = await engine.item(id) ?? current
                }
                if changed.contains(.filename), current.filename != name {
                    // answered with the server's name, which Finder puts back (finding 196b); public reason
                    rt.log.notice("rename not applied: case twin on the server; item answered with its server name")
                }
                // a Move to Trash the server refused (changed there, finding 251) comes back in its folder:
                // the system is asked to fetch the server's version when it differs from the one it had
                let refused = changed.contains(.parent) && parent == .trash && current.parent != .trash
                if refused { rt.log.notice("move to trash refused: \(id.raw, privacy: .public) answered in its folder") }
                done.value(FileProviderItem(current), [], refused && current.contentVersion != base, nil)
                rt.signalWorkingSetSoon()
                if id.libraryRepo != nil { await rt.signalRootContainer() }
            } catch {
                done.value(nil, [], false, ProviderErrorMapping.nsError(error))
            }
        }
        // as createItem: answered at once when cancelled, and the edit is stopped and closed (the system
        // sends it again); after an early answer a cancel changes nothing
        progress.cancellationHandler = { done.cancelled(); t.cancel() }
        return progress
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
                    completionHandler: @escaping ((any Error)?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), rt = runtime, id = ItemID(identifier), base = version.contentVersion
        let recursive = options.contains(.recursive)
        return run {
            do {
                let engine = try await rt.ready()
                if id == .trash {
                    // the container itself: empty it (our records; the server's trash keeps them) and keep
                    // the container, so the system brings it back empty (finding 175)
                    let n = try await engine.emptyTrash()
                    rt.log.notice("trash container delete: emptied \(n) item(s), container kept")
                    done.value(NSFileProviderError(.deletionRejected) as NSError)
                    rt.signalWorkingSetSoon(); return
                }
                guard await engine.item(id) != nil else {
                    // not ours yet: perhaps a create still under way, which the system names by its template
                    // (finding 246). It is stopped and not committed; one the server finished goes.
                    switch await engine.dropCreate(template: identifier.rawValue) {
                    case .none: break
                    case .notSent: rt.log.notice("delete of a create under way: stopped, not sent")
                    case .landed(let landed):
                        rt.log.notice("delete of a create that had landed: \(landed.raw, privacy: .public)")
                        _ = try await rt.track { try await engine.delete(landed, baseContentVersion: nil, recursive: recursive) }
                    }
                    done.value(nil); return // already gone
                }
                // logged publicly with the time, so a delete can be set against what Finder showed (161)
                let inTrash = await engine.isTrashed(id)
                rt.log.notice("delete requested: \(id.raw, privacy: .public) trashed=\(inTrash) recursive=\(recursive)")
                let deleted = try await rt.track { try await engine.delete(id, baseContentVersion: base, recursive: recursive) }
                // Refused (the server copy changed, or a library): the system brings the item back.
                done.value(deleted ? nil : NSFileProviderError(.deletionRejected) as NSError)
                rt.signalWorkingSetSoon()
                if deleted, id.libraryRepo != nil { await rt.signalRootContainer() }
            } catch {
                if case .notAllowed = ProviderErrors.classify(error) { done.value(NSFileProviderError(.deletionRejected) as NSError) }
                else { done.value(ProviderErrorMapping.nsError(error)) }
            }
        }
    }

    // MARK: enumeration

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        switch containerItemIdentifier {
        case .workingSet: return WorkingSetEnumerator(runtime: runtime)
        case .trashContainer:
            // public, with the domain: whether the system creates it (finding 175)
            runtime.log.notice("trash enumerator created: domain=\(self.runtime.accountID, privacy: .public)")
            return TrashEnumerator(runtime: runtime) // reports its changes (finding 160)
        default:
            // the trash lists what is in Finder's Trash (finding 151); never noSuchItem (findings 74, 75)
            switch ProviderContainers.answer(for: ItemID(containerItemIdentifier)) {
            case .items(let id): return ContainerEnumerator(container: id, runtime: runtime)
            }
        }
    }

    // MARK: macOS 26+ options

    /// `NSFileProviderModifyItemOptions.failOnConflict` (macOS 26). When set, the caller wants
    /// an error instead of our keep-both handling.
    static func failOnConflict(_ options: NSFileProviderModifyItemOptions) -> Bool { options.contains(.failOnConflict) }

    /// `NSFileProviderError.Code.localVersionConflictingWithServer` (macOS 26).
    static func conflictError() -> NSError { NSFileProviderError(.localVersionConflictingWithServer) as NSError }
}

/// The domain root: the system asks for it by identifier; its children are the libraries.
final class RootItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    var itemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    var parentItemIdentifier: NSFileProviderItemIdentifier { .rootContainer }
    var filename: String { "Seafile" }
    var contentType: UTType { .folder }
    // root allows adding sub-items: creating a folder at root creates a new Seafile library
    var capabilities: NSFileProviderItemCapabilities { RootContainer.capabilities.fileProvider }
    var fileSystemFlags: NSFileProviderFileSystemFlags { [.userReadable, .userWritable, .userExecutable] }
    var itemVersion: NSFileProviderItemVersion { NSFileProviderItemVersion(contentVersion: Data("root".utf8), metadataVersion: Data("root-v2".utf8)) }
}

/// Finder's Trash for this domain, asked for by identifier like the root (finding 160).
final class TrashContainerItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    var itemIdentifier: NSFileProviderItemIdentifier { .trashContainer }
    var parentItemIdentifier: NSFileProviderItemIdentifier { .trashContainer }
    var filename: String { TrashContainer.filename }
    var contentType: UTType { .folder }
    // as Nextcloud's trash container (finding 175); each one is harmless here (TrashContainer)
    var capabilities: NSFileProviderItemCapabilities { TrashContainer.capabilities.fileProvider }
    // owner-writable: a read-only .Trash made Finder ask for Touch ID to move into it (finding 176)
    var fileSystemFlags: NSFileProviderFileSystemFlags {
        var f: NSFileProviderFileSystemFlags = []
        if TrashContainer.fileSystemFlags.contains(.userReadable) { f.insert(.userReadable) }
        if TrashContainer.fileSystemFlags.contains(.userWritable) { f.insert(.userWritable) }
        if TrashContainer.fileSystemFlags.contains(.userExecutable) { f.insert(.userExecutable) }
        return f
    }
    var itemVersion: NSFileProviderItemVersion { NSFileProviderItemVersion(contentVersion: Data("trash".utf8), metadataVersion: Data("trash".utf8)) }
}

/// `T??` from an optional protocol property (Objective-C optional requirement) flattened to `T?`.
func flatten<T>(_ v: T??) -> T? { v ?? nil }

/// createItem's and modifyItem's completion handler, called once: the Progress's cancellation handler
/// answers NSUserCancelledError at once (Apple: "the extension is then expected to quickly call the
/// completion handler"), and the task's own answer after that is dropped, as is a cancel after the
/// answer went (a write answered early).
final class ItemReply: @unchecked Sendable {
    typealias Handler = (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void
    private let handler: Handler
    private let sent = Mutexed(false)
    init(_ handler: @escaping Handler) { self.handler = handler }
    var value: Handler { { [self] item, fields, fetch, error in send(item, fields, fetch, error) } }
    func send(_ item: NSFileProviderItem?, _ fields: NSFileProviderItemFields, _ fetch: Bool, _ error: (any Error)?) {
        guard !sent.with({ let was = $0; $0 = true; return was }) else { return }
        handler(item, fields, fetch, error)
    }
    func cancelled() { send(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)) }
}
