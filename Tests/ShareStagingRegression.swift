// swift -frontend -interpret Tests/ShareStagingRegression.swift Apple/ShareExtension/ShareStaging.swift
import Foundation

@main
enum ShareStagingRegression {
    static func main() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            defer { try? manager.removeItem(at: directory) }
            var staging = ShareStaging(directory: directory)
            let names = ["Report.PDF", "report (2).pdf", "report.pdf", "REPORT.pdf"]
            let expected = ["Report.PDF", "report (2).pdf", "report (3).pdf", "REPORT (4).pdf"]
            var paths: [URL] = []
            for (index, name) in names.enumerated() {
                let path = staging.newURL()
                precondition(UUID(uuidString: path.lastPathComponent) != nil)
                try Data(name.utf8).write(to: path, options: .withoutOverwriting)
                paths.append(path)
                precondition(staging.uniqueName(name) == expected[index])
            }
            for (path, name) in zip(paths, names) {
                let bytes = try Data(contentsOf: path)
                precondition(bytes == Data(name.utf8))
            }
        }
        precondition(!manager.fileExists(atPath: directory.path))
    }
}
