import Foundation
import Testing
@testable import SeafileCore

@Suite struct ProviderHistoryTests {
    @Test func contiguousOnly() throws {
        let a = String(repeating: "a", count: 40), b = String(repeating: "b", count: 40)
        let row = ["repo_id": repo.value, "commit_id": a, "root_id": b, "parent_id": b]
        let base = ["repo_id": repo.value, "commit_id": b, "root_id": a]
        func parse(_ rows: [[String: String]]) throws -> [Commit]? {
            try ChangeFeed.parseHistory(JSONSerialization.data(withJSONObject: rows), repo: repo, head: ObjectID(a)!, known: ObjectID(b)!, limit: 64)
        }
        #expect(try parse([row, base])?.count == 2)
        #expect(try parse([row, row, base]) == nil)
        #expect(try parse([row]) == nil)
        #expect(try parse([base, row]) == nil)
    }
}
