// Server-side name search surfaced in Finder and Spotlight's "search in Seafile" (macOS 26+).
//
// Signatures follow Apple's declarations (Apple/Stubs/APPLE-DECLARATIONS.md): `searchEnumerator(for:)`
// takes only the request; results are `NSFileProviderSearchResult`s, which FileProviderItem conforms to; the
// first page is nil. The search itself is `SyncEngine.search(_:limit:)` (name search on the server, mapped
// to known items). One page: the server answers in one go, cut to what the system asked for.
// FileProviderItem's NSFileProviderSearchResult conformance is declared with the class (Shared/Mapping.swift).

#if os(macOS) || os(Linux)
extension FileProviderExtension: NSFileProviderSearching {
    func searchEnumerator(for request: NSFileProviderStringSearchRequest) -> any NSFileProviderSearchEnumerator {
        // whether the system calls us at all (finding 87); never the query text
        runtime.log.info("search: enumerator requested, \(request.query.count, privacy: .public) characters, up to \(request.desiredNumberOfResults, privacy: .public) results")
        return SearchEnumerator(text: request.query, limit: request.desiredNumberOfResults, runtime: runtime)
    }
}

final class SearchEnumerator: NSObject, NSFileProviderSearchEnumerator, @unchecked Sendable {
    let text: String
    let limit: Int
    let runtime: ExtensionRuntime
    init(text: String, limit: Int, runtime: ExtensionRuntime) {
        self.text = text; self.limit = limit > 0 ? min(limit, 500) : 200; self.runtime = runtime
    }

    private let task = Mutexed<Task<Void, Never>?>(nil)

    /// The system is done with this search: stop asking the server (finding 206).
    func invalidate() { task.with { $0?.cancel(); $0 = nil } }

    func enumerateSearchResults(for observer: any NSFileProviderSearchEnumerationObserver, startingAt page: NSFileProviderPage?) {
        let perPage = observer.maximumNumberOfResultsPerPage
        let obs = Unchecked(observer), rt = runtime, text = self.text, limit = self.limit
        let t = Task {
            do {
                let engine = try await rt.engine()
                var hits = try await rt.track { try await engine.search(text, limit: limit) }
                if perPage > 0, hits.count > perPage { hits = Array(hits.prefix(perPage)) }
                rt.log.info("search: \(hits.count, privacy: .public) results")
                obs.value.didEnumerate(hits.map(FileProviderItem.init))
                obs.value.finishEnumerating(upTo: nil)
            } catch {
                rt.log.error("search failed: \(Redact.code(error), privacy: .public)")
                obs.value.finishEnumeratingWithError(ProviderErrorMapping.nsError(error))
            }
        }
        task.with { $0?.cancel(); $0 = t }
    }
}
#endif
