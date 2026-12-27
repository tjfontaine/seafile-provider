import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// HIG review findings 100-136: the decisions and words behind the app's interface, kept here so they are
// tested on Linux. The app and the extensions only show them.

// MARK: menu bar item (findings 102, 103)

/// What the menu bar item shows. Each state has its own glyph, so a person can tell them apart without
/// colour (103); the order is what matters most first.
public enum MenuBarState: String, Sendable, Equatable, CaseIterable {
    case notSetUp, signedOut, needsALook, offline, cantSync, syncing, starting, paused, upToDate

    /// `signedOut`: accounts signed out; `states`: each account's status (nil: no status yet; an account
    /// missing from `states` counts as nil).
    public static func derive(accounts: Int, signedOut: Int, needsALook: Int, states: [StatusSnapshot.State?]) -> MenuBarState {
        if accounts == 0 { return .notSetUp }
        if signedOut > 0 || states.contains(.signedOut) { return .signedOut }
        if needsALook > 0 { return .needsALook }
        if states.contains(.offline) { return .offline }
        // writes that keep failing (finding 201): not "Syncing" or "Up to date"
        if states.contains(.error) { return .cantSync }
        if states.contains(.syncing) { return .syncing }
        // paused accounts say nothing while another one is active; all paused is "Paused"
        let all = states + Array(repeating: nil, count: max(0, accounts - states.count))
        let active = all.filter { $0 != .paused }
        if active.isEmpty { return .paused }
        // an account whose extension hasn't reported yet is not "Up to date"
        if active.contains(where: { $0 == nil }) { return .starting }
        return .upToDate
    }

    /// The badge drawn on the Seafile glyph (an SF Symbol name; the base glyph is our own, never iCloud's).
    public var badgeSymbol: String? {
        switch self {
        case .notSetUp: "plus.circle.fill"
        case .signedOut: "person.fill"
        case .needsALook: "exclamationmark.circle.fill"
        case .offline: "network.slash"
        case .cantSync: "exclamationmark.triangle.fill"
        case .syncing: "arrow.2.circlepath"
        case .starting: "ellipsis.circle.fill"
        case .paused: "pause.circle.fill"
        case .upToDate: nil
        }
    }

    /// For VoiceOver and the tooltip: "Seafile: <the menu's summary line>".
    public static func accessibilityLabel(_ line: String) -> String { "Seafile: \(line)" }

    /// The overall state in words (finding 148: the label said "6 accounts" in every state).
    public func phrase(needsALook: Int) -> String {
        switch self {
        case .notSetUp: "not set up"
        case .signedOut: "signed out"
        case .needsALook: Wording.needsALook(needsALook)
        case .offline: "can't reach the server"
        case .cantSync: "can't sync some items"
        case .syncing: "syncing"
        case .starting: "starting"
        case .paused: "paused"
        case .upToDate: "up to date"
        }
    }

    /// The menu bar item's VoiceOver label (finding 159b): the overall state only, the one the glyph
    /// shows, "Seafile: up to date", "Seafile: 1 needs a look".
    /// Without the app's name: VoiceOver already says it (finding 169a: "Seafile, Seafile: up to date").
    public func title(needsALook: Int) -> String {
        let p = phrase(needsALook: needsALook)
        return p.prefix(1).uppercased() + p.dropFirst()
    }
}

/// Accounts whose server isn't answering (finding 148): one account's watcher seeing it means every
/// account on that server is unreachable, whether or not its own poll has failed yet.
public enum ServerReach {
    public static func spread(_ unreachable: Set<String>, accounts: [AccountConfig]) -> Set<String> {
        let down = Set(accounts.filter { unreachable.contains($0.id) }.map { AccountMatch.key($0.primaryURL) })
        return unreachable.union(accounts.filter { down.contains(AccountMatch.key($0.primaryURL)) }.map(\.id))
    }
}

// MARK: relative times (finding 106)

public enum RelativeTime {
    /// "just now", "1 minute ago", "3 hours ago", "2 days ago": whole words, no abbreviations.
    public static func ago(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, Int(now.timeIntervalSince(d)))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Wording.count(s / 60, "minute")) ago" }
        if s < 86400 { return "\(Wording.count(s / 3600, "hour")) ago" }
        return "\(Wording.count(s / 86400, "day")) ago"
    }
}

// MARK: Needs a look (findings 122, 123)

extension NeedsALookItem.Action {
    /// Button titles, in title case (finding 105).
    public func title(platform: HostPlatform = .current) -> String {
        switch self {
        case .openInBrowser: "Open in Web Browser"
        case .revealInFinder: "Show in \(platform.fileAppName)"
        case .retry: "Try Again"
        case .dismiss, .markResolved: "Mark as Resolved"
        case .dontUpload: "Don't Upload…"
        case .signIn: "Sign In…"
        case .freeUpSpace: "Free Up Space"
        }
    }

    public var title: String { title() }

    /// Stops a change from ever reaching the server (finding 123): destructive, and confirmed first.
    public var isDestructive: Bool { self == .dontUpload }
}

/// The confirmation before a destructive Needs-a-look action (finding 123).
public struct Confirmation: Sendable, Equatable {
    public let title: String
    public let message: String
    public let confirm: String
}

extension NeedsALookItem {
    /// The row's second line (finding 155): the account for an account-level item (sign in), else the
    /// library and path. It read "· /" for the sign-in row.
    public func locationLine(accountName: String) -> String {
        switch kind {
        case .signInNeeded: accountName
        case .encryptedLibrary: library
        default: library.isEmpty ? path : "\(library) · \(path)"
        }
    }

    /// What a row's buttons name for VoiceOver (finding 158): the file, else the library or account.
    public func speechSubject(accountName: String) -> String {
        switch kind {
        case .signInNeeded: return accountName
        case .encryptedLibrary: return library
        default:
            let f = fileName
            return f.isEmpty || f == "/" ? (library.isEmpty ? accountName : library) : f
        }
    }

    /// `detail` of a kept-both item whose copy holds the server's version (finding 153).
    public static let theirsTag = "theirs"
    public var fileName: String { (path as NSString).lastPathComponent }

    /// The second line: the kept copy's name for keptBoth (finding 122: it was stored but never shown).
    public var detailLine: String? {
        switch kind {
        case .keptBoth: copyPath.map { "\(detail == Self.theirsTag ? "Their version" : "Your version"): “\(($0 as NSString).lastPathComponent)”" }
        // why, in words (finding 201); the journal row is failed, so "will keep trying" was not true
        case .uploadFailed: (detail.flatMap(WriteFailure.init(rawValue:)) ?? .other).failedSentence
        default: nil
        }
    }

    public func confirmation(for action: Action, platform: HostPlatform = .current) -> Confirmation? {
        guard action == .dontUpload else { return nil }
        return Confirmation(title: "Stop trying to upload “\(fileName)”?",
                            message: "Your changed file stays on \(platform.devicePhrase) but won't be uploaded to the server.",
                            confirm: "Don't Upload")
    }
}

// MARK: notifications (finding 109)

/// A notification worth sending. Never for routine sync.
public struct UserNotice: Sendable, Equatable {
    public enum Kind: String, Sendable { case signedOut, keptBoth, uploadFailed, importDone, importFailed, spaceFreed, spaceNotFreed, pausedDownloads }
    public enum Action: Sendable, Equatable { case signIn, showInFinder(itemID: String?), retry(needsALookID: String), openApp }
    public let kind: Kind
    public let accountID: String
    /// Notifications with the same id replace each other (one per event).
    public let id: String
    public let title: String
    public let body: String
    public let action: Action?
    public let button: String?

    /// The notification category, a stable id per action (finding 155: it was built from the button's
    /// title, "seafile.Sign In…"). Nil: no button.
    public var categoryID: String? {
        guard button != nil, let action else { return nil }
        return Self.category(action)
    }

    static func category(_ a: Action) -> String? {
        switch a {
        case .signIn: "seafile.signIn"
        case .retry: "seafile.retry"
        case .showInFinder: "seafile.showInFinder"
        case .openApp: nil
        }
    }

    /// Every category with its button's title, registered once at launch.
    public static var categories: [(id: String, button: String)] {
        [("seafile.signIn", "Sign In…"), ("seafile.retry", "Try Again"), ("seafile.showInFinder", "Show in \(HostPlatform.current.fileAppName)")]
    }
}

/// Decides which notifications to send from successive status snapshots (finding 109; owner decision):
/// - signed out: always, once per sign-out;
/// - kept both: batched, one notification per `batchWindow` for the copies made in it;
/// - failed uploads: once per item, since they need someone to act;
/// - imports: when one finishes or stops.
/// The first snapshot seen for an account is a baseline: what was already there is not announced.
/// Codable, so the app keeps it across launches.
public struct NotificationPolicy: Codable, Sendable, Equatable {
    public static let batchWindow: TimeInterval = 180

    var seen: [String: Set<String>] = [:]          // account -> Needs-a-look ids already handled
    var signedOutNotified: Set<String> = []        // accounts told they are signed out
    var waitingCopies: [String: [String]] = [:]    // account -> kept-copy file names not announced yet
    var waitingSince: [String: Date] = [:]
    var waitingItem: [String: String] = [:]        // account -> the first copy's item id
    var pausedNotified: Set<String>? = nil         // accounts told downloads wait for Resume, this pause (nil in older files)

    public init() {}

    /// What makes a row new: a failed upload is the item and the reason, not the journal entry, so the
    /// system sending the same change again (a new entry each time) doesn't notify again (finding 202).
    static func key(_ item: NeedsALookItem) -> String {
        // by file (library and path), not item id: each create the system sends again is a new item (262)
        item.kind == .uploadFailed ? "upload:\(item.library):\(nfc(item.path)):\(item.detail ?? "")" : item.id
    }

    public mutating func update(accountID: String, accountName: String, snapshot s: StatusSnapshot, now: Date = Date()) -> [UserNotice] {
        var out: [UserNotice] = []
        let ids = Set(s.needsALook.map(Self.key))
        guard let known = seen[accountID] else {
            seen[accountID] = ids // baseline
            if s.state == .signedOut { signedOutNotified.insert(accountID) }
            return []
        }
        if s.state == .signedOut {
            if !signedOutNotified.contains(accountID) {
                signedOutNotified.insert(accountID)
                out.append(UserNotice(kind: .signedOut, accountID: accountID, id: "signedout-\(accountID)",
                                      title: "Seafile is signed out",
                                      body: "Seafile is signed out of “\(accountName)”. Files won't sync until you sign in again.",
                                      action: .signIn, button: "Sign In…"))
            }
        } else {
            signedOutNotified.remove(accountID)
        }
        // Finder shows only "error -36" for a download refused while paused (Mac results for 5ddf70f): once
        // per pause, a notification says why
        if s.state == .paused, (s.pausedRefusals ?? 0) > 0 {
            if pausedNotified?.contains(accountID) != true {
                pausedNotified = (pausedNotified ?? []).union([accountID])
                out.append(UserNotice(kind: .pausedDownloads, accountID: accountID, id: "paused-\(accountID)",
                                      title: "Seafile is paused", body: PauseText.downloadsWait, action: .openApp, button: nil))
            }
        } else if s.state != .paused {
            pausedNotified?.remove(accountID)
        }
        for item in s.needsALook where !known.contains(Self.key(item)) {
            switch item.kind {
            case .keptBoth:
                if waitingCopies[accountID, default: []].isEmpty { waitingSince[accountID] = now; waitingItem[accountID] = item.itemID }
                waitingCopies[accountID, default: []].append(item.fileName)
            case .uploadFailed:
                out.append(UserNotice(kind: .uploadFailed, accountID: accountID, id: "upload-\(accountID)-\(Self.key(item))",
                                      title: "Seafile couldn't upload a file",
                                      body: "“\(item.fileName)” couldn't be uploaded to “\(item.library)”.",
                                      action: .retry(needsALookID: item.id), button: "Try Again"))
            default: break
            }
        }
        seen[accountID] = known.union(ids)
        if let n = flush(accountID, now: now) { out.append(n) }
        return out
    }

    /// When the next batch of kept copies is due (finding 163: a batch was sent only with the next status
    /// change after its window, so a conflict with nothing after it was never announced). The app sets a
    /// timer for this and calls `due(now:)`.
    public var nextDue: Date? { waitingSince.values.min().map { $0.addingTimeInterval(Self.batchWindow) } }

    /// Every batch whose window has ended, for every account.
    public mutating func due(now: Date = Date()) -> [UserNotice] {
        waitingSince.keys.sorted().compactMap { flush($0, now: now) }
    }

    mutating func flush(_ accountID: String, now: Date) -> UserNotice? {
        guard let since = waitingSince[accountID], now.timeIntervalSince(since) >= Self.batchWindow,
              let names = waitingCopies[accountID], !names.isEmpty else { return nil }
        let platform = HostPlatform.current
        let body = names.count == 1
            ? "“\(names[0])” was changed on \(platform.devicePhrase) and on the server. Both versions were kept."
            : "\(names.count) files were changed on \(platform.devicePhrase) and on the server. Both versions of each were kept."
        let n = UserNotice(kind: .keptBoth, accountID: accountID, id: "kept-\(accountID)-\(Int(since.timeIntervalSince1970))",
                           title: "Seafile kept both versions", body: body,
                           action: .showInFinder(itemID: names.count == 1 ? waitingItem[accountID] : nil), button: "Show in \(platform.fileAppName)")
        waitingCopies[accountID] = []; waitingSince[accountID] = nil; waitingItem[accountID] = nil
        return n
    }

    /// An import finished (`failed` false) or stopped.
    public static func importNotice(accountID: String, jobID: String, folder: String, library: String, files: Int, stopped: Bool, reason: String?,
                                    skipped: String? = nil) -> UserNotice {
        stopped
            ? UserNotice(kind: .importFailed, accountID: accountID, id: "import-\(jobID)", title: "Import stopped",
                         body: "Import of “\(folder)” stopped\(reason.map { ": \($0)" } ?? ""). Open Seafile to try again.",
                         action: .openApp, button: nil)
            : UserNotice(kind: .importDone, accountID: accountID, id: "import-\(jobID)", title: "Import finished",
                         body: "Imported “\(folder)” into “\(library)”: \(Wording.count(files, "file"))\(skipped.map { ", \($0)" } ?? "").",
                         action: .openApp, button: nil)
    }
}

// MARK: Settings (findings 118, 119, 121)

public enum AlternateAddress {
    public enum Problem: Error, Equatable, Sendable, CustomStringConvertible {
        case invalid, insecure, sameAsPrimary
        public var description: String {
            switch self {
            case .invalid: "Enter a full address, such as https://files.example.org."
            case .insecure: "This address uses plain http, which isn't secure. Use an https address."
            case .sameAsPrimary: "This is the same as the server's address."
            }
        }
    }

    /// What the person typed for the alternate address: empty removes it; anything else must be a valid
    /// address, or the old one is kept and the problem shown (finding 118: an invalid entry silently
    /// deleted a working address).
    public static func parse(_ typed: String, primary: URL, allowInsecureHTTP: Bool) -> Result<URL?, Problem> {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .success(nil) }
        if t.contains(" ") { return .failure(.invalid) }
        do {
            let u = try AccountConfig.normalize(t, allowInsecureHTTP: allowInsecureHTTP)
            if u == primary { return .failure(.sameAsPrimary) }
            return .success(u)
        } catch AccountConfig.Problem.insecure {
            return .failure(.insecure)
        } catch {
            return .failure(.invalid)
        }
    }

    public static let footer = "Another address for the same server, for example one that works over your VPN. Seafile uses whichever one answers."
}

public enum RemoveAccountText {
    public static func title(_ name: String, platform: HostPlatform = .current) -> String { "Remove “\(name)” from \(platform.devicePhrase)?" }

    /// `pending`: changes not uploaded yet (nil: unknown). `notUploaded`: items that couldn't be uploaded
    /// (Needs a look: failed, refused, read-only; finding 272). Files chosen not to upload are not counted
    /// here, so the last sentence always says where such files go.
    public static func message(pending: Int?, notUploaded: Int = 0, platform: HostPlatform = .current) -> String {
        if platform == .iOS {
            var s = "Any files or changes that haven't been uploaded will be permanently discarded. This account's files will no longer appear in Files on this device. Everything already uploaded stays on the server."
            if let p = pending, p > 0 {
                s += " \(Wording.count(p, "change")) \(p == 1 ? "hasn't" : "haven't") been uploaded yet."
            }
            if notUploaded > 0 {
                s += " \(Wording.count(notUploaded, "item")) couldn't be uploaded (see Needs a Look)."
            }
            return s
        }
        var s = "Its files will no longer appear in Finder on this Mac. Everything already uploaded stays on the server."
        if let p = pending, p > 0 {
            s += " \(Wording.count(p, "change")) \(p == 1 ? "hasn't" : "haven't") been uploaded yet. \(p == 1 ? "It" : "They") will be saved in a folder on this Mac."
        }
        if notUploaded > 0 {
            s += " \(Wording.count(notUploaded, "item")) couldn't be uploaded (see Needs a look)."
        }
        s += " Files that aren't on the server, including ones you chose not to upload, are kept in a folder on this Mac."
        return s
    }

    public static func done(folder: String) -> String { "Changes that weren't uploaded were saved to “\(folder)”." }
    public static func done(folder: String, in location: String) -> String {
        "Changes that weren't uploaded were saved to “\(folder)” in \(location)."
    }
    public static let doneNothingKept = "Removed. Everything was already on the server."
    public static func done(files: Int, folder: String, in location: String) -> String {
        "Removed. \(Wording.count(files, "file")) that \(files == 1 ? "wasn't" : "weren't") on the server \(files == 1 ? "was" : "were") kept in “\(folder)” in \(location)."
    }
    public static func doneUnchecked(accountFolder: String, in parent: String) -> String {
        "Removed. Seafile couldn't look in “\(parent)” to see whether macOS kept files that weren't on the server. If it did, they're in a folder named “\(accountFolder) (…)” there."
    }
    public static func doneUnreadable(folder: String) -> String {
        "Removed. Files that weren't on the server may have been kept in “\(folder)”. Seafile couldn't look inside it."
    }
}

/// What Remove Account tells the person afterwards (findings 142, 272). The system returns a URL for the
/// preserved changes even when there were none, and that folder may not exist (seen on the Mac: a
/// "Seafile-Collide (<date>)" that was nowhere). Apple documents neither the URL nor when the folder is
/// filled. On the Mac (272) the kept files were in a folder named after the account's own, with the date
/// of the removal: "<account folder> (<date>)". The returned URL said empty or missing, and the alert
/// said everything was on the server, though a Don't Upload file and a file refused for quota were kept.
/// So the outcome looks at the returned URL and at every such dated sibling of the account's folder made
/// since the removal began. It counts every file below each one, at any depth.
public enum RemovedAccount: Equatable, Sendable {
    case nothingKept
    /// Files that weren't on the server, kept by macOS in `folder`.
    case kept(URL, files: Int)
    /// A folder is there but couldn't be read (the sandbox): it is named, and the count is unknown.
    case unreadable(URL)
    /// The folder that holds the accounts' folders couldn't be listed, so a kept folder wasn't looked
    /// for (P1 2026-12-19: this read "a kept folder could not be read" and named that parent, though
    /// a kept folder was there). `accountFolder`: the name macOS dates a kept folder from.
    case unchecked(URL, accountFolder: String)

    /// Every file below `dir` (.DS_Store aside); nil when it can't be read.
    public static func fileCount(_ dir: URL, fileManager: FileManager = .default) -> Int? {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: dir.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let size = (try? fileManager.attributesOfItem(atPath: dir.path)[.size] as? NSNumber)?.intValue ?? 0
            return size > 0 ? 1 : 0
        }
        guard (try? fileManager.contentsOfDirectory(atPath: dir.path)) != nil,
              let e = fileManager.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return nil }
        var n = 0
        for case let u as URL in e where u.lastPathComponent != ".DS_Store" {
            if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { n += 1 }
        }
        return n
    }

    /// `returned`: what remove(_:mode:) gave back. `accountFolder`: the account's folder in Finder, read
    /// before the removal. `since`: when the removal began (a dated sibling older than that is another one).
    public static func outcome(_ returned: URL?, accountFolder: URL? = nil, since: Date = .distantPast,
                               fileManager: FileManager = .default) -> RemovedAccount {
        var candidates: [URL] = returned.map { [$0] } ?? []
        var unread: URL?, unchecked: (URL, String)?
        if let a = accountFolder {
            let parent = a.deletingLastPathComponent(), prefix = a.lastPathComponent + " ("
            let listed = try? fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.creationDateKey])
            // the folder that holds the accounts' folders can't be read (the sandbox): never "nothing kept"
            if listed == nil { unchecked = (parent, a.lastPathComponent) }
            let siblings = listed ?? []
            for found in siblings where found.lastPathComponent.hasPrefix(prefix) {
                let s = parent.appendingPathComponent(found.lastPathComponent) // the same URL form as the caller's
                let made = (try? found.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantFuture
                if made >= since.addingTimeInterval(-60), !candidates.contains(where: { $0.standardizedFileURL == s.standardizedFileURL }) { candidates.append(s) }
            }
        }
        var best: (URL, Int)?
        for c in candidates {
            switch fileCount(c, fileManager: fileManager) {
            case nil: if fileManager.fileExists(atPath: c.path) { unread = c }
            case let n? where n > 0: if n > (best?.1 ?? 0) { best = (c, n) }
            default: break
            }
        }
        if let (u, n) = best { return .kept(u, files: n) }
        if let u = unread { return .unreadable(u) }
        if let (p, name) = unchecked { return .unchecked(p, accountFolder: name) }
        return .nothingKept
    }

    public var message: String {
        switch self {
        case .nothingKept: RemoveAccountText.doneNothingKept
        case .kept(let u, let n): RemoveAccountText.done(files: n, folder: u.lastPathComponent, in: u.deletingLastPathComponent().path)
        case .unreadable(let u): RemoveAccountText.doneUnreadable(folder: u.lastPathComponent)
        case .unchecked(let p, let name): RemoveAccountText.doneUnchecked(accountFolder: name, in: p.lastPathComponent)
        }
    }

    /// The folder for Show in Finder; nil when nothing was kept.
    public var folder: URL? {
        switch self {
        case .nothingKept: nil
        case .kept(let u, _), .unreadable(let u), .unchecked(let u, _): u
        }
    }

    /// For the public log line: a count, no names.
    public var logLine: String {
        switch self {
        case .nothingKept: "removed domain: nothing kept"
        case .kept(_, let n): "removed domain: kept \(n) file(s) not on the server"
        case .unreadable: "removed domain: a kept folder is there but could not be read"
        case .unchecked: "removed domain: the folder holding the accounts' folders could not be listed, so a kept folder was not looked for"
        }
    }
}

extension AccountConfig {
    /// For Settings (finding 121): the host, not the raw URL.
    public var serverHost: String { DomainNaming.host(self) }
    public var signedInAs: String { "Signed in as \(username)" }
}

// MARK: onboarding (finding 114)

/// Sign-in and server-check failures as sentences a person can act on; the raw error goes to the log.
public enum SignInProblem {
    public enum Cause: String, Sendable, Equatable { case credentials, unreachable, hostNotFound, refused, localNetworkDenied, certificate, notSeafile, insecure, other }

    public static func cause(_ error: any Error) -> Cause {
        switch error {
        case let e as SeafileError:
            switch e {
            case .unauthorized, .forbidden: return .credentials
            case .server(let status, _) where status == 400 || status == 401: return .credentials
            case .notFound, .server(404, _): return .notSeafile
            case .transport, .unreachable: return .unreachable
            case .hostNotFound: return .hostNotFound
            case .connectionRefused: return .refused
            case .localNetworkDenied: return .localNetworkDenied
            case .insecureTransport: return .insecure
            default: return .other
            }
        case let f as OnboardingFailure: return f.cause ?? .other
        case let p as AccountConfig.Problem:
            if case .insecure = p { return .insecure }
            return .other
        default:
            let ns = error as NSError
            if let n = SeafileError.network(error, host: "") { return cause(n) }
            if ns.domain == NSURLErrorDomain { return (-1206 ... -1200).contains(ns.code) ? .certificate : .unreachable }
            return .other
        }
    }

    public static func message(_ cause: Cause, host: String, platform: HostPlatform = .current) -> String {
        switch cause {
        case .credentials: "The username or password is incorrect."
        case .unreachable: "Seafile couldn't connect to “\(host)”. Check the address, and that \(platform.devicePhrase) is online or on your VPN."
        case .hostNotFound: "The server name “\(host)” can't be found. Check the address, and that \(platform.devicePhrase) is online or on your VPN."
        case .refused: "“\(host)” refused the connection. Check the address and port, and that Seafile is running on the server."
        case .localNetworkDenied:
            platform == .iOS
                ? "iOS is blocking Seafile from your local network, so it can't reach “\(host)”. Allow Seafile in Settings › Privacy & Security › Local Network, then try again."
                : "macOS is blocking Seafile from your local network, so it can't reach “\(host)”. Allow Seafile in System Settings › Privacy & Security › Local Network, then try again."
        case .certificate: "The server's security certificate isn't valid."
        case .notSeafile: "That address doesn't look like a Seafile server."
        case .insecure: "This address uses plain http, which isn't secure. Use https, or allow plain http for it."
        case .other: "Sign-in didn't work. Check the address, your username and your password, then try again."
        }
    }

    public static func message(_ error: any Error, host: String) -> String {
        if let f = error as? OnboardingFailure, f.step != .signIn { return f.description }
        if let p = error as? AccountConfig.Problem {
            switch p {
            case .noHost, .notHTTP: return "Enter a server address, such as files.example.org."
            case .sameAsPrimary: return AlternateAddress.Problem.sameAsPrimary.description
            default: break
            }
        }
        return message(cause(error), host: host)
    }

    static func unreachable(_ host: String) -> String { message(.unreachable, host: host) }
}

/// A sign-in that failed, in plain words (thrown by the app's sign-in; finding 114).
public struct SignInFailure: Error, Sendable, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ error: any Error, host: String) { description = SignInProblem.message(error, host: host) }
}

// MARK: Finder actions (findings 130, 133)

/// Kept-both copies, so the "Why Is There a Copy?" action shows only on them (finding 130: it matched any
/// name with ", " and ")").
public enum KeptCopies {
    public static func key(repo: RepoID, path: String) -> String { repo.value + "\u{0}" + path }

    /// The copies open conflicts point at. An upload the server rejected keeps its staged file there,
    /// which is not a copy in the library.
    public static func keys(_ conflicts: [ConflictRecord]) -> Set<String> {
        Set(conflicts.compactMap { c in
            guard c.reason != .uploadRejected, let p = c.copyPath, p.hasPrefix("/") else { return nil }
            return key(repo: c.repo, path: p)
        })
    }

    public static let unmatched = "Seafile didn't make this copy, or the conflict is already resolved."

    public static func explanation(copyName: String, originalName: String, platform: HostPlatform = .current) -> String {
        "“\(copyName)” has the changes made on \(platform.devicePhrase). “\(originalName)” has the version from the server. Keep the one you want and delete the other."
    }
}

extension WebLinks {
    /// A library's trash on the website (seahub: repo/<id>/trash/?path=), where deleted files are restored
    /// (finding 133).
    public static func trashURL(server: URL, repo: RepoID, path: String = "/") -> URL? {
        var c = URLComponents(url: server, resolvingAgainstBaseURL: false)
        let base = c?.path.hasSuffix("/") == true ? String(c!.path.dropLast()) : (c?.path ?? "")
        c?.path = base + "/repo/\(repo.value)/trash/"
        if path != "/" { c?.percentEncodedQueryItems = FormEncoding.items([URLQueryItem(name: "path", value: path)]) }
        return c?.url
    }

    /// Finding 151: Move to Trash goes to the library trash. Finding 167: Finder's Trash window doesn't
    /// list them (the system never asks for our trash), so the way back is Restore Deleted Files, not Put
    /// Back.
    public static func deletedFilesNote(platform: HostPlatform = .current) -> String {
        platform == .iOS
            ? "Items you delete go to the library's trash on the server. To get one back, open Accounts, choose your account, and tap Restore Deleted Files."
            : "Items you move to the Trash go to the library's trash on the server, not to the Trash on this Mac. To get one back, choose Seafile Settings › Accounts › Restore Deleted Files, which opens the library's trash on the website."
    }
    public static var deletedFilesNote: String { deletedFilesNote() }
}

// MARK: Finder action sheet (findings 132, 134)

/// The action sheet's words. It never sends people to the menu bar (which may be hidden) and never shows
/// the system's own error text (finding 132).
public enum ActionSheetText {
    public static let signedOutTitle = "Sign in to Seafile"
    public static let signedOutMessage = "Seafile is signed out, so these files can't sync."
    public static let cantSyncTitle = "Seafile can't sync right now"
    public static func cantSyncMessage(platform: HostPlatform = .current) -> String {
        "Check that \(platform.devicePhrase) is online, then try again."
    }
    public static var cantSyncMessage: String { cantSyncMessage() }
    public static let unknownAction = "This action isn't available for this item."
    public static let noDomain = "This item isn't in a Seafile location."
    public static let signInButton = "Sign In…"

    public static func linkFailure(_ f: ActionLink.Failure) -> String { linkFailure(f, platform: .current) }

    public static func linkFailure(_ f: ActionLink.Failure, platform: HostPlatform) -> String {
        switch f {
        case .noItem: "No item was selected."
        case .noAccount: "Seafile couldn't read the account for this location. Open Seafile and try again."
        case .noState, .notFound: "Seafile doesn't know where this item is on the server yet. Wait for it to sync, then try again."
        case .noURL: "Seafile couldn't make a web address for this item."
        case .dbError: "Seafile couldn't read its list of items. Try again. If it keeps happening, open Seafile's Diagnostics."
        case .systemID: "\(platform.fileAppName) didn't say which item this is. Try again from the item itself."
        }
    }

    /// The URL the sheet's Sign In… button opens: the app, at the sign-in form for this account.
    public static func signInURL(accountID: String) -> URL? {
        var c = URLComponents()
        c.scheme = AppURL.scheme; c.host = "sign-in"; c.path = "/" + accountID
        return c.url
    }
}

/// The app's own URLs (`seafile-provider://sign-in/<account id>`), opened by the action sheet (finding 132).
public enum AppURL {
    public static let scheme = "seafile-provider"
    public enum Request: Equatable, Sendable { case signIn(accountID: String), open }
    public static func parse(_ url: URL) -> Request? {
        guard url.scheme == scheme else { return nil }
        switch url.host {
        case "sign-in":
            let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return id.isEmpty || id.contains("/") ? .open : .signIn(accountID: id)
        default: return .open
        }
    }
}

/// What a refused write says, so people know what to do (finding 134).
/// Pause in the menu (SyncPause).
public enum PauseText {
    public static let pause = "Pause Syncing"
    public static let resume = "Resume Syncing"
    /// What the system shows for the disconnected domain (NSFileProviderManager.disconnect).
    public static let freeUpSpace = "Free Up Space"
    /// The once-per-pause notification when a download was refused (Finder shows only its error -36).
    public static let downloadsWait = "Seafile is paused; some files will download after Resume."
}

public enum PermissionText {
    public static let readOnly = "This library is shared with you as read-only. To edit this file, copy it to another folder first."
    public static let encrypted = "This library is encrypted. Open it on the website to use it."
    public static func paused(platform: HostPlatform = .current) -> String {
        platform == .iOS
            ? "Seafile is paused. Choose Resume Syncing in the Seafile app to download and upload again."
            : "Seafile is paused. Choose Resume Syncing in the Seafile menu to download and upload again."
    }
    public static var paused: String { paused() }
    public static func pausedFetch(platform: HostPlatform = .current) -> String {
        platform == .iOS
            ? "Seafile is paused, so it isn't downloading this now. Open the file again, or choose Resume Syncing in the Seafile app."
            : "Seafile is paused, so it isn't downloading this now. Open the file again, or choose Resume Syncing in the Seafile menu."
    }
    public static var pausedFetch: String { pausedFetch() }
    public static func lowDiskSpace(platform: HostPlatform = .current) -> String {
        platform == .iOS
            ? "This device is low on space, so Seafile stopped downloading. Free up space, then open the file again."
            : "This Mac is low on space, so Seafile stopped downloading. Free up space, then open the file again."
    }
    public static var lowDiskSpace: String { lowDiskSpace() }
}

// MARK: import rows (findings 125, 126)

extension ImportJob {
    /// "Importing “Photos” into “Family”"
    public var runningTitle: String { "Importing “\(displayName)” into “\(libraryName)”" }
    /// "120 of 400 files" (", 2 couldn't be imported")
    public var progressLine: String {
        "\(filesDone) of \(Wording.count(filesTotal, "file"))" + (failed > 0 ? ", \(failed) couldn't be imported" : "")
    }
    /// "Import of “Photos” stopped: <reason>"
    public var stoppedLine: String { "Import of “\(displayName)” stopped" + (lastError.map { ": \($0)" } ?? ".") }
    /// "Imported “Photos”: 400 files"
    public var doneLine: String {
        "Imported “\(displayName)”: \(Wording.count(filesDone, "file"))"
            + ((skippedExisting ?? 0) > 0 ? ", \(skippedExisting!) already there" : "")
            + (failed > 0 ? ", \(failed) couldn't be imported" : "")
            + (skippedSummary.map { ", \($0)" } ?? "")
    }

    /// "1 skipped (link)", "3 skipped (2 links, 1 name)": kinds only, no names (finding 255).
    public var skippedSummary: String? { Self.summary(skippedLocal ?? [:]) }

    public static func summary(_ counts: [String: Int]) -> String? {
        let total = counts.values.reduce(0, +)
        guard total > 0 else { return nil }
        let kinds = counts.filter { $0.value > 0 }.sorted { $0.key < $1.key }
        let what = kinds.count == 1 ? kinds[0].key : kinds.map { Wording.count($0.value, $0.key) }.joined(separator: ", ")
        return "\(total) skipped (\(what))"
    }

    public enum Row: Equatable, Sendable { case running, stopped, done, hidden }
    /// Which row the menu shows. A finished import stays until closed (125: it vanished); a cancelled one
    /// is gone.
    public var row: Row {
        if isRunning { return .running }
        switch outcome {
        case .failed: return .stopped
        case .completed: return .done
        default: return .hidden
        }
    }
}

public enum ImportText {
    public static func explanation(folder: String) -> String {
        "Copies “\(folder)” into Seafile. Nothing on this Mac changes. Files already in the library are skipped. A different file with the same name is kept alongside, never replaced."
    }
    public static let tip = "Tip: In Finder, Control-click a folder and choose Services › Import into Seafile."
    public static let topLevel = "Top Level of Library"
}

// MARK: Settings, login item and onboarding words (findings 110, 112, 115, 120)

public enum SettingsText {
    /// A library the person doesn't own (P0): read-only in Finder/Files unless allowed.
    public static func allowChanges(platform: HostPlatform = .current) -> String {
        "Allow changes from \(platform.devicePhrase)"
    }
    public static var allowChanges: String { allowChanges() }
    public static func sharedFooter(platform: HostPlatform = .current) -> String {
        "Shared with you. Read-only in \(platform.fileAppName) unless you allow changes."
    }
    public static var sharedFooter: String { sharedFooter() }
    public static let sharedReadOnly = "Shared with you, read-only."
    public static let openAtLogin = "Open at Login"
    public static let openAtLoginFooter = "Seafile needs to be open to notice changes made on other devices and on the website."
    public static func librariesHeading(platform: HostPlatform = .current) -> String {
        "Show in \(platform.fileAppName)"
    }
    public static var librariesHeading: String { librariesHeading() }
    public static func librariesFooter(platform: HostPlatform = .current) -> String {
        platform == .iOS
            ? "Hidden libraries stay on the server and on the website. Restore Deleted Files opens a library's trash on the website, where deleted items are kept."
            : "Hidden libraries stay on the server and on the website. Restore Deleted Files opens a library's trash on the website, where items you moved to the Trash are kept."
    }
    public static var librariesFooter: String { librariesFooter() }
    public static func librariesSignedOut(platform: HostPlatform = .current) -> String {
        "Sign in to choose which libraries appear in \(platform.fileAppName)."
    }
    public static var librariesSignedOut: String { librariesSignedOut() }
    public static let librariesFailed = "Couldn't load your libraries."
    public static let librariesEmpty = "This account has no libraries yet."
    // New libraries are made here, not by a folder at the top level in Finder/Files (finding 205)
    public static let newLibrary = "New Library…"
    public static let newLibraryTitle = "New Library"
    public static func newLibraryMessage(platform: HostPlatform = .current) -> String {
        "The library appears in \(platform.fileAppName) and on the website."
    }
    public static var newLibraryMessage: String { newLibraryMessage() }
    public static let newLibraryFailed = "Couldn't create the library."

    /// Why a new library name can't be used, or nil.
    public static func newLibraryProblem(_ name: String, existing: [String]) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { return "Enter a name." }
        if n.contains("/") || n.contains("\\") { return "A library name can't contain / or \\." }
        if existing.contains(where: { nfc($0).lowercased() == nfc(n).lowercased() }) { return "There is already a library named “\(n)”." }
        return nil
    }

    /// Why a new encrypted library's password can't be used, or nil.
    public static func newLibraryPasswordProblem(_ password: String, confirm: String, encrypted: Bool) -> String? {
        guard encrypted else { return nil }
        if password.isEmpty { return "Enter a password for the encrypted library." }
        if password.count < 8 { return "Use a password of at least 8 characters." }
        if password != confirm { return "The passwords don't match." }
        return nil
    }
}

public enum OnboardingText {
    public static func ready(platform: HostPlatform = .current) -> String {
        platform == .iOS
            ? "Seafile is ready. Your libraries appear in the Files app."
            : "Seafile is ready. Your libraries are in Finder's sidebar under Locations."
    }
    public static var ready: String { ready() }
    public static func deviceName(platform: HostPlatform = .current) -> String {
        platform == .iOS ? "Name of this device" : "Name of this Mac"
    }
    public static var deviceName: String { deviceName() }
    public static let deviceNameFooter = "Shown on copies Seafile keeps when a file is changed in two places at once."
    public static let insecureTitle = "This server doesn't support a secure connection."
    public static let insecureMessage = "If you continue, your password and files are sent unencrypted. Only do this on a network you trust."
    public static let insecureConfirm = "Connect Anyway"

    /// Offer plain http (as a confirmation) only when the https address failed for a reason plain http
    /// could fix, and the person didn't type an https address on purpose (finding 112).
    public static func offerPlainHTTP(typed: String, error: any Error) -> Bool {
        if typed.lowercased().hasPrefix("https://") { return false }
        if typed.lowercased().hasPrefix("http://") { return true }
        switch error {
        case let e as SeafileError:
            switch e { case .transport, .unreachable, .connectionRefused, .insecureTransport: return true; default: return false }
        default:
            return (error as NSError).domain == NSURLErrorDomain
        }
    }
}

extension ImportText {
    /// Why an import stopped, in plain words (finding 125); the error itself goes to the log.
    public static func reason(_ error: any Error) -> String {
        switch error {
        case let e as SeafileError:
            switch e {
            case .transport, .unreachable, .hostNotFound, .connectionRefused, .localNetworkDenied: return "the server couldn't be reached"
            case .unauthorized: return "Seafile is signed out"
            case .forbidden: return "you can't add files to this library"
            case .server(let status, _) where status == 443: return "the library is full"
            default: return "the server refused a file"
            }
        case is CocoaError: return "a file on this Mac couldn't be read"
        default: return "something went wrong"
        }
    }
    public static let folderGone = "the folder can't be found any more"
}

// MARK: app-level problems (finding 107)

/// A problem shown in the menu: plain words, an action that fixes it when there is one, and a close
/// button. The technical detail goes to the log and Diagnostics, not here.
public struct AppProblem: Sendable, Equatable {
    public let message: String
    public let action: SetupAction?
    public let button: String?
    public init(_ message: String, action: SetupAction? = nil, button: String? = nil) {
        self.message = message; self.action = action; self.button = button
    }

    public static let loginItem = AppProblem("Seafile couldn't add itself to Login Items. Open Login Items Settings to allow it.",
                                             action: .openLoginItemsSettings, button: "Open Login Items Settings")
    public static var inbox: AppProblem {
        AppProblem("Seafile couldn't pass that on to \(HostPlatform.current.fileAppName). Try again.")
    }
    public static let accounts = AppProblem("Seafile couldn't read its list of accounts. Quit Seafile and open it again.")
    public static let keychain = AppProblem("Seafile couldn't set up its keychain item. Quit Seafile and open it again.")
    public static var signOut: AppProblem {
        let p = HostPlatform.current
        return AppProblem("Signed out on \(p.devicePhrase), but the server couldn't be reached to end \(p.devicePhrase)'s sign-in.")
    }
    public static func importFailed(_ reason: String) -> AppProblem { AppProblem("The import couldn't start: \(reason).") }
    /// macOS/iOS couldn't list the File Provider domains, so they were neither checked nor updated (finding 246b).
    public static var domainsUnlisted: AppProblem {
        let p = HostPlatform.current
        return p == .iOS
            ? AppProblem("iOS couldn't list Seafile's locations in Files, so they weren't checked. Close Seafile and open it again; if this stays, restart this device.")
            : AppProblem("macOS couldn't list Seafile's locations in Finder, so they weren't checked. Quit Seafile and open it again; if this stays, restart the Mac.")
    }
}

// MARK: reaching the server (finding 137)

/// Whether the server has been answering the app's watcher. The extension writes the status file only
/// while the system runs it, so with the server down the menu kept saying "Up to date" (finding 137).
/// The server counts as unreachable once it has failed to answer for `offlineAfter`, counting from the
/// first failed request, or from the start of a request still waiting for an answer.
public struct Reachability: Sendable, Equatable {
    public static let offlineAfter: TimeInterval = 30
    public private(set) var lastSuccess: Date?
    public private(set) var failingSince: Date?
    public private(set) var inFlightSince: Date?

    public init() {}

    public mutating func started(at now: Date = Date()) { inFlightSince = now }
    public mutating func succeeded(at now: Date = Date()) { lastSuccess = now; failingSince = nil; inFlightSince = nil }
    /// Only failures that mean "no answer" count (no connection, timeout): an answer with an error is an
    /// answer.
    public mutating func failed(_ error: any Error, at now: Date = Date()) {
        let started = inFlightSince ?? now
        inFlightSince = nil
        guard Self.isNoAnswer(error) else { failingSince = nil; return }
        if failingSince == nil { failingSince = started }
    }

    public func isUnreachable(now: Date = Date()) -> Bool {
        guard let since = failingSince ?? inFlightSince else { return false }
        return now.timeIntervalSince(since) >= Self.offlineAfter
    }

    public static func isNoAnswer(_ error: any Error) -> Bool {
        switch error {
        case let e as SeafileError:
            switch e { case .transport, .unreachable, .hostNotFound, .connectionRefused, .localNetworkDenied: return true; default: return false }
        case is CancellationError: return false
        default: return (error as NSError).domain == NSURLErrorDomain
        }
    }
}

/// The former global marker was set even on failure. Only an account-specific
/// checkpoint proves that its reimport or subsequent signal succeeded.
public struct RootCapabilityMigration {
    public enum Step { case reimport, signal }
    private static let version = 4
    private let accountID: String
    private let defaults: UserDefaults
    private var key: String { "SeafileRootCapabilitiesVersion.\(accountID)" }
    private var imported: String { "SeafileRootCapabilitiesImported.\(accountID)" }

    public init(_ accountID: String, defaults: UserDefaults = .standard) {
        self.accountID = accountID
        self.defaults = defaults
    }

    public var next: Step? {
        guard defaults.integer(forKey: key) < Self.version else { return nil }
        return defaults.integer(forKey: imported) < Self.version ? .reimport : .signal
    }

    public func completed(_ step: Step) {
        defaults.set(Self.version, forKey: step == .signal ? key : imported)
    }

    public func journalClear(_ status: StatusSnapshot?) -> Bool {
        guard let status, status.accountID == accountID,
              DomainFormat.unsynced(pendingUploads: status.pendingUploads, needsALook: status.needsALook) == 0 else { return false }
        return !status.needsALook.contains { $0.kind == .deleteHeld } &&
            (status.activeTransfers == 0 || Date().timeIntervalSince(status.updated) > UpdateGate.staleAfter)
    }

    public func canReimport(status: StatusSnapshot?, systemPending: Int?) -> Bool {
        systemPending == 0 && journalClear(status)
    }
}

/// Pending containers may represent descendants, not individual transfers.
public struct PendingSummary: Sendable {
    public private(set) var total = 0
    public private(set) var active = 0
    public init() {}
    public mutating func record(library: Bool, uploading: Bool?, blocked: Bool) {
        total += 1
        if uploading == true || (!blocked && !(library && uploading == false)) { active += 1 }
    }
}

extension StatusSnapshot {
    public static let pendingUnknown = "Can’t verify pending changes"
    public static let pendingReview = "Local changes pending — check library permissions"
    /// The status as shown: when the app's watcher can't reach the server, an "Up to date" or "Syncing"
    /// file from the extension is out of date (finding 137).
    /// `tokenRefused`: the app's watcher got a 401 for the account (finding 154): signed out now, whatever
    /// the extension last wrote.
    /// `systemPending`: items the system's pending set holds (not on the server yet; nil: unknown).
    /// Finding 203: the extension wrote the file only now and then, and exits a few seconds after its last
    /// request, so a "Syncing" with nothing waiting stayed on screen (73 minutes on the Mac); and "Up to
    /// date" ignored what the system had not handed us yet.
    public func shown(serverUnreachable: Bool, tokenRefused: Bool = false, signedInAt: Date? = nil,
                      systemPending: Int? = nil, paused: Bool = false, extensionOff: Bool = false,
                      writerAlive: Bool = true, held: Int = 0, now: Date = Date()) -> StatusSnapshot {
        // the extension is missing or off: nothing syncs, whatever its last status file said
        if extensionOff {
            var s = self; s.state = .error; s.message = ExtensionHealth.statusLine; s.downloads = nil; s.activeTransfers = 0
            return s
        }
        // signed in again since the extension last wrote "signed out": that state is over (finding 166:
        // the finish screen said "Signed out… Sign In…" for 15 s after a good sign-in)
        if let t = signedInAt, state == .signedOut, updated < t { var s = self; s.state = .syncing; return s }
        if tokenRefused { var s = self; s.state = .signedOut; return s }
        var s = self
        // the person paused in the menu: "Paused" at once, before the extension writes it, and over
        // "Can't reach the server" (nothing is meant to move); signed out still wins
        if paused, s.state != .signedOut { s.state = .paused; s.message = nil; s.downloads = nil; return s }
        let waiting = systemPending ?? 0
        // If the writer extension process died or the snapshot is stale, its in-flight transfers are gone.
        if !writerAlive || now.timeIntervalSince(s.updated) > Self.staleAfter {
            s.activeTransfers = 0
            s.downloads = nil
            if s.state == .syncing, s.pendingUploads == 0, waiting == 0 {
                s.state = .upToDate // written while something ran, and nothing is waiting now
            }
        }
        if s.state == .upToDate, waiting > 0 || s.pendingUploads > 0 { s.state = .syncing }
        if !serverUnreachable, s.state == .upToDate, systemPending == nil {
            s.state = .error
            s.message = Self.pendingUnknown
        }
        if !serverUnreachable, held > 0, s.state == .upToDate, s.pendingUploads == 0, s.activeTransfers == 0 {
            s.state = .error
            s.message = Self.pendingReview
        }
        // the count is what the system still holds when that is more than our journal has been handed
        // (finding 253, Mac VERIFY 137: 30 files copied read "Syncing 1 item")
        if s.state == .syncing { s.pendingUploads = max(s.pendingUploads, waiting) }
        guard serverUnreachable, s.state == .upToDate || s.state == .syncing || s.state == .paused else { return s }
        s.state = .offline
        return s
    }

    /// Whether the extension process that wrote a status snapshot is still alive.
    /// Returns `true` when `pid` is nil (older status files without a PID) so callers fall back to `staleAfter`.
    public static func isProcessAlive(_ pid: Int32?) -> Bool {
        guard let pid else { return true }
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// How old a "Syncing" with nothing waiting may be before it is taken as over.
    public static let staleAfter: TimeInterval = 180
}

extension KeptCopies {
    /// The kept-both row for the copy the person chose in Finder (finding 130): the copy is its own item,
    /// so it is matched by its library and path in the state database against the rows' copy paths.
    public static func match(_ looks: [NeedsALookItem], stateDB: String, copy id: ItemID?) -> NeedsALookItem? {
        let kept = looks.filter { $0.kind == .keptBoth && $0.copyPath != nil }
        guard let id, !kept.isEmpty, let db = try? SQLiteDB(path: stateDB, readOnly: true) else { return nil }
        func place(_ raw: String) -> (repo: String, path: String)? {
            guard let row = (try? db.query("SELECT repo,path FROM items WHERE id=?", [.text(raw)]))?.first,
                  let r = row[0].text, let p = row[1].text else { return nil }
            return (r, p)
        }
        guard let copy = place(id.raw) else { return nil }
        return kept.first { look in
            guard look.copyPath == copy.path else { return false }
            // the same library as the original, when the original is known
            return look.itemID.flatMap(place).map { $0.repo == copy.repo } ?? true
        }
    }
}

extension Wording {
    /// The menu's button: title case (finding 105); the sentence form stays for the status line.
    public static func needsALookButton(_ n: Int) -> String {
        "\(n) \(n == 1 ? "Item Needs" : "Items Need") a Look…"
    }
}

// MARK: Mac HIG part 2 and re-test of 50ac55b (findings 146, 157, 158)

/// Keys on "Seafile is ready" after an account was added (finding 146): Escape, Return and Enter all mean
/// Done there; nothing is left to cancel.
/// At "Seafile is ready", Escape, Return and Enter mean Done (finding 146): the keys reached nothing
/// there, because no control held focus.
public enum OnboardingKeys {
    public static let escape: UInt16 = 53, returnKey: UInt16 = 36, enter: UInt16 = 76
    public static func meansDone(keyCode: UInt16) -> Bool { [escape, returnKey, enter].contains(keyCode) }
    /// The setup window, as AppKit names SwiftUI's Window("Set Up Seafile", id: "onboarding"): its
    /// identifier starts with the scene id ("onboarding-AppWindow-1"), its title is the scene's.
    public static let windowTitle = "Set Up Seafile"
    public static func isOnboardingWindow(identifier: String?, title: String, sceneID: String = "onboarding") -> Bool {
        if let i = identifier, i == sceneID || i.hasPrefix(sceneID + "-") { return true }
        return title == windowTitle
    }
}

/// Whether the menu bar item can be seen (finding 157: with it hidden under System Settings › Menu Bar ›
/// Menu Bar Controls, a fresh launch showed nothing at all). macOS documents no signal for that switch;
/// what the app can see is whether it has a status bar window and whether that window is visible.
/// VERIFY-ON-MAC (handoff VERIFY 87): the app logs both, shown and hidden.
public enum MenuBarVisibility: String, Sendable, Equatable {
    case visible, hidden, unknown

    /// `statusWindows`: whether each of the app's status bar windows is visible; nil when the app's
    /// windows couldn't be read. No status window found at all is unknown too: the class name is
    /// private, and a wrong guess must not open Settings at every login.
    public static func judge(statusWindows: [Bool]?) -> MenuBarVisibility {
        guard let w = statusWindows, !w.isEmpty else { return .unknown }
        return w.contains(true) ? .visible : .hidden
    }

    /// Reopen with the item reading hidden starts the app again (finding 164), but never within a minute
    /// of starting: a person who keeps the item hidden gets Settings, not a loop of restarts.
    public static func relaunchesOnReopen(_ v: MenuBarVisibility, runningFor: TimeInterval) -> Bool {
        v == .hidden && runningFor >= 60
    }
    public static let settingsAtNextLaunchKey = "menuBar.settingsAtNextLaunch"

    /// Whether a window is the one a request opened (finding 165: it stayed behind Finder): a scene id
    /// starts its identifier ("import-AppWindow-1"); Settings' identifier names it.
    public static func isWindow(for request: String, identifier: String?, settingsID: String = "settings") -> Bool {
        guard let i = identifier else { return false }
        if request == settingsID { return i.localizedCaseInsensitiveContains("settings") }
        return i == request || i.hasPrefix(request + "-")
    }

    /// The app's own windows, by class name (private AppKit and SwiftUI classes, so matched loosely).
    public static func isStatusWindow(typeName: String) -> Bool { typeName.contains("NSStatusBarWindow") }

    /// Closing the app's last real window (Settings with ⌘W) hides the app, so focus goes back to the app
    /// the person was using instead of to the menu bar panel (finding 159d). `closing` and `remaining`
    /// are class names; the status item and the menu panel don't count as windows a person works in.
    public static func hidesAppAfterClosing(_ closing: String, remainingVisible: [String]) -> Bool {
        if isStatusWindow(typeName: closing) || isMenuPanel(typeName: closing) { return false }
        return remainingVisible.allSatisfy { isStatusWindow(typeName: $0) || isMenuPanel(typeName: $0) }
    }
    /// The menu bar extra's panel (finding 150: made key when it opens so the keyboard reaches it).
    public static func isMenuPanel(typeName: String) -> Bool {
        typeName.contains("MenuBarExtraWindow") || typeName.contains("MenuBarExtraPanel")
    }

    /// At launch, with accounts: a hidden item means the app would be invisible, so Settings opens, as a
    /// reopen does. Unknown leaves it: opening Settings at every login would be worse.
    public var opensSettingsAtLaunch: Bool { self == .hidden }
}

/// What VoiceOver reads for an account in the menu (finding 158): its buttons name the account, so 7
/// accounts don't give 14 identical "Open in Finder" buttons; name and status are one element.
public enum AccountSpeech {
    public static func openInFinder(_ name: String) -> String { openInFinder(name, platform: .current) }
    public static func openInFinder(_ name: String, platform: HostPlatform) -> String { "Open \(name) in \(platform.fileAppName)" }
    public static func openWebsite(_ name: String) -> String { "Open \(name) on the Website" }
    public static func summary(_ name: String, status: String) -> String { "\(name), \(status)" }
    public static func signOut(_ name: String) -> String { "Sign Out of \(name)" }
    public static func signIn(_ name: String) -> String { "Sign In to \(name)" }
    public static func remove(_ name: String) -> String { "Remove \(name)…" }
    public static func restoreDeleted(_ name: String) -> String { "Restore Deleted Files in \(name)" }
    public static func rescan(_ name: String) -> String { "Rescan \(name)" }
    /// A Needs a Look row's action names the file it acts on.
    public static func itemAction(_ title: String, file: String) -> String { "\(title): \(file)" }
}

/// An account row in Settings (finding 152): the tooltip adds what the row can't show, the user and the
/// full server address, instead of repeating the name.
public enum AccountRowText {
    public static func help(_ a: AccountConfig) -> String { "\(a.username) on \(a.primaryURL.absoluteString)" }
    public static func caption(_ a: AccountConfig) -> String { "\(a.username) · \(a.serverHost)" }
}

/// Bringing our windows to the front (finding 172). Since macOS 14 activation is cooperative: Apple's
/// documentation for `activate()` and `NSRunningApplication.activate(from:options:)` says a request
/// "doesn't guarantee app activation" and that the other app should yield first, which Finder doesn't
/// do for us. On the Mac, every activation after the menu panel closed was refused (active=false).
/// So: ask during the person's own click, before the panel closes (it rides their event); if the
/// first check still finds us inactive, show the Dock icon (the regular policy) while one of our
/// windows is open, and ask again; it goes when the last one closes. `activate(ignoringOtherApps:)`
/// is deprecated in macOS 27, so it isn't used.
public enum ActivationPlan {
    public enum Step: String, Sendable, Equatable {
        case done       // active, and our window is key
        case retry      // ask again at the next check
        case promote    // switch to the regular policy (Dock icon) and ask again
    }

    /// What to do at a check after asking. Promotion happens once, at the first check that finds the app
    /// inactive while it is still an accessory (menu bar only) app.
    public static func next(active: Bool, windowIsKey: Bool, regular: Bool) -> Step {
        if active && windowIsKey { return .done }
        if !active && !regular { return .promote }
        return .retry
    }

    /// The Dock icon goes with the last window a person works in (the status item and menu panel don't
    /// count): the same rule as hiding the app after closing (finding 159d).
    public static func demotesAfterClosing(_ closing: String, remainingVisible: [String], regular: Bool) -> Bool {
        regular && MenuBarVisibility.hidesAppAfterClosing(closing, remainingVisible: remainingVisible)
    }

    /// The log line for one check, so the Mac's log says which path ran.
    public static func logLine(_ request: String, path: String, active: Bool, key: String?, afterMS: Int) -> String {
        "activation \(request): path=\(path) active=\(active) key=\(key ?? "none") after \(afterMS) ms"
    }
}

