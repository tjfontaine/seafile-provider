import Foundation
import Testing
@testable import SeafileCore

/// Mac results for fc99e08: a 1 GiB file read in order came as 128 partial fetches of one block each,
/// one after the other, and none of it showed in the menu.
@Suite struct ReadAheadTests {
    // a read that starts where the last one ended gets twice as much each time (16 MiB up to 128 MiB);
    // a read elsewhere gets what it asked
    @Test func aSequentialReadGrowsAndARandomOneDoesnt() async throws {
        try await PauseAndSpaceTests.withEnv(blocks: 20) { env in // 20 MiB in 1 MiB blocks
            let e = env.engine, mib: Int64 = 1 << 20, all = env.server.contents
            func read(_ at: Int64) async throws -> Range<Int64> {
                let u = env.out("part-\(at)")
                let (_, got) = try await e.fetchPartial(env.id, range: at..<(at + 65_536), alignment: 16_384, to: u)
                let d = try Data(contentsOf: u)
                #expect(d.count == Int(got.upperBound), "the temp file ends where the range ends")
                #expect(d.subdata(in: Int(got.lowerBound)..<Int(got.upperBound)) == all.subdata(in: Int(got.lowerBound)..<Int(got.upperBound)))
                return got
            }
            #expect(try await read(0) == 0..<mib, "a first read: its block")
            #expect(await e.downloadProgress() == nil, "one read is not yet a read in order")
            #expect(try await read(mib) == mib..<(17 * mib), "in order: 16 MiB")
            let p = try #require(await e.downloadProgress())
            #expect(p.files == 1 && p.bytesLeft == 3 * mib, "one file in the menu, what is left of it")
            #expect(try await read(17 * mib) == (17 * mib)..<(20 * mib), "then up to 32 MiB, cut at the end")
            #expect(await e.downloadProgress() == nil, "read to its end")
            #expect(try await read(5 * mib) == (5 * mib)..<(6 * mib), "a jump back: what it asked")
            // scrubbing: jumps are not a download in progress (cd8f1ea: "left" followed the offset)
            #expect(try await read(15 * mib) == (15 * mib)..<(16 * mib))
            #expect(await e.downloadProgress() == nil)
            #expect(env.server.with { $0.blocksServed } == 22)
        }
    }

    @Test func windowsDoubleUpTo128MiB() {
        var r = ReadAhead()
        let id = ItemID(raw: "f:a"), size: Int64 = 1 << 30, now = Date()
        var at: Int64 = 0, reads = 0
        r.served(id, version: "v", range: 0..<(8 << 20), size: size, now: now)
        at = 8 << 20
        while at < size {
            let p = r.plan(id, version: "v", asked: at..<(at + (512 << 10)), size: size, now: now)
            #expect(p.upperBound - p.lowerBound <= ReadAhead.maximum)
            r.served(id, version: "v", range: p, size: size, now: now)
            at = p.upperBound; reads += 1
        }
        #expect(reads <= 11, "1 GiB in about a dozen fetches, not 128 (\(reads))")
        // another version, or a pause longer than the linger: back to what is asked
        r.served(id, version: "v", range: 0..<(8 << 20), size: size, now: now)
        #expect(r.plan(id, version: "w", asked: (8 << 20)..<(9 << 20), size: size, now: now) == (8 << 20)..<(9 << 20))
        #expect(r.plan(id, version: "v", asked: (8 << 20)..<(9 << 20), size: size, now: now.addingTimeInterval(60)) == (8 << 20)..<(9 << 20))
        #expect(r.active(now: now.addingTimeInterval(60)).isEmpty)
    }
}
