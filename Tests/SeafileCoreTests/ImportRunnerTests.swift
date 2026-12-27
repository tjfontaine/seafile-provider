import Foundation
import Synchronization
import Testing
@testable import SeafileCore

struct ImportRunnerTests {
    actor Server: HTTPTransport {
        var listings = 0, uploads = 0, active = 0, peak = 0
        var suspendOthers = false
        func pauseSiblings() { suspendOthers = true }
        var entries: [[String: String]] = []
        func seed(_ entries: [[String: String]]) { self.entries = entries }

        func send(_ r: HTTPRequest) async throws -> HTTPResponse {
            if let p = pong(r) { return p }
            switch r.url.lastPathComponent {
            case "dir":
                listings += 1
                return FileChecksumTests.ok(["dirent_list": entries])
            case "file": return HTTPResponse(status: 404)
            case "upload-link": return FileChecksumTests.ok("https://seafile.example.org/seafhttp/upload-api/tok")
            case "tok":
                let body = String(decoding: r.body ?? Data(), as: UTF8.self)
                #expect(body.contains("name=\"replace\"\r\n\r\n0\r\n"))
                let name = String(body.components(separatedBy: "filename=\"").last!.prefix { $0 != "\"" })
                uploads += 1
                active += 1
                peak = max(active, peak)
                defer { active -= 1 }
                if suspendOthers && name != "a" { try await Task.sleep(for: .seconds(30)) }
                try await Task.sleep(for: .milliseconds(10))
                let stored = entries.contains { $0["name"] == name } ? name + " (1)" : name
                return FileChecksumTests.ok([["id": FileChecksumTests.fid, "name": stored]])
            default: throw Down()
            }
        }
    }

    let server = Server()
    func runner(_ root: URL) -> ImportRunner {
        let client = SeafileClient(endpoints: EndpointSelector(candidates: [home], transport: server),
                                   transport: server, accountToken: "test", retry: fast)
        return ImportRunner(client: client, repo: repo, destination: "/", root: root,
                            manifest: root.appendingPathComponent("manifest"))
    }

    @Test func skipAndKeepBoth() async throws {
        let root = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("original".utf8)
        let id = try ContentHasher().hash(DataSource(bytes)).fileID.hex
        try bytes.write(to: root.appendingPathComponent("same"))
        try Data("different".utf8).write(to: root.appendingPathComponent("changed"))
        await server.seed(["same", "changed"].map { ["name": $0, "id": id, "type": "file"] })
        let plan = try ImportPlan.scan(root)
        let result = try await runner(root).run(plan)
        #expect(result.filesDone == 2)
        #expect(result.skippedExisting == 1)
        #expect(result.bytesDone == plan.totalBytes)
        #expect(await server.uploads == 1)
        let resumed = try await runner(root).run(plan)
        #expect(resumed.filesDone == 2)
        #expect(await server.uploads == 1)
    }

    @Test func cancellationKeepsCompletedWrites() async throws {
        let root = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a", "b", "c", "d"] {
            try Data([1]).write(to: root.appendingPathComponent(name))
        }
        let plan = try ImportPlan.scan(root)
        await server.pauseSiblings()
        let job = runner(root)
        let task = Task {
            try await job.run(plan) { p in
                if p.filesDone == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(await job.failures.isEmpty)
        #expect(await runner(root).done == ["a"])
        #expect(await server.uploads <= 3)
        #expect(await server.active == 0)
    }

    @Test func newSiblings() async throws {
        let root = SecurityFixTests.tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let reads = Mutex(0)
        let size: Int64 = 17239
        for i in 0..<24 {
            try Data(repeating: 65, count: Int(size)).write(to: root.appendingPathComponent("file\(i)"))
        }
        let plan = try ImportPlan.scan(root)
        ContentHasher.testHold.withLock { $0[size] = { reads.withLock { $0 += 1 } } }
        defer { _ = ContentHasher.testHold.withLock { $0.removeValue(forKey: size) } }
        let start = ContinuousClock.now
        let result = try await runner(root).run(plan)
        print("24 imports: \(start.duration(to: .now)), lists=\(await server.listings), prehash blocks=\(reads.withLock { $0 }), peak=\(await server.peak)")
        #expect(result.filesDone == 24)
        #expect(await server.uploads == 24)
        #expect(await server.listings == 1)
        #expect((2...3).contains(await server.peak))
        #expect(reads.withLock { $0 } == 0)
    }
}
