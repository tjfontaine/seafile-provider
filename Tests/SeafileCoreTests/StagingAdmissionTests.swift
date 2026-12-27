import Foundation
import Testing
@testable import SeafileCore

struct StagingAdmissionTests {
    static let floor = DiskGuard.margin(total: 1 << 40) + 16 * ChunkFiles.maximum
    func budget(_ extra: Int64) -> StagingBudget {
        StagingBudget { _ in DiskReading(available: Self.floor + extra, total: 1 << 40) }
    }

    @Test func stageAndEnsureRespectRecoveryAndPackages() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let package = root.appendingPathComponent("sample.rtfd")
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = package.appendingPathComponent(".hidden")
        let body = Data(repeating: 3, count: 8192)
        try body.write(to: source)
        let dir = root.appendingPathComponent("stage")
        let area = StagingArea(directory: dir, budget: budget(4096), clone: { _, _ in false })
        let good = StagingArea(directory: dir, budget: budget(8192), clone: { _, _ in false })
        let saved = try good.stage(source)
        #expect(try area.ensure(saved, from: source) == saved)
        for url in [source, package] {
            #expect(throws: EngineError.lowDiskSpace) { try area.stage(url) }
        }
        #expect(throws: EngineError.lowDiskSpace) { try area.ensure(dir.appendingPathComponent("gone").path, from: source) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: saved)) == body)
        #expect(try Data(contentsOf: source) == body)
        #expect(try fm.contentsOfDirectory(atPath: dir.path).count == 1)
        let tree = try good.stage(package)
        #expect(try Data(contentsOf: URL(fileURLWithPath: tree).appendingPathComponent(".hidden")) == body)
    }

    @Test func largeCloneOrRefusalUnderPressure() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("movie")
        try Data(count: 2 << 20).write(to: source)
        let dir = root.appendingPathComponent("stage")
        let space = budget(1 << 20)
        let fallback = StagingArea(directory: dir, budget: space, clone: { _, _ in false })
        #expect(throws: EngineError.lowDiskSpace) { try fallback.stage(source) }
        #expect(ProviderErrors.classify(EngineError.lowDiskSpace) == .outOfSpace)
        let simulated = StagingArea(directory: dir, budget: space) { src, dst in
            (try? FileManager.default.copyItem(at: src, to: dst)) != nil
        }
        let path = try simulated.stage(source)
        #expect(fm.contentsEqual(atPath: source.path, andPath: path))
        #expect(throws: EngineError.lowDiskSpace) {
            try budget(-1).withReservation(at: dir, bytes: 0) {}
        }
    }

    #if os(macOS)
    @Test func nativeClonePreservesSnapshotAndNeverFollowsReplacementLink() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let src = root.appendingPathComponent("source")
        let dst = root.appendingPathComponent("snapshot")
        let link = root.appendingPathComponent("replacement")
        let data = Data(repeating: 42, count: 2 << 20)
        try data.write(to: src)
        guard StagingBudget.cloneOnly(src, dst) else { return } // not all volumes support cloning
        try Data([1]).write(to: src)
        #expect(try Data(contentsOf: dst) == data)
        try fm.createSymbolicLink(at: link, withDestinationURL: src)
        let output = root.appendingPathComponent("output")
        if StagingBudget.cloneOnly(link, output) {
            #expect(try output.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
        }
    }
    #endif

    @Test func concurrentPressureAndFailureRelease() throws {
        let space = budget(300 << 30)
        let url = FileManager.default.temporaryDirectory
        let done = DispatchSemaphore(value: 0)
        #expect(throws: CancellationError.self) {
            try space.withReservation(at: url, bytes: 200 << 30) {
                DispatchQueue.global().async {
                    defer { done.signal() }
                    #expect(throws: EngineError.lowDiskSpace) {
                        try space.withReservation(at: url, bytes: 101 << 30) {}
                    }
                }
                #expect(done.wait(timeout: .now() + 5) == .success)
                throw CancellationError()
            }
        }
        try space.withReservation(at: url, bytes: 300 << 30) {}
    }
}
