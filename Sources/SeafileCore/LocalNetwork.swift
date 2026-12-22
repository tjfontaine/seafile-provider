import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// macOS Local Network privacy (finding 270: a production server reached by a name that resolves to a
/// private LAN address failed the server check with "unreachable"; every Mac test so far used loopback,
/// which is exempt). Apple, TN3179:
/// - "Outgoing traffic to a local network address requires local network access", from macOS 15. This
///   covers a TCP connection from URLSession. Resolving a name that doesn't end in .local doesn't need it.
/// - "In general, app extensions share the Local Network privilege state of their container app". The
///   usage description goes in "the app's Info.plist, not to the app extension's".
/// - The system "may deny the operation immediately, before the user has responded to the alert".
/// So a refused first try is expected, and the person may have to allow Seafile in System Settings.
public enum LocalNetwork {
    /// Private, link-local and unique-local addresses: the ones that may be on a local network. Apple's
    /// test is narrower (an address on a broadcast-capable interface's network, not one reached over a
    /// VPN), so this only says the hint may apply.
    public static func isPrivate(_ address: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            let b = withUnsafeBytes(of: v4) { Array($0) }
            return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            return (b[0] & 0xFE) == 0xFC || (b[0] == 0xFE && (b[1] & 0xC0) == 0x80)
        }
        return false
    }

    /// The host's addresses from the system resolver (no local network access needed for a name that
    /// isn't .local). Empty when it doesn't resolve.
    public static func addresses(of host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Glibc)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(first) }
        var out: [String] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let a = p {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a.pointee.ai_addr, a.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                out.append(String(decoding: bytes, as: UTF8.self))
            }
            p = a.pointee.ai_next
        }
        return Array(Set(out)).sorted()
    }

    /// Whether the host is, or resolves to, a private address.
    public static func mayBeLocal(_ host: String) -> Bool {
        let h = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if isPrivate(h) { return true }
        return addresses(of: h).contains(where: isPrivate)
    }

    public static var hint: String {
        HostPlatform.current == .iOS
            ? "iOS may be blocking local network access: allow Seafile in Settings › Privacy & Security › Local Network, then try again."
            : "macOS may be blocking local network access: allow Seafile in System Settings › Privacy & Security › Local Network, then try again."
    }
}

extension SignInProblem {
    /// The message for a server check or sign-in that failed. When the host may be on the local network,
    /// an unreachable server also names the Local Network setting (270).
    public static func message(_ error: any Error, host: String, mayBeLocal: Bool) -> String {
        let m = message(error, host: host)
        guard mayBeLocal, cause(error) == .unreachable, m == message(.unreachable, host: host) else { return m }
        return m + " " + LocalNetwork.hint
    }
}
