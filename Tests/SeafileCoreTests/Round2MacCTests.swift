import Foundation
import Testing
@testable import SeafileCore

/// Finding 248 (Mac VERIFY 134): Settings › Show in Finder left encrypted libraries out, so they could
/// not be hidden.
@Suite struct LibraryChoiceTests {
    static func lib(_ name: String, encrypted: Bool = false, permission: String = "rw") -> Library {
        Library(id: RepoID(UUID().uuidString.lowercased())!, name: name, type: "repo", permission: permission,
                encrypted: encrypted, headCommitID: nil, version: 1)
    }

    @Test func f248_settingsListsEncryptedLibraries() {
        let all = [Self.lib("Vault", encrypted: true), Self.lib("b-shared", permission: "r"), Self.lib("Alpha")]
        #expect(Library.choices(all, writableOnly: false).map(\.name) == ["Alpha", "b-shared", "Vault"])
        #expect(Library.choices(all, writableOnly: true).map(\.name) == ["Alpha"])
    }
}

/// Finding 249 (Mac VERIFY 138): the report had no "recent warnings" section, and when it had one its
/// lines carried messages that name files.
@Suite struct ReportWarningsTests {
    @Test func f249_sectionAlwaysThereAndNamesNoFiles() {
        #expect(JournalSummary([]).lines.contains("  recent warnings and errors: none since the extension started"))
        let named = DiagnosticEvent(time: Date(), level: .warning, category: "engine", message: "upload of /Secret Plans.txt failed")
        let tagged = DiagnosticEvent(time: Date(), level: .error, category: "engine", message: "create /Secret Plans.txt not sent",
                                     publicText: "create <op12> trashed; not sent")
        let lines = JournalSummary([], recent: [named, tagged]).lines
        #expect(lines.contains("  recent warnings and errors:"))
        #expect(lines.contains { $0.hasSuffix("warning engine: (details withheld: they name files)") })
        #expect(lines.contains { $0.hasSuffix("error engine: create <op12> trashed; not sent") })
        #expect(!lines.joined().contains("Secret"))
    }
}
