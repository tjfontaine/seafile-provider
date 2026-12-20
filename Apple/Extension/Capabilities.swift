// Optional File Provider protocols, each in its own extension so a signature that turns out different on
// the Mac can be fixed (or the conformance dropped) without touching the rest.

// MARK: partial contents (large media opened by apps that read ranges)

/// Apple's contract (fetchPartialContents discussion): the temp file holds the retrieved range at the
/// same offset as in the original; space before it may be sparse, and the file ENDS where the range ends
/// (finding 83: a full-size sparse file is refused with EINVAL / cannotMaterialize, Apple developer
/// forums thread 802063, against the documentation's "after" may be sparse); the range starts and ends on multiples of
/// `alignment` (or ends at end of file); with `.strictVersioning` a version we cannot serve is
/// `versionNoLongerAvailable`. The engine does all of that (EngineScratchTests.partialFetchIsSparseAlignedAndVersioned).
#if os(macOS) || os(Linux)
extension FileProviderExtension: NSFileProviderPartialContentFetching {
    func fetchPartialContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion,
                              request: NSFileProviderRequest, minimalRange requestedRange: NSRange, aligningTo alignment: Int,
                              options: NSFileProviderFetchContentsOptions = [],
                              completionHandler: @escaping (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, (any Error)?) -> Void) -> Progress {
        let done = Unchecked(completionHandler), rt = runtime, id = ItemID(itemIdentifier)
        let want = Int64(requestedRange.location)..<Int64(requestedRange.location + requestedRange.length)
        let version = requestedVersion.contentVersion, strict = options.contains(.strictVersioning)
        return run {
            do {
                let engine = try await rt.engine()
                let dir = rt.temporaryDirectory()
                let url = dir.appendingPathComponent(UUID().uuidString)
                let (item, got) = try await rt.track { try await engine.fetchPartial(id, range: want, alignment: alignment, version: version, strictVersion: strict, to: url) }
                let range = NSRange(location: Int(got.lowerBound), length: Int(got.upperBound - got.lowerBound))
                let variant: SyncEngine.PartialVariant = item.size <= SyncEngine.partialWholeFileLimit ? .wholeSmall : (got == 0..<item.size ? .wholeAsked : .range)
                let length = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
                // numbers only (no names): what was asked, what was served, which answer and the temp file's
                // length, which must end where the range ends (findings 78, 83)
                rt.log.info("partial fetch: asked \(want.lowerBound, privacy: .public)..<\(want.upperBound, privacy: .public) align \(alignment, privacy: .public), served \(got.lowerBound, privacy: .public)..<\(got.upperBound, privacy: .public) of \(item.size, privacy: .public) (\(variant.rawValue, privacy: .public)), temp file \(length, privacy: .public) bytes")
                done.value(url, FileProviderItem(item), range, [], nil)
            } catch {
                rt.log.error("partial fetch failed: \(Redact.code(error), privacy: .public) \(Redact.error(error), privacy: .private)")
                done.value(nil, nil, NSRange(location: 0, length: 0), [], ProviderErrorMapping.nsError(error))
            }
        }
    }
}
#endif

// MARK: thumbnails (server-side, images only; everything else gets the system's icon)

extension FileProviderExtension: NSFileProviderThumbnailing {
    func fetchThumbnails(for itemIdentifiers: [NSFileProviderItemIdentifier], requestedSize size: CGSize,
                         perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, (any Error)?) -> Void,
                         completionHandler: @escaping ((any Error)?) -> Void) -> Progress {
        let each = Unchecked(perThumbnailCompletionHandler), done = Unchecked(completionHandler), rt = runtime
        let ids = itemIdentifiers, px = ThumbnailPolicy.serverSize(for: Double(max(size.width, size.height)))
        return run {
            guard let engine = try? await rt.engine() else { done.value(nil); return }
            // Fetched in parallel (the engine caps how many at once); the per-thumbnail handler is called
            // from this one task only, never from several at a time (review finding 35).
            await withTaskGroup(of: (NSFileProviderItemIdentifier, Data?).self) { g in
                for fid in ids {
                    g.addTask {
                        let id = ItemID(fid)
                        guard let item = await engine.item(id), ThumbnailPolicy.worthAsking(item) else { return (fid, nil) }
                        return (fid, try? await engine.thumbnail(id, size: px)) // no thumbnail is not an error worth surfacing
                    }
                }
                for await (fid, data) in g { each.value(fid, data, nil) }
            }
            done.value(nil)
        }
    }
}

// MARK: Finder actions (declared in Info.plist under NSExtensionFileProviderActions)

enum ActionID {
    // $(BUNDLE_PREFIX).action.* in Info.plist (review finding 52)
    static var keepDownloaded: String { AppGroup.bundlePrefix + ".action.keep-downloaded" }
    static var allowRemovingDownload: String { AppGroup.bundlePrefix + ".action.allow-removing-download" }
    static var syncNow: String { AppGroup.bundlePrefix + ".action.sync-now" }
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
