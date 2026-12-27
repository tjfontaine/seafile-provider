import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

public struct FileSHA256: Sendable, Equatable {
    public let fileID: ObjectID
    public let size: Int64
    public let sha256: String
}

extension SeafileClient {
    /// Only return checksums for the requested content versions, never a newer occupant of a path.
    public func fileSHA256(_ repo: RepoID, expected: [String: ObjectID]) async throws -> [String: FileSHA256] {
        guard checksumsEnabled(repo) else { return [:] }
        struct Reply: Decodable {
            struct Row: Decodable { let path, file_id, sha256: String; let size: Int64 }
            let files: [Row]
        }
        var found: [String: FileSHA256] = [:]
        let paths = expected.keys.sorted()
        for start in stride(from: 0, to: paths.count, by: 100) {
            let batch = Array(paths[start...].prefix(100))
            let r = try await send("seafhttp/repo/\(repo.value)/file-sha256/", method: "POST", auth: .sync(repo),
                                   headers: ["Content-Type": "application/json"], body: try JSONEncoder().encode(["paths": batch]))
            for row in try JSONDecoder().decode(Reply.self, from: r.body).files {
                guard batch.contains(row.path), let id = ObjectID(row.file_id), id == expected[row.path],
                      row.size >= 0, row.sha256.utf8.count == 64, Hex.decode(row.sha256) != nil else { continue }
                found[row.path] = FileSHA256(fileID: id, size: row.size, sha256: row.sha256.lowercased())
            }
        }
        return found
    }

    func verifyDownload(_ repo: RepoID, path: String, fileID: ObjectID, url: URL) async throws {
        // An unavailable optional index is not a failed block download. Once we have a
        // matching version, however, both size and digest must agree before publication.
        let rows = try? await fileSHA256(repo, expected: [path: fileID])
        try Task.checkCancellation()
        guard let row = rows?[path] else { return }
        let source = try FileSource(url: url)
        guard source.size == row.size, try await FileChecksum.stream(source) == row.sha256 else {
            throw SeafileError.corrupt("file checksum mismatch")
        }
    }
}

enum FileChecksum {
    // One immutable block in flight. The file ID needs ordered block IDs;
    // SHA-256 needs the same bytes, also in order, before session creation.
    @concurrent
    static func staged(_ source: any UploadSource) async throws -> (ObjectID, String) {
        let block = ContentHasher().blockSize
        let hold = ContentHasher.testHold.withLock { $0[source.size] }
        var ids: [ObjectID] = []
        var hash = SHA256()
        var offset: Int64 = 0
        while offset < source.size {
            try Task.checkCancellation()
            hold?()
            let count = Int(min(Int64(block), source.size - offset))
            let data = try source.read(offset: offset, count: count)
            guard data.count == count else { throw SeafileError.corrupt("short staged read") }
            async let id = SHA1.objectID(data)
            hash.update(data: data)
            ids.append(await id)
            offset += Int64(count)
        }
        try Task.checkCancellation()
        let file = FSObject.file(FileObject(version: 1, size: source.size, blockIDs: ids))
        return (file.computedID, Hex.encode(hash.finalize()))
    }

    static func stream(_ source: any UploadSource) async throws -> String { try digest(source) }

    static func digest(_ source: any UploadSource) throws -> String {
        var hash = SHA256()
        var offset: Int64 = 0
        while offset < source.size {
            try Task.checkCancellation()
            let count = Int(min(1 << 20, source.size - offset))
            let bytes = try source.read(offset: offset, count: count)
            guard bytes.count == count else { throw SeafileError.corrupt("short checksum read") }
            hash.update(data: bytes)
            offset += Int64(count)
        }
        return Hex.encode(hash.finalize())
    }
}

#if !canImport(CryptoKit)
// Portable fallback for Linux tests/tools. All updates except the last are whole MiB.
private struct SHA256 {
    private var state: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                   0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private static let k: [UInt32] = [
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]
    private var tail = Data()
    private var bits: UInt64 = 0

    mutating func update(data: Data) {
        bits &+= UInt64(data.count) &* 8
        let bytes = tail.isEmpty ? data : tail + data
        tail = Data(bytes.suffix(bytes.count % 64))
        var w = [UInt32](repeating: 0, count: 64)
        func rot(_ x: UInt32, _ n: Int) -> UInt32 { (x >> n) | (x << (32 - n)) }
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for block in 0..<(raw.count / 64) {
                for i in 0..<16 { w[i] = UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: block * 64 + i * 4, as: UInt32.self)) }
                for i in 16..<64 {
                    let x = w[i-15], y = w[i-2]
                    let s0 = rot(x, 7) ^ rot(x, 18) ^ (x >> 3)
                    let s1 = rot(y, 17) ^ rot(y, 19) ^ (y >> 10)
                    w[i] = w[i-16] &+ s0 &+ w[i-7] &+ s1
                }
                var a = state[0], b = state[1], c = state[2], d = state[3]
                var e = state[4], f = state[5], g = state[6], h = state[7]
                for i in 0..<64 {
                    let s1 = rot(e, 6) ^ rot(e, 11) ^ rot(e, 25)
                    let t1 = h &+ s1 &+ ((e & f) ^ (~e & g)) &+ Self.k[i] &+ w[i]
                    let s0 = rot(a, 2) ^ rot(a, 13) ^ rot(a, 22)
                    let t2 = s0 &+ ((a & b) ^ (a & c) ^ (b & c))
                    (a,b,c,d,e,f,g,h) = (t1 &+ t2,a,b,c,d &+ t1,e,f,g)
                }
                state[0] &+= a; state[1] &+= b; state[2] &+= c; state[3] &+= d
                state[4] &+= e; state[5] &+= f; state[6] &+= g; state[7] &+= h
            }
        }
    }

    mutating func finalize() -> [UInt8] {
        var padding = Data([0x80])
        while (tail.count + padding.count) % 64 != 56 { padding.append(0) }
        padding.append(contentsOf: withUnsafeBytes(of: bits.bigEndian, Array.init))
        update(data: padding)
        return state.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) }
    }
}
#endif
