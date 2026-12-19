import Foundation
import Testing
@testable import SeafileCore

/// Finding 272 (Mac: 7 accounts removed): each alert said "Everything was already on the server", though
/// for one account macOS kept a Don't Upload file and a file refused for quota. They were in a folder named
/// after the account's own with the removal's date, one level down. The returned URL said empty or missing.
@Suite struct RemoveAccountTests {
    @Test func f272_keptFilesBesideTheAccountFolderAreCounted() throws {
        let dir = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let account = dir.appendingPathComponent("Seafile-q@example.invalid(h)")
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        let since = Date()
        // what macOS kept: a dated sibling, the files a level down
        let kept = dir.appendingPathComponent("Seafile-q@example.invalid(h) (12-19-26 12:21 PM)")
        try FileManager.default.createDirectory(at: kept.appendingPathComponent("Q247"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: kept.appendingPathComponent("Q247/q260.bin"))
        try Data("b".utf8).write(to: kept.appendingPathComponent("Q247/q247small.bin"))
        try Data().write(to: kept.appendingPathComponent(".DS_Store"))
        // another account's dated folder is not this one's
        let other = dir.appendingPathComponent("Seafile-other (12-19-26 12:21 PM)")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("c".utf8).write(to: other.appendingPathComponent("x.bin"))
        // the URL the system returned: missing
        let returned = dir.appendingPathComponent("Seafile-q@example.invalid(h) (Removed)")
        let o = RemovedAccount.outcome(returned, accountFolder: account, since: since)
        guard case .kept(let u, let n) = o else { Issue.record("\(o)"); return }
        #expect(n == 2 && u.standardizedFileURL.path == kept.path)
        #expect(o.folder?.standardizedFileURL.path == kept.path)
        #expect(o.message == "Removed. 2 files that weren't on the server were kept in “\(kept.lastPathComponent)” in \(dir.path).")
        #expect(o.logLine == "removed domain: kept 2 file(s) not on the server")
        #expect(!o.logLine.contains("q247"))
        // the old check: the returned URL only, which said nothing was kept
        #expect(RemovedAccount.outcome(returned) == .nothingKept)
        // where the accounts' folders are can't be read: the alert never says nothing was kept
        let gone = dir.appendingPathComponent("no-such-parent/Seafile-x")
        // (P1 2026-12-19) and it says so: the accounts' folders weren't listed, not "a kept folder could not be read"
        let uc = RemovedAccount.outcome(nil, accountFolder: gone, since: since)
        #expect(uc == .unchecked(gone.deletingLastPathComponent(), accountFolder: "Seafile-x"))
        #expect(uc.logLine == "removed domain: the folder holding the accounts' folders could not be listed, so a kept folder was not looked for")
        #expect(uc.message.contains("“Seafile-x (…)”") && uc.message.contains("couldn't look in “no-such-parent”"))
        // a folder only ever counts files, at any depth
        #expect(RemovedAccount.fileCount(kept) == 2)
    }

    /// The confirmation says what won't be on the server before the person confirms.
    @Test func f272_confirmationNamesWhatIsNotUploaded() {
        let m = RemoveAccountText.message(pending: 0, notUploaded: 2)
        #expect(m.contains("2 items couldn't be uploaded (see Needs a look)."))
        #expect(m.hasSuffix("Files that aren't on the server, including ones you chose not to upload, are kept in a folder on this Mac."))
        let rows = [NeedsALookItem(id: "j1", kind: .uploadFailed, library: "L", path: "/q.bin", detail: "quota", date: Date()),
                    NeedsALookItem(id: "r1", kind: .refusedHere, library: "L", path: "/x", detail: "topLevel", date: Date()),
                    NeedsALookItem(id: "c1", kind: .keptBoth, library: "L", path: "/y", date: Date())]
        #expect(DomainFormat.unsynced(pendingUploads: 0, needsALook: rows) == 2)
    }
}
