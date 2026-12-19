import Foundation

/// What the client tells a person (and us) about itself: recent events and the network path in use.
/// Never holds tokens or file contents; paths are kept because they are what a person needs to see.
public struct DiagnosticEvent: Sendable, Equatable, Codable {
    public enum Level: String, Sendable, Codable { case debug, info, warning, error }
    public var time: Date
    public var level: Level
    public var category: String
    public var message: String
    /// The same event without names or paths (op ids at most), which the Mac's unified log shows in the
    /// clear: lifecycle lines VERIFY checks read ("not sent", "kept", finding 246c). Nil: the message is
    /// logged private there. The app's Diagnostics shows `message`.
    public var publicText: String? = nil
}

public actor Diagnostics {
    private var ring: [DiagnosticEvent] = []
    private let capacity: Int
    private let sink: (@Sendable (DiagnosticEvent) -> Void)?

    /// `sink` forwards every event (os.Logger on the Mac, stderr in tools).
    public init(capacity: Int = 2000, sink: (@Sendable (DiagnosticEvent) -> Void)? = nil) {
        self.capacity = capacity; self.sink = sink
    }

    /// `public`: the event again without names or paths (see `DiagnosticEvent.publicText`).
    public func log(_ level: DiagnosticEvent.Level, _ category: String, _ message: String, public publicText: String? = nil) {
        let e = DiagnosticEvent(time: Date(), level: level, category: category, message: Self.redact(message),
                                publicText: publicText.map(Self.redact))
        ring.append(e)
        if ring.count > capacity { ring.removeFirst(ring.count - capacity) }
        sink?(e)
    }

    public func recent(_ n: Int = 200, minimum: DiagnosticEvent.Level = .debug) -> [DiagnosticEvent] {
        let order: [DiagnosticEvent.Level] = [.debug, .info, .warning, .error]
        return Array(ring.filter { order.firstIndex(of: $0.level)! >= order.firstIndex(of: minimum)! }.suffix(n))
    }

    /// Belt and braces: strip anything that looks like a secret from messages (see `Redact`).
    static func redact(_ s: String) -> String { Redact.text(s) }
}

/// The one sanitiser for text that leaves the code: error descriptions, server bodies quoted in
/// errors, log lines, status and import files. Removes account and sync tokens, passwords, JWTs and the
/// tokens Seafile puts in upload, update and download link paths (review finding 19). Paths and names
/// stay: they are what a person needs to see.
public enum Redact {
    static let marker = "<redacted>"

    /// "key<sep>value" shapes: the value runs to the next quote, space, `&`, `,`, `;` or line end.
    static let prefixes = [
        "Token ", "Bearer ", "Basic ", "token=", "apiToken=", "password=", "passwd=", "jwt=", "sso_token=",
        "Seafile-Repo-Token: ", "Seafile-Repo-Token\":\"",
        "\"token\":\"", "\"token\": \"", "\"apiToken\":\"", "\"apiToken\": \"",
        "\"password\":\"", "\"password\": \"", "jwt_token\":\"", "jwt_token\": \"",
    ]

    /// Link paths whose next component is a bearer token.
    static let linkToken = try! NSRegularExpression(
        pattern: #"/(?:seafhttp/(?:upload-api|update-api|upload-blks-api|upload-aj|update-aj|files|zip)|client-sso-link)/([^/?#\s"'&<>]+)"#)

    public static func text(_ s: String) -> String {
        var out = s
        // link tokens first (they contain no spaces, so the prefix pass would not see them)
        let ns = out as NSString
        var pieces: [(NSRange, String)] = []
        for m in linkToken.matches(in: out, range: NSRange(location: 0, length: ns.length)) where m.range(at: 1).location != NSNotFound {
            pieces.append((m.range(at: 1), marker))
        }
        if !pieces.isEmpty {
            let mutable = NSMutableString(string: out)
            for (r, rep) in pieces.reversed() { mutable.replaceCharacters(in: r, with: rep) }
            out = mutable as String
        }
        for prefix in prefixes {
            var from = out.startIndex
            while let r = out.range(of: prefix, range: from..<out.endIndex) {
                let end = out[r.upperBound...].firstIndex(where: { " \"'&,;\n\r)".contains($0) }) ?? out.endIndex
                if out[r.upperBound..<end] == Substring(marker) || r.upperBound == end { from = end; continue }
                out.replaceSubrange(r.upperBound..<end, with: marker)
                from = out.index(r.upperBound, offsetBy: marker.count)
            }
        }
        return out
    }

    /// An error as text a person (or a log) may see.
    public static func error(_ e: any Error) -> String { text(String(describing: e)) }
}

/// Which way traffic goes, in words a person understands.
public struct PathReport: Sendable, Equatable, Codable {
    public enum Route: String, Sendable, Codable {
        case primaryDirect   // primary URL, not through a VPN
        case primaryViaVPN   // primary URL, but routed through a VPN interface (e.g. a subnet route)
        case alternate       // the alternate URL (e.g. a VPN-only name)
        case unknown
    }
    public var endpoint: String
    public var route: Route
    public var resolvedAddress: String?
    public var interface: String?      // en0, utun3 ... (Mac fills this from NWPath)
    public var probeMillis: [String: Int]
    public var checked: Date

    public init(endpoint: String, route: Route, resolvedAddress: String? = nil, interface: String? = nil, probeMillis: [String: Int] = [:], checked: Date = Date()) {
        self.endpoint = endpoint; self.route = route; self.resolvedAddress = resolvedAddress; self.interface = interface
        self.probeMillis = probeMillis; self.checked = checked
    }

    /// One line for the menu bar: "direct" / "through VPN" / "via alternate address".
    public var summary: String {
        switch route {
        case .primaryDirect: "direct"
        case .primaryViaVPN: "through VPN"
        case .alternate: "via alternate address"
        case .unknown: "connected"
        }
    }

    /// Classifies a route from what the Mac knows: the name used, the address it resolved to and the
    /// interface the route goes out of (`utun*` is a VPN interface, for example Tailscale or WireGuard).
    public static func classify(endpointHost: String, primaryHost: String, alternateHost: String?, address: String?, interface: String?) -> Route {
        if let alternateHost, endpointHost == alternateHost { return .alternate }
        if endpointHost == primaryHost {
            if let i = interface, i.hasPrefix("utun") || i.hasPrefix("ipsec") || i.hasPrefix("ppp") { return .primaryViaVPN }
            if let a = address, isOverlayVPNAddress(a) { return .primaryViaVPN }
            return .primaryDirect
        }
        return .unknown
    }

    /// Addresses overlay VPNs hand out: 100.64.0.0/10 (CGNAT, used by Tailscale and others) or Tailscale's fd7a:115c:a1e0::/48.
    public static func isOverlayVPNAddress(_ a: String) -> Bool {
        if a.lowercased().hasPrefix("fd7a:115c:a1e0:") { return true }
        let p = a.split(separator: ".").compactMap { Int($0) }
        return p.count == 4 && p[0] == 100 && (64...127).contains(p[1])
    }
}
