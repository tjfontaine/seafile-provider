import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Finding 250 (Mac VERIFY 133): packages (.rtfd, .photoslibrary, .band) reached the server as empty
/// folders and their contents were lost without a trace: the system hands a package over as a document
/// whose contents URL is the package directory, and the staged copy was dropped after making the folder.
@Suite struct PackageTreeTests {
    @Test func f250_scanSkipsLinksAndOrdersParentsFirst() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pkg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: root.appendingPathComponent("a/b/f.txt"))
        try Data("2".utf8).write(to: root.appendingPathComponent("top.txt"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "/etc")
        let t = try PackageTree.scan(root)
        #expect(t.dirs == ["a", "a/b"])
        #expect(Set(t.files) == ["a/b/f.txt", "top.txt"])
        #expect(PackageTree.isPackage(root.path) && !PackageTree.isPackage(root.appendingPathComponent("top.txt").path) && !PackageTree.isPackage(nil))
    }
}

@Suite(.enabled(if: Scratch.enabled), .serialized, .timeLimit(.minutes(5)))
struct PackageScratchTests {
    typealias R = ReviewScratchTests

    static func makeTree(_ env: R.Env, _ files: [String: String]) throws -> String {
        let root = env.dir.appendingPathComponent("staged-\(UUID().uuidString)")
        for (rel, body) in files {
            let u = root.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(body.utf8).write(to: u)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.path
    }
    static func serverFiles(_ env: R.Env, _ path: String) async throws -> [String: String] {
        var out: [String: String] = [:]
        for (rel, d) in try await env.other.subtreeByFolders(env.repo, path: path) where !d.isDirectory {
            out[rel] = String(decoding: try await R.content(env, path + "/" + rel) ?? Data(), as: UTF8.self)
        }
        return out
    }

    @Test func f250_packageCreateEditAndFetch() async throws {
        try await R.withEngine("f250") { env in
            let e = env.engine
            let v1 = ["TXT.rtf": "{\\rtf1 one}", "Attachment.png": "png-1", "Data/inner/deep.bin": "deep"]
            let staged = try Self.makeTree(env, v1)
            let made = try await e.create(in: env.lib, name: "Note.rtfd", isDirectory: true, stagedFile: staged, mtime: nil, template: "tmpl-pkg")
            #expect(made.filename == "Note.rtfd")
            #expect(try await Self.serverFiles(env, "/Note.rtfd") == v1)
            #expect(try await e.store.journal(states: SyncEngine.openStates).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: staged))

            // edited in place: one file changed, one gone, one new
            let v2 = ["TXT.rtf": "{\\rtf1 two}", "Data/inner/deep.bin": "deep", "New.png": "png-2"]
            _ = try await e.modifyContents(made.id, baseContentVersion: nil, stagedFile: try Self.makeTree(env, v2), mtime: nil)
            #expect(try await Self.serverFiles(env, "/Note.rtfd") == v2)

            // read back as a directory
            let out = env.dir.appendingPathComponent("fetched-\(UUID().uuidString)")
            _ = try await e.fetchPackage(made.id, to: out)
            var got: [String: String] = [:]
            for f in try PackageTree.scan(out).files { got[f] = String(decoding: try Data(contentsOf: out.appendingPathComponent(f)), as: UTF8.self) }
            #expect(got == v2)
        }
    }

    // cut off part way: recovery sends the rest, nothing twice, no "(1)" copies
    @Test func f250_packageCreateResumes() async throws {
        try await R.withEngine("f250-resume") { env in
            let e = env.engine
            let files = Dictionary(uniqueKeysWithValues: (1...5).map { ("f\($0).txt", "body \($0)") })
            let uploads = Mutex(0)
            env.hooks.set(before: { r in
                if r.isUpload, uploads.withLock({ $0 += 1; return $0 }) == 3 { throw SeafileError.transport("simulated: connection lost") }
                return .pass
            })
            await #expect(throws: (any Error).self) {
                _ = try await e.create(in: env.lib, name: "Song.band", isDirectory: true, stagedFile: try Self.makeTree(env, files), mtime: nil)
            }
            env.hooks.clear()
            await e.recoverJournal()
            let after = try await Self.serverFiles(env, "/Song.band")
            let open = try await e.store.journal(states: SyncEngine.openStates)
            #expect(after == files)
            #expect(open.isEmpty)
        }
    }

    // a create that lands in a folder that isn't wholly its own (a re-run after a keep-both) removes and
    // overwrites nothing there: what is in the way is refused
    @Test func f250_packageCreateRemovesNothing() async throws {
        try await R.withEngine("f250-keep") { env in
            try await env.other.makeDirectory(env.repo, path: "/Theirs.rtfd")
            try await env.other.makeDirectory(env.repo, path: "/Theirs.rtfd/TXT.rtf")
            try await env.other.makeDirectory(env.repo, path: "/Theirs.rtfd/sub")
            let x = OperationExecutor(client: env.other, namer: ConflictNamer(deviceName: "t"))
            for tree in [["TXT.rtf": "mine"], ["sub": "mine"]] {
                await #expect(throws: SeafileError.self) {
                    _ = try await x.putPackage(env.repo, path: "/Theirs.rtfd", local: URL(fileURLWithPath: try Self.makeTree(env, tree)), prune: false)
                }
            }
            let left = try await env.other.subtreeByFolders(env.repo, path: "/Theirs.rtfd")
            #expect(left["TXT.rtf"]?.isDirectory == true && left["sub"]?.isDirectory == true)
        }
    }
}
