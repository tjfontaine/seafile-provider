import Foundation

// Mac bring-up findings 89-92: account names, signing in again, the signed-out state, and counts in
// words. Decisions only; the app and the extension apply them.

/// The name each account's domain shows in Finder (finding 89). Every account had "Seafile", so two
/// accounts could not be told apart. A name the person typed is kept when no other account has it; the
/// automatic name is "Seafile – <host>", or "Seafile – <user>@<host>" when another account uses the
/// same host.
public enum DomainNaming {
    public static let prefix = "Seafile – "
    /// The name every account had before finding 89, and the onboarding field's old default.
    public static let legacyDefault = "Seafile"

    /// The server's host as people know it: lowercased, with the port when it is not the default.
    public static func host(_ a: AccountConfig) -> String {
        let h = (a.primaryURL.host ?? a.primaryURL.absoluteString).lowercased()
        guard let p = a.primaryURL.port else { return h }
        let scheme = a.primaryURL.scheme?.lowercased()
        return (scheme == "https" && p == 443) || (scheme == "http" && p == 80) ? h : "\(h):\(p)"
    }

    /// A name we made (or the old default), as opposed to one the person typed: only these are renamed.
    public static func isAutomatic(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty || n == legacyDefault || n.hasPrefix(prefix)
    }

    /// The automatic name for `a` among `accounts` (`a` itself may be in the list or not).
    public static func automaticName(for a: AccountConfig, among accounts: [AccountConfig]) -> String {
        let h = host(a)
        let sameHost = accounts.contains { $0.id != a.id && host($0) == h }
        return prefix + (sameHost ? "\(a.username)@\(h)" : h)
    }

    /// Every account with the name it should have, in list order: a name the person typed is kept unless
    /// an earlier account already has it; otherwise the automatic name, made unique against the earlier
    /// ones (a number is added if needed). Automatic names follow the whole list: a second account on a
    /// host turns both into user@host.
    /// `reserved`: names in use outside the list, e.g. a registered domain with no account (finding 93: a
    /// name already in use makes the domain add fail with "a file with the same name already exists").
    public static func named(_ accounts: [AccountConfig], reserved: Set<String> = []) -> [AccountConfig] {
        var out: [AccountConfig] = []
        let reserved = Set(reserved.map { $0.lowercased() })
        for var a in accounts {
            let taken = reserved.union(out.map { $0.displayName.lowercased() })
            let typed = a.displayName.trimmingCharacters(in: .whitespaces)
            if !isAutomatic(typed), !taken.contains(typed.lowercased()) { a.displayName = typed; out.append(a); continue }
            let base = automaticName(for: a, among: accounts)
            var name = base, n = 2
            while taken.contains(name.lowercased()) { name = "\(base) (\(n))"; n += 1 }
            a.displayName = name
            out.append(a)
        }
        return out
    }

    /// The accounts whose name `named` changes (to save, and to give their domain the new name).
    public static func renamed(_ accounts: [AccountConfig], reserved: Set<String> = []) -> [AccountConfig] {
        zip(accounts, named(accounts, reserved: reserved)).compactMap { old, new in old.displayName == new.displayName ? nil : new }
    }
}

/// Signing in again (finding 90): the same server and user is the same account. Re-using its id keeps
/// its domain (the id is the domain identifier), its token slot (`token:<id>`, so the new token replaces
/// the old one) and its device id on the server; a second account or domain is never made for it.
public enum AccountMatch {
    /// Host and port of a URL as compared (scheme-insensitive: an http and an https address of the same
    /// host are the same server).
    static func key(_ u: URL) -> String {
        let h = (u.host ?? "").lowercased()
        let scheme = u.scheme?.lowercased()
        let port = u.port ?? (scheme == "http" ? 80 : 443)
        return "\(h):\(port == 80 || port == 443 ? 0 : port)"
    }

    /// The stored account for the same server and user as `candidate`, if any. The server matches when
    /// any address of one is an address of the other (signing in through the alternate address still
    /// finds the account); the username matches ignoring case and surrounding spaces.
    public static func existing(for candidate: AccountConfig, among accounts: [AccountConfig]) -> AccountConfig? {
        let user = candidate.username.trimmingCharacters(in: .whitespaces).lowercased()
        let hosts = Set(candidate.endpoints.map(key))
        return accounts.first { a in
            a.username.trimmingCharacters(in: .whitespaces).lowercased() == user && !hosts.isDisjoint(with: a.endpoints.map(key))
        }
    }

    /// What to save for a sign-in: the existing account updated with what was typed (addresses, http
    /// consent, device name), keeping its id, name and hidden libraries; or the candidate as a new
    /// account. `isNew` is false when an account was re-used.
    public static func resolve(_ candidate: AccountConfig, among accounts: [AccountConfig]) -> (account: AccountConfig, isNew: Bool) {
        guard var a = existing(for: candidate, among: accounts) else {
            // another server or user typed into a pre-filled form: a new account, never the stored one's id
            var fresh = candidate
            if accounts.contains(where: { $0.id == candidate.id }) { fresh.id = UUID().uuidString.lowercased() }
            return (fresh, true)
        }
        a.primaryURL = candidate.primaryURL
        a.alternateURL = candidate.alternateURL
        a.allowInsecureHTTP = candidate.allowInsecureHTTP
        a.allowInsecureHTTPAlternate = candidate.allowInsecureHTTPAlternate
        a.deviceName = candidate.deviceName.isEmpty ? a.deviceName : candidate.deviceName
        let typed = candidate.displayName.trimmingCharacters(in: .whitespaces)
        if !DomainNaming.isAutomatic(typed) { a.displayName = typed }
        return (a, false)
    }
}

/// The extension's "signed out" state (finding 91). After a 401 that a fresh keychain read did not fix,
/// the extension answers every system request with notAuthenticated (so the system marks the domain as
/// needing authentication) and the status says "Signed out", until the keychain holds a different token
/// (the app signed in again). Before, the status loop wrote "Up to date" over "Signed out" 15 s later
/// and enumerations answered from the local database, so the system never saw the 401.
public struct AuthGate: Sendable, Equatable {
    /// SHA-1 of the token that failed ("" when there was none); nil while signed in.
    private var failed: String?

    public init() {}

    public var signedOut: Bool { failed != nil }

    static func fingerprint(_ token: String?) -> String { token.map { SHA1.hexDigest(Data($0.utf8)) } ?? "" }

    /// A request failed with notAuthenticated while the keychain held `token`.
    public mutating func failed(token: String?) { failed = Self.fingerprint(token) }

    /// Before a request: throws `SeafileError.unauthorized` while the keychain still holds the token
    /// that failed. Returns true when a different token just cleared the gate (the app signed in again).
    @discardableResult
    public mutating func check(token: String?) throws -> Bool {
        guard let f = failed else { return false }
        guard let token, Self.fingerprint(token) != f else { throw SeafileError.unauthorized }
        failed = nil
        return true
    }

    /// A request succeeded: the token works.
    public mutating func succeeded() { failed = nil }
}

extension StatusSnapshot.State {
    /// The menu's state (finding 91): signed out wins over everything (a domain without a working token
    /// is never "Up to date"), then offline, then syncing.
    public static func derive(signedOut: Bool, online: Bool, pending: Int, active: Int) -> StatusSnapshot.State {
        if signedOut { return .signedOut }
        if !online { return .offline }
        return pending > 0 || active > 0 ? .syncing : .upToDate
    }
}

/// Counts in words (finding 92: "1 item need a look").
public enum Wording {
    /// "1 item", "2 items".
    public static func count(_ n: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(n) \(n == 1 ? singular : (plural ?? singular + "s"))"
    }

    /// "1 item needs a look", "3 items need a look".
    public static func needsALook(_ n: Int) -> String {
        "\(count(n, "item")) \(n == 1 ? "needs" : "need") a look"
    }
}

/// Saving a new account and adding its domain as one step (finding 93). Before, the account was saved and
/// then the domain added; a failed add left an account with no domain ("could not be added to Finder").
/// Now a failed add puts the account list back as it was (the new account gone, renamed ones restored),
/// runs `undoSignIn` (the app revokes the new token and removes it from the keychain), and throws.
public enum NewAccount {
    public static func commit(_ account: AccountConfig, renames: [AccountConfig], store: AccountStore,
                              addDomain: @Sendable (AccountConfig) async throws -> Void,
                              undoSignIn: @Sendable () async -> Void) async throws {
        let before = try store.load()
        do {
            try store.upsert(account)
            for r in renames { try store.upsert(r) }
        } catch {
            try? store.save(before)
            await undoSignIn()
            throw OnboardingFailure(.saveAccount, error)
        }
        do { try await addDomain(account) } catch {
            try? store.save(before)
            await undoSignIn()
            throw OnboardingFailure(.addDomain, detail: Setup.addDomainDetail(error))
        }
    }
}

extension Setup {
    /// Why a domain add failed, in plain words where we know the error (finding 93): NSCocoaErrorDomain
    /// 516 (NSFileWriteFileExistsError) is a Finder location with the same name.
    public static func addDomainDetail(_ error: any Error) -> String {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == 516 {
            return "a Finder location with this name already exists; choose another name in \"Name in Finder\""
        }
        return Redact.error(error)
    }
}
