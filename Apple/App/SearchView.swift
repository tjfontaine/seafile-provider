#if canImport(CoreSpotlight)
import CoreSpotlight
import UniformTypeIdentifiers
#endif

/// Cross-library search sheet (macOS & iOS) with CoreSpotlight indexing for quick system lookup.
struct SearchView: View {
    let model: AppModel
    @State private var query = ""
    @State private var results: [(account: AccountConfig, hit: LibrarySearchResult)] = []
    @State private var searching = false
    @State private var searched = false

    var body: some View {
        Group {
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView(
                    "Search Seafile",
                    systemImage: "magnifyingglass",
                    description: Text("Find files and folders across all your connected accounts.")
                )
            } else if searching {
                ProgressView("Searching…")
            } else if searched && results.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                List(results, id: \.hit.id) { entry in
                    Button {
                        if let u = WebLinks.url(
                            server: entry.account.primaryURL,
                            repo: entry.hit.repoID,
                            libraryName: entry.hit.repoName,
                            path: entry.hit.path,
                            kind: entry.hit.isDirectory ? .folder : .file
                        ) {
                            PlatformOpen.url(u)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            StatusIconBadge(
                                symbol: entry.hit.isDirectory ? "folder.fill" : "doc.fill",
                                tint: .active,
                                size: 32
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.hit.name).font(.subheadline.weight(.semibold))
                                Text(entry.hit.parentDisplayPath).font(.caption).secondaryText()
                            }
                            Spacer()
                            if !entry.hit.isDirectory {
                                Text(ByteCountFormatter.string(fromByteCount: entry.hit.size, countStyle: .file))
                                    .font(.caption)
                                    .secondaryText()
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .searchable(text: $query, prompt: "Search files and folders")
        .onSubmit(of: .search) { Task { await runSearch() } }
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard q.count >= 2 else {
                results = []
                searched = false
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await runSearch()
        }
    }

    private func runSearch() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searching = true
        defer { searching = false; searched = true }
        var all: [(account: AccountConfig, hit: LibrarySearchResult)] = []
        for account in model.accounts where !model.isSignedOut(account) {
            let hits = await model.searchAllLibraries(for: account, query: q)
            all.append(contentsOf: hits.map { (account, $0) })
        }
        results = all
        #if canImport(CoreSpotlight)
        SpotlightIndexer.index(all)
        #endif
    }
}

#if canImport(CoreSpotlight)
/// Indexes Seafile search hits in CoreSpotlight so files appear in system search.
enum SpotlightIndexer {
    static func index(_ items: [(account: AccountConfig, hit: LibrarySearchResult)]) {
        let searchable = items.prefix(50).map { entry -> CSSearchableItem in
            let attrs = CSSearchableItemAttributeSet(contentType: entry.hit.isDirectory ? .folder : .item)
            attrs.title = entry.hit.name
            attrs.contentDescription = entry.hit.parentDisplayPath
            attrs.contentModificationDate = entry.hit.modified
            return CSSearchableItem(
                uniqueIdentifier: "seafile:\(entry.account.id):\(entry.hit.id)",
                domainIdentifier: entry.account.id,
                attributeSet: attrs
            )
        }
        guard !searchable.isEmpty else { return }
        CSSearchableIndex.default().indexSearchableItems(searchable) { _ in }
    }
}
#endif
