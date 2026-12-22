import Foundation

// Mac bring-up findings 89-92: account names, signing in again, the signed-out state, and counts in
// words. Decisions only; the app and the extension apply them.

/// The name each account's domain shows in Finder (findings 89, 97, 98, 93b). Every account had "Seafile",
/// so two accounts could not be told apart.
/// - A new account gets a name no other account, registered domain or CloudStorage folder has: the name
///   the person typed, or the automatic "<host>" ("<user> (<host>)" when that host is already used; the
///   port only when it is not the default). Finder shows it as "Seafile - <name>" and its folder is
///   "Seafile-<name>" with the spaces taken out (finding 143: "Seafile – u on h" became the folder
///   "Seafile-Seafile–uonh"), so the automatic name has no "Seafile" of its own and reads the same
///   without spaces.
/// - A typed name that is taken is refused with a message, never silently replaced (93b).
/// - An existing account's name is never changed by adding another (98): renaming a domain moves its
///   folder under ~/Library/CloudStorage, which breaks paths, aliases and scripts.
public enum DomainNaming {
    /// The name every account had before finding 89.
    public static let legacyDefault = "Seafile"
    /// Finder's folder for a domain is ~/Library/CloudStorage/<this prefix><displayName> (seen on the Mac:
    /// "Seafile-Seafile", "Seafile-Collide").
    public static let folderPrefix = "Seafile-"

    /// The server's host as people know it: lowercased, with the port when it is not the default.
    public static func host(_ a: AccountConfig) -> String {
        let h = (a.primaryURL.host ?? a.primaryURL.absoluteString).lowercased()
        guard let p = a.primaryURL.port else { return h }
        let scheme = a.primaryURL.scheme?.lowercased()
        return (scheme == "https" && p == 443) || (scheme == "http" && p == 80) ? h : "\(h):\(p)"
    }

    /// The folder Finder should make for `displayName`: the system drops the spaces (seen on the Mac,
    /// finding 143).
    public static func expectedFolder(_ displayName: String) -> String {
        folderPrefix + displayName.filter { !$0.isWhitespace }
    }

    /// True when the system made `folder` for `displayName` under a different name because a folder of
    /// that name was already in ~/Library/CloudStorage (Mac re-test 93b: an empty "Seafile-Collide" was
    /// there, the app is sandboxed and can't list CloudStorage, so the check runs on the folder the system
    /// actually made). Unknown (nil) is not a collision.
    public static func folderCollided(_ folder: String?, displayName: String) -> Bool {
        // a collision is the expected name with something added ("… 2"); any other difference is the
        // system's own spelling of the name, which is not refused
        guard let folder else { return false }
        func norm(_ s: String) -> String { s.filter { !$0.isWhitespace }.precomposedStringWithCanonicalMapping }
        let got = norm(folder), want = norm(expectedFolder(displayName))
        return got != want && got.hasPrefix(want)
    }

    /// Display names taken by CloudStorage folders (their names, as listed in ~/Library/CloudStorage).
    public static func namesFromFolders(_ folders: [String]) -> Set<String> {
        Set(folders.filter { $0.hasPrefix(folderPrefix) }.map { String($0.dropFirst(folderPrefix.count)) })
    }

    public enum Taken: Error, Equatable, Sendable, CustomStringConvertible {
        /// The typed name is used by an account, a registered domain or a CloudStorage folder.
        case name(String)
        public var description: String {
            let p = HostPlatform.current
            switch self {
            case .name(let n): return "“\(n)” is already the name of a Seafile location on \(p.devicePhrase). Choose another name in “Name in \(p.fileAppName)”."
            }
        }
    }

    /// The name for a new account `a` (its `displayName` is what was typed; empty for automatic).
    /// `accounts` are the stored ones; `reserved` are names of registered domains and CloudStorage folders.
    /// Names compare case-insensitively.
    public static func nameForNew(_ a: AccountConfig, among accounts: [AccountConfig], reserved: Set<String> = []) -> Result<String, Taken> {
        let taken = Set(reserved.map { $0.lowercased() }).union(accounts.filter { $0.id != a.id }.map { $0.displayName.lowercased() })
        let typed = a.displayName.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty { return taken.contains(typed.lowercased()) ? .failure(.name(typed)) : .success(typed) }
        let h = host(a)
        let sameHost = accounts.contains { $0.id != a.id && host($0) == h }
        let short = h, long = "\(a.username) (\(h))"
        let base = sameHost || taken.contains(short.lowercased()) ? long : short
        var name = base, n = 2
        while taken.contains(name.lowercased()) { name = "\(base) (\(n))"; n += 1 }
        return .success(name)
    }

    /// The registered domain's name is what Finder shows and where its folder is: a stored account whose
    /// name differs takes the domain's (finding 99: the app said "Collide", Finder the old name). Returns
    /// the accounts to save.
    public static func followRegistered(_ accounts: [AccountConfig], registered: [String: String]) -> [AccountConfig] {
        accounts.compactMap { a in
            guard let d = registered[a.id], !d.isEmpty, d != a.displayName else { return nil }
            var b = a; b.displayName = d; return b
        }
    }
}

/// The same server and user is the same account (findings 90, 99). Its id is the domain identifier and
/// names its token slot (`token:<id>`).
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
}

/// "Add account…" (findings 99, 93b), decided before anything is signed in or saved.
public enum AddAccount {
    public enum Problem: Error, Equatable, Sendable, CustomStringConvertible {
        /// The server and user are already an account: nothing changes. `signedOut` offers Sign In Again.
        case alreadyAdded(name: String, accountID: String, signedOut: Bool)
        case nameTaken(String)

        public var description: String {
            switch self {
            case .alreadyAdded(let name, _, let signedOut):
                signedOut ? "This account is already in Seafile as “\(name)”, and it is signed out. Choose Sign In Again to sign in to it."
                          : "This account is already in Seafile as “\(name)”."
            case .nameTaken(let n): DomainNaming.Taken.name(n).description
            }
        }
    }

    /// The account to sign in and add: a fresh id (never a stored one's) and a name no location has.
    public static func check(_ candidate: AccountConfig, among accounts: [AccountConfig], reserved: Set<String> = [],
                             isSignedOut: (AccountConfig) -> Bool) -> Result<AccountConfig, Problem> {
        if let a = AccountMatch.existing(for: candidate, among: accounts) {
            return .failure(.alreadyAdded(name: a.displayName, accountID: a.id, signedOut: isSignedOut(a)))
        }
        var c = candidate
        if accounts.contains(where: { $0.id == c.id }) { c.id = UUID().uuidString.lowercased() }
        switch DomainNaming.nameForNew(c, among: accounts, reserved: reserved) {
        case .success(let n): c.displayName = n; return .success(c)
        case .failure(.name(let n)): return .failure(.nameTaken(n))
        }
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
/// Now a failed add puts the account list back as it was (the new account gone),
/// runs `undoSignIn` (the app revokes the new token and removes it from the keychain), and throws.
public enum NewAccount {
    public static func commit(_ account: AccountConfig, store: AccountStore,
                              addDomain: @Sendable (AccountConfig) async throws -> Void,
                              undoSignIn: @Sendable () async -> Void,
                              folder: @Sendable (AccountConfig) async -> String? = { _ in nil },
                              removeDomain: @Sendable (AccountConfig) async -> Void = { _ in }) async throws {
        let before = try store.load()
        do {
            try store.upsert(account)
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
        // Mac re-test 93b: with an empty "Seafile-<name>" folder already there and no account of that
        // name, the add succeeds and Finder's folder gets another name; that is a collision too
        if DomainNaming.folderCollided(await folder(account), displayName: account.displayName) {
            await removeDomain(account)
            try? store.save(before)
            await undoSignIn()
            throw OnboardingFailure(.addDomain, detail: Setup.folderTakenDetail)
        }
    }
}

extension Setup {
    /// Why a domain add failed, in plain words where we know the error (finding 93): NSCocoaErrorDomain
    /// 516 (NSFileWriteFileExistsError) is a Finder location with the same name.
    public static var folderTakenDetail: String {
        let app = HostPlatform.current.fileAppName
        return "a \(app) location with this name already exists; choose another name in \"Name in \(app)\""
    }

    public static func addDomainDetail(_ error: any Error) -> String {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == 516 { return folderTakenDetail }
        return Redact.error(error)
    }
}
