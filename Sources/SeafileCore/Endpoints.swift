import Foundation
import Synchronization

/// Chooses which base URL to use: the account's primary URL first, the optional alternate URL (for example
/// a VPN-only name) as the fallback. Both are probed at once with
/// `GET /api2/ping/`; the most preferred one that answers in time wins. The choice is kept until a
/// request fails at the transport level (or the network path changes), then probed again. A fallback
/// choice is kept only for `preferPrimaryAfter`; then the primary is probed again, so one blip does not
/// pin the account to the fallback route for good. A candidate the origin policy refuses (plain http
/// the person did not allow for that address) is never probed or chosen (review finding 17).
public actor EndpointSelector {
    public let candidates: [URL]
    let transport: any HTTPTransport
    let probeTimeout: TimeInterval
    let policy: OriginPolicy
    let preferPrimaryAfter: Duration
    private var chosen: URL?
    private var chosenAt: ContinuousClock.Instant?
    /// Milliseconds each candidate took to answer the last probe (nil = no answer).
    public private(set) var lastProbe: [URL: Int?] = [:]

    public init(candidates: [URL], transport: any HTTPTransport, probeTimeout: TimeInterval = 3,
                policy: OriginPolicy = OriginPolicy(), preferPrimaryAfter: Duration = .seconds(120)) {
        precondition(!candidates.isEmpty)
        self.candidates = candidates
        self.transport = transport
        self.probeTimeout = probeTimeout
        self.policy = policy
        self.preferPrimaryAfter = preferPrimaryAfter
    }

    public var current: URL? { chosen }

    /// Forget the choice (call on a transport failure or an NWPathMonitor path change).
    public func invalidate() { chosen = nil; chosenAt = nil }

    /// The probe running now: every caller waits for the same one (finding 240: after an invalidate each
    /// concurrent request started its own, a burst of pings per request in flight).
    private var probing: Task<URL, any Error>?

    public func select() async throws -> URL {
        if let chosen {
            let onFallback = chosen != candidates[0]
            if !onFallback || chosenAt.map({ ContinuousClock.now - $0 < preferPrimaryAfter }) == true { return chosen }
        }
        if let probing { return try await probing.value }
        let p = Task { try await self.probe() }
        probing = p
        defer { probing = nil }
        return try await p.value
    }

    private func probe() async throws -> URL {
        let t = transport, timeout = probeTimeout, policy = policy
        let failures = Mutex<[Int: SeafileError]>([:])
        let ok = await withTaskGroup(of: (Int, Bool, Int).self) { group in
            for (i, base) in candidates.enumerated() {
                group.addTask {
                    guard policy.allows(base) else { return (i, false, 0) }
                    let start = ContinuousClock.now
                    let req = HTTPRequest(url: base.appending(path: "api2/ping/"), timeout: timeout)
                    let r: HTTPResponse
                    do { r = try await t.send(req) } catch {
                        if let n = SeafileError.network(error, host: base.host ?? "") { failures.withLock { $0[i] = n } }
                        return (i, false, 0)
                    }
                    let ms = Int((ContinuousClock.now - start) / .milliseconds(1))
                    return (i, r.status == 200 && String(decoding: r.body, as: UTF8.self).contains("pong"), ms)
                }
            }
            var results = [Bool](repeating: false, count: candidates.count)
            var probe: [URL: Int?] = [:]
            for c in candidates { probe[c] = .some(nil) }
            defer { lastProbe = probe }
            for await (i, good, ms) in group {
                results[i] = good
                if good { probe[candidates[i]] = ms }
                // the most preferred candidate answered: no need to wait for the others
                if good && i == 0 { group.cancelAll(); break }
            }
            return results
        }
        guard let i = ok.firstIndex(of: true) else {
            if let only = candidates.first, candidates.allSatisfy({ !policy.allows($0) }) { throw SeafileError.insecureTransport(only.host ?? "") }
            // one address, failing in a way that can be named: named (P1); else every address tried
            if candidates.count == 1, let n = failures.withLock({ $0[0] }) { throw n }
            throw SeafileError.unreachable(candidates.compactMap(\.host))
        }
        chosen = candidates[i]
        chosenAt = ContinuousClock.now
        return candidates[i]
    }
}
