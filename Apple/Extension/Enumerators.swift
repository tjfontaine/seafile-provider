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
    static func anchor(_ gen: Int64) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(rawValue: withUnsafeBytes(of: gen.bigEndian) { Data($0) })
    }
    static func generation(_ a: NSFileProviderSyncAnchor) -> Int64? {
        let d = a.rawValue
        guard d.count == 8 else { return nil }
        return d.withUnsafeBytes { $0.loadUnaligned(as: Int64.self).bigEndian }
    }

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
                let engine = try await rt.engine()
                let items = try await rt.track { try await engine.children(of: container) }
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
        Task { done.value(Paging.anchor((try? await rt.engine().currentAnchor()) ?? 0)) }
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
                let engine = try await rt.engine()
                if Paging.offset(page.value) == 0 { await engine.syncAll() }
                let items = await engine.allItems()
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
                let engine = try await rt.engine()
                await rt.drainInbox(engine)
                guard let gen = Paging.generation(anchor.value) else {
                    obs.value.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired) as NSError); return
                }
                switch try await engine.changes(after: gen) {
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
        Task { done.value(Paging.anchor((try? await rt.engine().currentAnchor()) ?? 0)) }
    }
}
