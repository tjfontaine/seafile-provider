import Foundation

/// Chooses which base URL to use: the account's primary URL first, the optional alternate URL (for example
/// a VPN-only name) as the fallback. Both are probed at once with
/// `GET /api2/ping/`; the most preferred one that answers in time wins. The choice is kept until a
/// request fails at the transport level (or the network path changes), then probed again.
public actor EndpointSelector {
    public let candidates: [URL]
    let transport: any HTTPTransport
    let probeTimeout: TimeInterval
    private var chosen: URL?
    /// Milliseconds each candidate took to answer the last probe (nil = no answer).
    public private(set) var lastProbe: [URL: Int?] = [:]

    public init(candidates: [URL], transport: any HTTPTransport, probeTimeout: TimeInterval = 3) {
        precondition(!candidates.isEmpty)
        self.candidates = candidates
        self.transport = transport
        self.probeTimeout = probeTimeout
    }

    public var current: URL? { chosen }

    /// Forget the choice (call on a transport failure or an NWPathMonitor path change).
    public func invalidate() { chosen = nil }

    public func select() async throws -> URL {
        if let chosen { return chosen }
        let t = transport, timeout = probeTimeout
        let ok = await withTaskGroup(of: (Int, Bool, Int).self) { group in
            for (i, base) in candidates.enumerated() {
                group.addTask {
                    let start = ContinuousClock.now
                    let req = HTTPRequest(url: base.appending(path: "api2/ping/"), timeout: timeout)
                    guard let r = try? await t.send(req) else { return (i, false, 0) }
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
        guard let i = ok.firstIndex(of: true) else { throw SeafileError.unreachable(candidates.compactMap(\.host)) }
        chosen = candidates[i]
        return candidates[i]
    }
}
