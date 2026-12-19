import Foundation
import Testing

/// Finding 271 (after the SSO sheet crash, 3fcfb7f): a framework callback written inside a @MainActor type
/// is inferred main-actor isolated unless it is @Sendable or made in a nonisolated function, and Swift 6
/// traps (_dispatch_assert_queue_fail) when the framework calls it off the main queue. These are the
/// callbacks in Apple/ whose declarations carry no @Sendable and which Apple documents as called off the
/// main thread. Each must be @Sendable, or be made in a nonisolated function.
@Suite struct CallbackIsolationTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The API, as it appears in a call, and why it runs off the main thread.
    static let offMain: [(call: String, why: String)] = [
        ("ASWebAuthenticationSession(", "AuthenticationServices calls the completion off the main queue (the Mac crash)"),
        ("NSImage(size:", "Apple: the drawing handler runs on the thread that draws the image, \"which can be any thread\""),
    ]

    static func sources() throws -> [(String, [String])] {
        let dir = root.appendingPathComponent("Apple")
        let files = FileManager.default.enumerator(atPath: dir.path)?.compactMap { $0 as? String }
            .filter { $0.hasSuffix(".swift") && !$0.hasPrefix("Stubs/") } ?? []
        return try files.sorted().map { f in
            (f, try String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8).components(separatedBy: "\n"))
        }
    }

    @Test func f271_offMainCallbacksAreNotMainActorIsolated() throws {
        var found = 0
        for (file, lines) in try Self.sources() {
            for (i, line) in lines.enumerated() {
                guard let api = Self.offMain.first(where: { line.contains($0.call) }) else { continue }
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                found += 1
                let sendable = line.contains("@Sendable")
                // the nearest enclosing function declaration above the call
                let fn = lines[..<i].last { $0.contains(" func ") || $0.hasPrefix("func ") } ?? ""
                #expect(sendable || fn.contains("nonisolated"), "\(file):\(i + 1): \(api.call) — \(api.why)")
            }
        }
        #expect(found >= 2, "the scan found the known call sites")
    }
}
