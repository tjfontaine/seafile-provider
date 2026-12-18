// Server-side name search surfaced in Finder and Spotlight's "search in Seafile" (macOS 26+).
//
// VERIFY-ON-MAC: the type names (`NSFileProviderSearching`, `NSFileProviderSearchEnumerator`,
// `NSFileProviderStringSearchRequest`, `NSFileProviderSearchResult`) come from Apple's documentation index
// (macOS 26.0); the member signatures below (`searchEnumerator(for:request:)`, `query`, the observer calls,
// and whether results must be `NSFileProviderSearchResult` rather than items) were not checked against the
// SDK. If they differ, fix them here or delete this file and the domain's `supportsStringSearchRequest`;
// nothing else depends on it. The search itself is
// `SyncEngine.search(_:)` (name search on the server, then mapped to known items).
extension FileProviderExtension: NSFileProviderSearching {
    func searchEnumerator(for searchRequest: NSFileProviderStringSearchRequest, request: NSFileProviderRequest) throws -> NSFileProviderSearchEnumerator {
        SearchEnumerator(text: searchRequest.query, runtime: runtime)
    }
}

final class SearchEnumerator: NSObject, NSFileProviderSearchEnumerator, @unchecked Sendable {
    let text: String
    let runtime: ExtensionRuntime
    init(text: String, runtime: ExtensionRuntime) { self.text = text; self.runtime = runtime }

    func invalidate() {}

    func enumerateSearchResults(for observer: NSFileProviderSearchEnumerationObserver, startingAt page: NSFileProviderPage) {
        let obs = Unchecked(observer), rt = runtime, text = self.text
        Task {
            do {
                let engine = try await rt.engine()
                let hits = try await rt.track { try await engine.search(text) }
                obs.value.didEnumerate(hits.map(FileProviderItem.init))
                obs.value.finishEnumerating(upTo: nil)
            } catch {
                obs.value.finishEnumeratingWithError(ProviderErrorMapping.nsError(error))
            }
        }
    }
}
