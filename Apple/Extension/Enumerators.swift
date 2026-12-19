/// Pages are offsets into the sorted child list, encoded as 8 bytes; the system's initial pages decode to 0.
enum Paging {
    static let pageSize = 500
    static func offset(_ page: NSFileProviderPage) -> Int {
        let d = page.rawValue
        guard d.count == 8 else { return 0 }
        return Int(d.withUnsafeBytes { $0.loadUnaligned(as: Int64.self).bigEndian })
    }
    static func page(_ offset: Int) -> NSFileProviderPage {
        NSFileProviderPage(rawValue: withUnsafeBytes(of: Int64(offset).bigEndian) { Data($0) })
    }
    /// Working-set pages carry the last item id delivered ("" = the first page; the system's initial
    /// page constants are not ids and read as the start).
    static func cursor(_ page: NSFileProviderPage) -> String {
        let d = page.rawValue
        guard d.first == UInt8(ascii: "k") else { return "" }
        return String(decoding: d.dropFirst(), as: UTF8.self)
    }
    static func page(cursor: String) -> NSFileProviderPage { NSFileProviderPage(rawValue: Data("k".utf8) + Data(cursor.utf8)) }
    /// The engine's anchor bytes (ChangeAnchor: change-log epoch and generation) as the system keeps them.
    static func anchor(_ data: Data) -> NSFileProviderSyncAnchor { NSFileProviderSyncAnchor(rawValue: data) }

    static func deliver(_ items: [ProviderItem], page: NSFileProviderPage, to observer: NSFileProviderEnumerationObserver) {
        let start = min(offset(page), items.count), end = min(start + pageSize, items.count)
        observer.didEnumerate(items[start..<end].map(FileProviderItem.init))
        observer.finishEnumerating(upTo: end < items.count ? Paging.page(end) : nil)
    }
}

/// Children of one container (the root lists libraries). In a replicated extension the working set
/// carries all changes, so container change enumeration only reports "nothing new".
final class ContainerEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    let container: ItemID
    let runtime: ExtensionRuntime
    init(container: ItemID, runtime: ExtensionRuntime) { self.container = container; self.runtime = runtime }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let obs = Unchecked(observer), rt = runtime, container = self.container, page = Unchecked(page)
        Task {
            do {
                let engine = try await rt.ready()
                let items = try await rt.track { try await engine.children(of: container) }
                // a trashed folder (or one inside it) asked for: public, so the Mac sees whether the system
                // ever lists one (finding 177)
                let trashed = await engine.isTrashed(container), inside = await engine.isInTrashedFolder(container)
                if trashed || inside {
                    rt.log.notice("trashed folder enumerated: \(container.raw, privacy: .public) domain=\(rt.accountID, privacy: .public) items=\(items.count)")
                }
                Paging.deliver(items, page: page.value, to: obs.value)
            } catch {
                obs.value.finishEnumeratingWithError(ProviderErrorMapping.nsError(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping @Sendable (NSFileProviderSyncAnchor?) -> Void) {
        let done = Unchecked(completionHandler), rt = runtime
        // no anchor rather than a made-up one when the engine can't answer (review finding 46)
        Task { done.value((try? await rt.engine().currentAnchor()).map(Paging.anchor)) }
    }
}

/// Everything we know, and every change since an anchor (the engine's change log generation).
final class WorkingSetEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    let runtime: ExtensionRuntime
    init(runtime: ExtensionRuntime) { self.runtime = runtime }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let obs = Unchecked(observer), rt = runtime, page = Unchecked(page)
        Task {
            do {
                let engine = try await rt.ready()
                // keyset pages over the store, no sync started (review finding 38): stable while items
                // change between pages, and the first page does not wait for every library to sync
                let (items, next) = try await engine.workingSetPage(after: Paging.cursor(page.value), limit: Paging.pageSize)
                obs.value.didEnumerate(items.map(FileProviderItem.init))
                obs.value.finishEnumerating(upTo: next.map(Paging.page(cursor:)))
            } catch {
                obs.value.finishEnumeratingWithError(ProviderErrorMapping.nsError(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let obs = Unchecked(observer), rt = runtime, anchor = Unchecked(anchor)
        Task {
            do {
                let engine = try await rt.ready()
                await rt.drainInbox(engine)
                // the app's signal after a server change lands here, often in an extension that was just
                // started: catch up first (bounded), then report (review finding 72)
                await rt.catchUp(engine)
                try await rt.authCheck() // a 401 during the catch-up is the system's answer too (finding 91)
                switch try await engine.changes(after: anchor.value.rawValue) {
                case .expired:
                    obs.value.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired) as NSError)
                case .changes(let updated, let deleted, let next, let more):
                    if !updated.isEmpty { obs.value.didUpdate(updated.map(FileProviderItem.init)) }
                    if !deleted.isEmpty { obs.value.didDeleteItems(withIdentifiers: deleted.map(\.fileProviderIdentifier)) }
                    obs.value.finishEnumeratingChanges(upTo: Paging.anchor(next), moreComing: more)
                }
            } catch {
                obs.value.finishEnumeratingWithError(ProviderErrorMapping.nsError(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping @Sendable (NSFileProviderSyncAnchor?) -> Void) {
        let done = Unchecked(completionHandler), rt = runtime
        // no anchor rather than a made-up one when the engine can't answer (review finding 46)
        Task { done.value((try? await rt.engine().currentAnchor()).map(Paging.anchor)) }
    }
}

/// Finder's Trash: what we trashed, and what changed in it since the anchor (finding 160). The anchor
/// names the ids last reported (TrashChanges), so Empty Trash is reported as deletions, and what is in the
/// library again (Put Back, a restore on the server) as updated with its new parent (finding 170).
final class TrashEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    let runtime: ExtensionRuntime
    init(runtime: ExtensionRuntime) { self.runtime = runtime }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let obs = Unchecked(observer), rt = runtime, page = Unchecked(page)
        Task {
            do {
                let engine = try await rt.ready()
                let items = await engine.trashedItems()
                rt.log.notice("trash enumerated: \(items.count) items")
                Paging.deliver(items, page: page.value, to: obs.value)
            } catch {
                obs.value.finishEnumeratingWithError(ProviderErrorMapping.nsError(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let obs = Unchecked(observer), rt = runtime, anchor = Unchecked(anchor)
        Task {
            do {
                let engine = try await rt.ready()
                // back in the library: updated (finding 170); a generation no longer kept: expired (212)
                guard let r = await engine.trashChanges(since: anchor.value.rawValue) else {
                    obs.value.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired) as NSError); return
                }
                rt.log.notice("trash changes: \(r.updated.count) in, \(r.deleted.count) out")
                if !r.updated.isEmpty { obs.value.didUpdate(r.updated.map(FileProviderItem.init)) }
                if !r.deleted.isEmpty { obs.value.didDeleteItems(withIdentifiers: r.deleted.map(\.fileProviderIdentifier)) }
                obs.value.finishEnumeratingChanges(upTo: Paging.anchor(r.anchor), moreComing: false)
            } catch {
                obs.value.finishEnumeratingWithError(ProviderErrorMapping.nsError(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping @Sendable (NSFileProviderSyncAnchor?) -> Void) {
        let done = Unchecked(completionHandler), rt = runtime
        Task {
            guard let engine = try? await rt.ready() else { done.value(nil); return }
            let items = await engine.trashedItems()
            let a = await engine.trashAnchor(items) ?? TrashChanges.anchor(items)
            done.value(Paging.anchor(a))
        }
    }
}
