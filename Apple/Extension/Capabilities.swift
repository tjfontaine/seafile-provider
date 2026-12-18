// Optional File Provider protocols, each in its own extension so a signature that turns out different on
// the Mac can be fixed (or the conformance dropped) without touching the rest.

// MARK: partial contents (large media opened by apps that read ranges)

/// VERIFY-ON-MAC: whether the returned file must hold only the range's bytes (what we do) or the whole
/// file sparse-filled at the range's offset. Our ranges are aligned to 8 MiB server blocks, which is a
/// multiple of any power-of-two `alignment` up to 8 MiB; the last range may end at end of file.
extension FileProviderExtension: NSFileProviderPartialContentFetching {
    func fetchPartialContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion,
                              request: NSFileProviderRequest, minimalRange requestedRange: NSRange, aligningTo alignment: Int,
                              options: NSFileProviderFetchContentsOptions = [],
                              completionHandler: @escaping (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, (any Error)?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), rt = runtime, id = ItemID(itemIdentifier), domain = self.domain
        let want = Int64(requestedRange.location)..<Int64(requestedRange.location + requestedRange.length)
        return run {
            do {
                let engine = try await rt.engine()
                let dir = (try? NSFileProviderManager(for: domain)?.temporaryDirectoryURL()) ?? FileManager.default.temporaryDirectory
                let url = dir.appendingPathComponent(UUID().uuidString)
                let (item, got) = try await rt.track { try await engine.fetchPartial(id, range: want, to: url) }
                let range = NSRange(location: Int(got.lowerBound), length: Int(got.upperBound - got.lowerBound))
                done.value(url, FileProviderItem(item), range, [], nil)
            } catch {
                done.value(nil, nil, NSRange(location: 0, length: 0), [], ProviderErrorMapping.nsError(error))
            }
        }
    }
}

// MARK: thumbnails (server-side, images only; everything else gets the system's icon)

extension FileProviderExtension: NSFileProviderThumbnailing {
    func fetchThumbnails(for itemIdentifiers: [NSFileProviderItemIdentifier], requestedSize size: CGSize,
                         perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, (any Error)?) -> Void,
                         completionHandler: @escaping ((any Error)?) -> Void) -> Progress {
        let each = Unchecked(perThumbnailCompletionHandler), done = Unchecked(completionHandler), rt = runtime
        let ids = itemIdentifiers, px = ThumbnailPolicy.serverSize(for: Double(max(size.width, size.height)), scale: 1)
        return run {
            guard let engine = try? await rt.engine() else { done.value(nil); return }
            await withTaskGroup(of: Void.self) { g in
                for fid in ids {
                    g.addTask {
                        let id = ItemID(fid)
                        guard let item = await engine.item(id), ThumbnailPolicy.worthAsking(item) else { each.value(fid, nil, nil); return }
                        do { each.value(fid, try await engine.thumbnail(id, size: px), nil) }
                        catch { each.value(fid, nil, nil) } // no thumbnail is not an error worth surfacing
                    }
                }
            }
            done.value(nil)
        }
    }
}

// MARK: Finder actions (declared in Info.plist under NSExtensionFileProviderActions)

enum ActionID {
    static let keepDownloaded = "org.example.seafile-provider.action.keep-downloaded"
    static let allowRemovingDownload = "org.example.seafile-provider.action.allow-removing-download"
    static let syncNow = "org.example.seafile-provider.action.sync-now"
}

extension FileProviderExtension: NSFileProviderCustomAction {
    func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
                       onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping ((any Error)?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), rt = runtime, action = actionIdentifier.rawValue, ids = itemIdentifiers.map(ItemID.init)
        return run {
            do {
                let engine = try await rt.engine()
                switch action {
                case ActionID.keepDownloaded: for id in ids { try await engine.setPinned(id, true) }
                case ActionID.allowRemovingDownload: for id in ids { try await engine.setPinned(id, false) }
                case ActionID.syncNow: await engine.syncAll()
                default: break
                }
                await rt.signalWorkingSet() // new contentPolicy values make the system download or allow eviction
                done.value(nil)
            } catch {
                done.value(ProviderErrorMapping.nsError(error))
            }
        }
    }
}
