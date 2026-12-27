import Foundation
import Testing
@testable import SeafileCore

@Test func chunkSpoolRange() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("clip")
    let benchmark = ProcessInfo.processInfo.environment["BENCH_SPOOL"] != nil
    let length = benchmark ? Int(ChunkFiles.maximum) : 2 * ChunkFiles.piece + 17
    var bytes = Data(repeating: 42, count: length + 32)
    bytes[13] = 1
    bytes[length + 12] = 2
    try bytes.write(to: input)
    let source = try FileSource(url: input)
    var piece = Data(count: ChunkFiles.piece)
    try piece.withUnsafeMutableBytes { buffer in
        let full = try source.read(offset: 13, into: buffer)
        #expect(full == buffer.count)
        #expect(buffer.elementsEqual(bytes[13..<(13 + full)]))
        let tail = try source.read(offset: source.size - 7, into: buffer)
        #expect(tail == 7)
        #expect(buffer.prefix(tail).elementsEqual(bytes.suffix(7)))
    }
    for _ in 0..<(benchmark ? 9 : 1) {
        let start = ContinuousClock.now
        let chunk = try ChunkFiles.write(source, offset: 13, count: length, key: "test", in: root)
        if benchmark { print("spool", start.duration(to: .now)) }
        #expect(try Data(contentsOf: chunk) == bytes[13..<(13 + length)])
        try FileManager.default.removeItem(at: chunk)
    }
    let writer = try FileHandle(forWritingTo: input)
    try writer.truncate(atOffset: UInt64(ChunkFiles.piece + 19))
    try writer.close()
    #expect(throws: SeafileError.self) {
        try ChunkFiles.write(source, offset: 13, count: length, key: "short", in: root)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["clip"])
}
