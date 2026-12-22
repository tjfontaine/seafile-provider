import Foundation

struct ShareStaging: Sendable {
    let directory: URL
    private var usedNames: Set<String> = []

    init(directory: URL) {
        self.directory = directory
    }

    // Provider names are upload metadata, never filesystem paths.
    func newURL() -> URL {
        directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
    }

    mutating func uniqueName(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty || cleaned == "." || cleaned == ".."
            ? "Shared Item" : cleaned.replacingOccurrences(of: "/", with: "-")
        let stem = (base as NSString).deletingPathExtension
        let ext = (base as NSString).pathExtension
        var candidate = base
        var n = 2
        while !usedNames.insert(candidate.folding(options: .caseInsensitive, locale: nil)).inserted {
            candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            n += 1
        }
        return candidate
    }
}
