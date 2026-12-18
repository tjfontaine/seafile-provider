import Foundation

/// Where each block of a file sits, from the file object plus `block-map` (the size of each block).
/// Seafile blocks here are at most 8 MiB, so a byte range maps to a few whole blocks: the block GET
/// ignores HTTP Range (checked on 13.0.32), so partial reads fetch whole blocks and slice.
public struct FileLayout: Sendable, Equatable {
    public let blockIDs: [ObjectID]
    /// Cumulative end offset of each block (exclusive).
    public let ends: [Int64]

    public enum LayoutError: Error, Equatable { case countMismatch, sizeMismatch(expected: Int64, actual: Int64), badBlockSize(Int64) }

    /// The largest block size accepted from the server. Seafile's blocks are 8 MiB or smaller by default
    /// (`fixed_block_size` and the client's CDC limit); this leaves room for a server configured larger
    /// while keeping one block read bounded (review finding 21).
    public static let maxBlockSize: Int64 = 64 << 20

    public init(file: FileObject, blockSizes: [Int64]) throws {
        guard blockSizes.count == file.blockIDs.count else { throw LayoutError.countMismatch }
        var off: Int64 = 0
        var ends: [Int64] = []
        ends.reserveCapacity(blockSizes.count)
        for s in blockSizes {
            // server-supplied: never trust it to be positive, bounded or to sum without overflow
            guard s > 0, s <= Self.maxBlockSize else { throw LayoutError.badBlockSize(s) }
            let (sum, over) = off.addingReportingOverflow(s)
            guard !over else { throw LayoutError.badBlockSize(s) }
            off = sum; ends.append(off)
        }
        guard off == file.size else { throw LayoutError.sizeMismatch(expected: file.size, actual: off) }
        blockIDs = file.blockIDs
        self.ends = ends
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

    private func firstIndex(_ pred: (Int64) -> Bool) -> Int {
        var lo = 0, hi = ends.count
        while lo < hi { let m = (lo + hi) / 2; if pred(ends[m]) { hi = m } else { lo = m + 1 } }
        return lo
    }
}
