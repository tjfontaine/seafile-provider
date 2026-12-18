import Foundation
import Synchronization
import Testing
@testable import SeafileCore

/// Regression tests for the fourth review of 2026-12-18 (findings 70, 71). Each failed on the tree
/// before its fix (see the review document's dispositions).
@Suite(.timeLimit(.minutes(1))) struct FourthReviewTests {
    typealias L = LifecycleFixTests
    typealias S = SecurityFixTests

    static func item() -> ProviderItem {
        ProviderItem(id: .mint(), parent: .library(repo), filename: "a.txt", kind: .file, size: 1, mtime: Date(),
                     contentVersion: Data(), metadataVersion: Data(), readOnly: false, pinned: false, hasLocalChanges: false,
                     repo: repo, path: "/a.txt", fileID: nil)
    }

    // MARK: 70

    /// Finding 70: a modify whose move fails never starts its upload, and its staged copy is removed
    /// (before, it was marked handed off and leaked).
    @Test func f70_failedMoveRemovesTheStagedCopy() async throws {
        struct Move: Error {}
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let staged = dir.appendingPathComponent("staged").path
        try Data("new content".utf8).write(to: URL(fileURLWithPath: staged))
        let uploaded = Mutex(false)
        await #expect(throws: Move.self) {
            _ = try await ModifySteps.run(current: Self.item(), move: { throw Move() },
                                          upload: { uploaded.withLock { $0 = true }; return Self.item() },
                                          staged: staged, movedButFailed: { _ in })
        }
        #expect(!uploaded.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: staged))
    }

    /// Finding 70: once the upload starts, the staged copy is the engine's (ModifySteps leaves it).
    @Test func f70_startedUploadOwnsTheStagedCopy() async throws {
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let staged = dir.appendingPathComponent("staged").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: staged))
        _ = try await ModifySteps.run(current: Self.item(), move: nil, upload: { Self.item() }, staged: staged, movedButFailed: { _ in })
        #expect(FileManager.default.fileExists(atPath: staged))
    }

    /// Finding 70 (create path): engine.create removes the staged copy on every throw before the journal
    /// holds it: a file at the top level and a read-only library here; an unknown parent in
    /// ReviewScratchTests.f49_stagedCopyIsRemovedOnEarlyFailure, junk names in ProviderFixTests.
    @Test func f70_createRemovesTheStagedCopyOnEarlyThrows() async throws {
        let dir = S.tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let t = ProviderFixTests.Logging()
        let e = try await L.engine(t)
        func stage() throws -> String {
            let p = dir.appendingPathComponent(UUID().uuidString).path
            try Data("x".utf8).write(to: URL(fileURLWithPath: p)); return p
        }
        let top = try stage()
        await #expect(throws: (any Error).self) { _ = try await e.create(in: .root, name: "x.txt", isDirectory: false, stagedFile: top, mtime: nil) }
        #expect(!FileManager.default.fileExists(atPath: top), "top-level file")
        t.libraries.withLock { $0 = $0.replacingOccurrences(of: #""permission":"rw""#, with: #""permission":"r""#) }
        _ = try await e.refreshLibraries()
        let ro = try stage()
        await #expect(throws: (any Error).self) { _ = try await e.create(in: .library(repo), name: "x.txt", isDirectory: false, stagedFile: ro, mtime: nil) }
        #expect(!FileManager.default.fileExists(atPath: ro), "read-only library")
    }

    // MARK: 71

    /// Finding 71: a startup sweep that lands while a send is between creating its task and recording it
    /// waits for the record, so the new task is not cancelled; an earlier process's task still is.
    @Test func f71_sweepDuringATaskStartDoesNotCancelIt() async throws {
        let started = StartedTasks()
        let creating = DispatchSemaphore(value: 0)
        let cancelled = Mutex<[Int]>([])
        let sender = Thread {
            _ = started.start({ () -> Int in
                creating.signal()
                Thread.sleep(forTimeInterval: 0.2) // the sweep lands here
                return 7
            }, id: { $0 })
        }
        sender.start()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            Thread {
                creating.wait()
                started.cancelStale([7, 3], id: { $0 }, cancel: { id in cancelled.withLock { $0.append(id) } })
                c.resume()
            }.start()
        }
        #expect(cancelled.withLock { $0 } == [3])
    }
}
