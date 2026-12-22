import Foundation

/// Where each block of a file sits, from the file object plus `block-map` (the size of each block).
/// Seafile blocks here are at most 8 MiB, so a byte range maps to a few whole blocks: the block GET
/// ignores HTTP Range (checked on 13.0.32), so partial reads fetch whole blocks and slice.
public struct FileLayout: Sendable, Equatable {
    public let blockIDs: [ObjectID]
    /// Cumulative end offset of each block (exclusive) in the stored representation
    /// (ciphertext bytes for encrypted libraries, plaintext bytes otherwise).
    public let ends: [Int64]
    /// Declared plaintext file size from the Seafile file object.
    public let plaintextSize: Int64

    public enum LayoutError: Error, Equatable { case countMismatch, sizeMismatch(expected: Int64, actual: Int64), badBlockSize(Int64) }

    /// The largest block size accepted from the server. Seafile's blocks are 8 MiB or smaller by default
    /// (`fixed_block_size` and the client's CDC limit); this leaves room for a server configured larger
    /// while keeping one block read bounded (review finding 21).
    public static let maxBlockSize: Int64 = 64 << 20

    public init(file: FileObject, blockSizes: [Int64], encrypted: Bool = false) throws {
        guard blockSizes.count == file.blockIDs.count else { throw LayoutError.countMismatch }
        var off: Int64 = 0
        var ends: [Int64] = []
        ends.reserveCapacity(blockSizes.count)
        for s in blockSizes {
            // server-supplied: never trust it to be positive, bounded or to sum without overflow
            guard s > 0, s <= Self.maxBlockSize else { throw LayoutError.badBlockSize(s) }
            if encrypted && s % 16 != 0 { throw LayoutError.badBlockSize(s) }
            let (sum, over) = off.addingReportingOverflow(s)
            guard !over else { throw LayoutError.badBlockSize(s) }
            off = sum; ends.append(off)
        }
        if encrypted {
            let maxOverhead = Int64(blockSizes.count) * 16
            guard off >= file.size, off <= file.size + maxOverhead else {
                throw LayoutError.sizeMismatch(expected: file.size, actual: off)
            }
        } else {
            guard off == file.size else { throw LayoutError.sizeMismatch(expected: file.size, actual: off) }
        }
        blockIDs = file.blockIDs
        self.ends = ends
        self.plaintextSize = file.size
    }

    public var size: Int64 { ends.last ?? 0 }

    public func start(ofBlock i: Int) -> Int64 { i == 0 ? 0 : ends[i - 1] }

    /// Indexes of the blocks that cover `range` (clamped to the file).
    public func blocks(covering range: Range<Int64>) -> Range<Int> {
        let lo = max(0, range.lowerBound), hi = min(size, range.upperBound)
        guard lo < hi else { return 0..<0 }
        let first = firstIndex { $0 > lo }
        let last = firstIndex { $0 >= hi }
        return first..<(last + 1)
    }

    /// The range a partial fetch serves for `range`: it covers `range` (clamped to the file), starts on a
    /// multiple of `alignment` and ends on one too, or at end of file. Server blocks need not be aligned
    /// (content-defined chunking), so this is computed from offsets, not from block boundaries.
    public func alignedRange(covering range: Range<Int64>, alignment: Int) -> Range<Int64> {
        let a = Int64(max(alignment, 1))
        let lo = max(0, range.lowerBound), hi = min(size, range.upperBound)
        guard lo < hi else { return 0..<0 }
        let start = lo / a * a
        let (up, over) = hi.addingReportingOverflow(a - 1)
        let end = over ? size : min(size, up / a * a)
        return start..<end
    }

    /// What a partial fetch writes and reports (review finding 78). Whole blocks are fetched (the server
    /// ignores Range), so the answer is the span actually written, trimmed to `alignment` inside it: it
    /// covers the aligned request, starts on a multiple of `alignment`, ends on one or at end of file, and is
    /// `0..<size` when the blocks cover the whole file. A request that is empty or past the end still gets
    /// at least one aligned chunk (the system never wants an empty range for a non-empty file).
    public func partialPlan(requested: Range<Int64>, alignment: Int) -> (blocks: Range<Int>, served: Range<Int64>) {
        guard size > 0 else { return (0..<0, 0..<0) }
        let a = Int64(max(alignment, 1))
        var lo = max(0, requested.lowerBound), hi = min(size, requested.upperBound)
        if lo >= hi { // empty or out of range: the aligned chunk at (or before the end of) the asked offset
            lo = min(lo, size - 1) / a * a
            hi = min(size, lo + a)
        }
        let target = alignedRange(covering: lo..<hi, alignment: Int(a))
        let idx = blocks(covering: target)
        let ws = start(ofBlock: idx.lowerBound), we = ends[idx.upperBound - 1]
        let (up, over) = ws.addingReportingOverflow(a - 1)
        let start = over ? ws : up / a * a
        let end = we == size ? size : we / a * a
        return (idx, start..<end)
    }

    private func firstIndex(_ pred: (Int64) -> Bool) -> Int {
        var lo = 0, hi = ends.count
        while lo < hi { let m = (lo + hi) / 2; if pred(ends[m]) { hi = m } else { lo = m + 1 } }
        return lo
    }
}
