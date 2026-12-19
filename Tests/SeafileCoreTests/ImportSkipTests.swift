import Foundation
import Testing
@testable import SeafileCore

/// Finding 255 (Mac VERIFY 148): an import skipped a symbolic link correctly, but neither the menu row
/// nor the notification said anything was skipped.
@Suite struct ImportSkipTests {
    @Test func f255_skippedItemsAreCounted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("imp255-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: root.appendingPathComponent("b.txt"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "/etc/hosts")
        let plan = try ImportPlan.scan(root)
        #expect(plan.files.count == 2)
        let counts = ImportPlan.skipCounts(plan.skipped)
        #expect(counts == ["link": 1])

        var j = ImportJob(accountID: "a", repo: "r", libraryName: "L", destination: "/", bookmark: Data(), displayName: "imp148")
        j.complete(ImportRunner.Progress(filesDone: 2, filesTotal: 2, bytesDone: 2, bytesTotal: 2, skippedExisting: 0, failed: 0, skippedLocal: counts))
        #expect(j.doneLine == "Imported “imp148”: 2 files, 1 skipped (link)")
        let n = NotificationPolicy.importNotice(accountID: "a", jobID: j.id, folder: "imp148", library: "L", files: 2, stopped: false,
                                                reason: nil, skipped: j.skippedSummary)
        #expect(n.body == "Imported “imp148” into “L”: 2 files, 1 skipped (link).")
        // several kinds; the summary names kinds, never files
        #expect(ImportJob.summary(["link": 2, "name": 1]) == "3 skipped (2 links, 1 name)")
        #expect(ImportJob.summary([:]) == nil)
    }
}
