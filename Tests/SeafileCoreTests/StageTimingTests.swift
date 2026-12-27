import Foundation
import Testing
@testable import SeafileCore

/// Release-only manual control. No domain, account, network or user files.
@Suite struct StageTimingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SEAF_STAGE_TIMING"] == "1"))
    func stageTiming() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("source")
        let size = 2048 << 20
        let area = StagingArea(directory: dir.appendingPathComponent("stage"))
        let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        defer { try? random.close() }
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let output = try FileHandle(forWritingTo: url)
        var remaining = size
        while remaining > 0 {
            let block = try #require(try random.read(upToCount: min(remaining, 8 << 20)))
            try #require(!block.isEmpty)
            try output.write(contentsOf: block)
            remaining -= block.count
        }
        try output.close()
        for _ in 0..<2 {
            let start = ContinuousClock.now
            let path = try area.stage(url)
            defer { area.release(path) }
            let source = try FileSource(url: URL(fileURLWithPath: path))
            #expect(source.size == Int64(size))
            let stamp = try source.stamp()
            let staged = ContinuousClock.now
            let (id, digest) = try await FileChecksum.staged(source)
            let hashed = ContinuousClock.now
            #expect(try source.stamp() == stamp)
            var count = 0
            while count < size {
                let bytes = try source.read(offset: Int64(count), count: 64 << 20)
                try #require(!bytes.isEmpty)
                count += bytes.count
            }
            let read = ContinuousClock.now
            print("STAGE_TIMING", size, start.duration(to: staged), staged.duration(to: hashed), hashed.duration(to: read))
            #expect(try FileChecksum.digest(source) == digest)
            #expect(try ContentHasher().hash(source).fileID == id)
        }
    }
}
