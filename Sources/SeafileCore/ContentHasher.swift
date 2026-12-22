import Foundation
import Synchronization

/// Computes, on the client, the ids the server will give our content: blocks are fixed 8 MiB slices
/// (fileserver `fixed_block_size`, default 8 MiB; ours too) named by SHA-1, and the file object id is the
/// SHA-1 of its canonical JSON. Lets us (1) verify an upload end to end by id, (2) decide after a crash
/// whether a write already happened, (3) skip blocks the server has (dedup) on the block-upload path.
public struct ContentHasher: Sendable {
    public var blockSize: Int
    public init(blockSize: Int = 8 << 20) { self.blockSize = blockSize }

    public struct Result: Sendable, Equatable {
        public var size: Int64
        public var blockIDs: [ObjectID]
        public var fileID: ObjectID
        public var blockSizes: [Int]
    }

    public struct EncryptedResult: Sendable, Equatable {
        public var hashed: Result
        public var sourceRanges: [ObjectID: Range<Int64>]
    }

    /// The same, never on the caller's actor: a 10 GB hash must not hold the engine or the client for its
    /// whole duration (review finding 29). Cancellation still stops it.
    @concurrent
    public func hashInBackground(_ source: any UploadSource) async throws -> Result { try hash(source) }

    /// Encrypts and hashes each block off the caller's actor so large encrypted uploads never block
    /// unrelated `SeafileClient` requests.
    @concurrent
    public func hashEncryptedInBackground(_ source: any UploadSource, crypt: SeafileCrypt) async throws -> EncryptedResult {
        var ids: [ObjectID] = [], cipherSizes: [Int] = []
        var ranges: [ObjectID: Range<Int64>] = [:]
        var off: Int64 = 0
        while off < source.size {
            try Task.checkCancellation()
            let plain = try source.read(offset: off, count: blockSize)
            guard !plain.isEmpty else { throw SeafileError.corrupt("short read at \(off)") }
            let cipher = try crypt.encrypt(plain)
            let id = SHA1.objectID(cipher)
            ids.append(id); cipherSizes.append(cipher.count)
            let end = off + Int64(plain.count)
            if ranges[id] == nil { ranges[id] = off..<end }
            off = end
        }
        let f = FSObject.file(FileObject(version: 1, size: source.size, blockIDs: ids))
        return EncryptedResult(
            hashed: Result(size: source.size, blockIDs: ids, fileID: f.computedID, blockSizes: cipherSizes),
            sourceRanges: ranges
        )
    }

    /// Reads and encrypts one block off the caller's actor for `pushBlocks`.
    @concurrent
    public static func readEncryptedBlock(source: any UploadSource, offset: Int64, length: Int, crypt: SeafileCrypt) async throws -> Data {
        let plain = try source.read(offset: offset, count: length)
        return try crypt.encrypt(plain)
    }

    /// Test seam: called before each block of a source of exactly this size is read (so a test can hold a
    /// hash in progress and check what else still runs, instead of comparing wall-clock times).
    static let testHold = Mutex<[Int64: @Sendable () -> Void]>([:])

    public func hash(_ source: any UploadSource) throws -> Result {
        var ids: [ObjectID] = [], sizes: [Int] = []
        var off: Int64 = 0
        let hold = Self.testHold.withLock { $0[source.size] }
        while off < source.size {
            try Task.checkCancellation()
            hold?()
            let d = try source.read(offset: off, count: blockSize)
            guard !d.isEmpty else { throw SeafileError.corrupt("short read at \(off)") }
            ids.append(SHA1.objectID(d)); sizes.append(d.count)
            off += Int64(d.count)
        }
        let f = FSObject.file(FileObject(version: 1, size: source.size, blockIDs: ids))
        return Result(size: source.size, blockIDs: ids, fileID: f.computedID, blockSizes: sizes)
    }
}

