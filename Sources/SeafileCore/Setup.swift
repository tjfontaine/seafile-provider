import Foundation

// What the app tells the person while setting up, and on every launch (review findings 73, 76). The app
// gathers the facts (sign-in result, the domain's userEnabled, the login item's status, whether the
// extension has written a status file); the decisions and the words are here, tested on Linux.

/// The login item (`SMAppService.mainApp.status`), platform-neutral.
public enum LoginItemState: String, Sendable, Equatable {
    case enabled, notRegistered, requiresApproval, notFound
}

/// The steps of setting up an account, in order. Each one that can fail has its own message.
public enum OnboardingStep: String, Sendable, Equatable, CaseIterable {
    case signIn, keychain, saveAccount, addDomain, enableInSettings, loginItem, firstListing
}

/// A failed step: what to tell the person, and what they can do about it.
public struct OnboardingFailure: Error, Sendable, Equatable, CustomStringConvertible {
    public let step: OnboardingStep
    public let detail: String
    public init(_ step: OnboardingStep, _ error: any Error) { self.step = step; detail = Redact.error(error) }
    public init(_ step: OnboardingStep, detail: String) { self.step = step; self.detail = detail }
    public var description: String { Setup.message(step, detail: detail) }
}

public enum SetupAction: Sendable, Equatable {
    case openFileProviderSettings  // System Settings › General › Login Items & Extensions › File Providers
    case openLoginItemsSettings
    case signIn
    case addDomainAgain
}

/// Something the person should know or do, shown in the menu and in onboarding.
public struct SetupNotice: Sendable, Equatable {
    public let step: OnboardingStep
    public let message: String
    public let action: SetupAction?
    public let button: String?
}

public enum Setup {
    /// Opens the File Providers list in System Settings (where a new domain must be turned on).
    public static let fileProviderSettingsURL = "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.fileprovider-nonui"
    /// How long after the domain is on the app waits for the extension's first status before saying so.
    public static let firstListingGrace: TimeInterval = 60

    public static func message(_ step: OnboardingStep, detail: String) -> String {
        let why = detail.isEmpty ? "" : " (\(detail))"
        switch step {
        case .signIn: return "Sign-in failed\(why). Check the address, your username and password, and try again."
        case .keychain: return "Signed in, but this Mac's keychain could not store what Seafile needs\(why). Nothing was added; try again, or restart the Mac if it keeps failing."
        case .saveAccount: return "Signed in, but the account could not be saved\(why). Nothing was added to Finder; try again."
        case .addDomain: return "Signed in, but Seafile could not be added to Finder\(why). Choose Try again; if it keeps failing, check that the app is in Applications."
        case .enableInSettings: return "Turn on Seafile in System Settings: Login Items & Extensions › File Providers. Finder shows your files once it is on."
        case .loginItem: return "Seafile could not start at login\(why). It will not notice server changes until you open it. You can allow it in System Settings › Login Items."
        case .firstListing: return "Seafile is on but has not listed your files yet\(why). Open it in Finder to start it; if nothing appears, check Diagnostics."
        }
    }

    /// The facts the app has about one account right now.
    public struct Facts: Sendable, Equatable {
        public var signedIn: Bool
        /// nil: the domain list could not be read.
        public var domainRegistered: Bool?
        /// The registered domain's `userEnabled`; nil when unknown (not registered, or unreadable).
        public var userEnabled: Bool?
        /// Whether the extension has written its status file for this account.
        public var extensionReported: Bool
        /// Seconds since the domain was seen enabled (nil: not yet).
        public var enabledFor: TimeInterval?
        public init(signedIn: Bool, domainRegistered: Bool?, userEnabled: Bool?, extensionReported: Bool, enabledFor: TimeInterval?) {
            self.signedIn = signedIn; self.domainRegistered = domainRegistered; self.userEnabled = userEnabled
            self.extensionReported = extensionReported; self.enabledFor = enabledFor
        }
    }

    /// What to show for one account, most important first (empty: all well).
    public static func notices(_ f: Facts, startAtLogin: Bool, loginItem: LoginItemState) -> [SetupNotice] {
        var out: [SetupNotice] = []
        if !f.signedIn {
            out.append(SetupNotice(step: .signIn, message: "Signed out. Sign in again to keep your files in sync.", action: .signIn, button: "Sign in…"))
        }
        if f.domainRegistered == false {
            out.append(SetupNotice(step: .addDomain, message: message(.addDomain, detail: "not registered"), action: .addDomainAgain, button: "Try again"))
        } else if f.userEnabled == false {
            out.append(SetupNotice(step: .enableInSettings, message: message(.enableInSettings, detail: ""), action: .openFileProviderSettings, button: "Open System Settings"))
        } else if f.userEnabled == true, !f.extensionReported, let t = f.enabledFor, t >= firstListingGrace {
            out.append(SetupNotice(step: .firstListing, message: message(.firstListing, detail: ""), action: nil, button: nil))
        }
        if startAtLogin, loginItem == .requiresApproval {
            out.append(SetupNotice(step: .loginItem, message: message(.loginItem, detail: "needs your approval"), action: .openLoginItemsSettings, button: "Open Login Items"))
        }
        return out
    }
}

// MARK: File Provider containers (review findings 74, 75)

/// What the extension answers for a container the system asks to enumerate.
public enum ContainerAnswer: Sendable, Equatable {
    case items(ItemID)
    /// The trash: always empty. We do not sync a trash (deletes go to the library's own trash on the
    /// server, which Seafile keeps for its retention period; no item offers "move to trash"), and the
    /// domain says so (`supportsSyncingTrash = false`). Answering with an empty list rather than an
    /// error keeps a domain registered before that setting from retrying the trash forever.
    case emptyTrash
}

public enum ProviderContainers {
    /// `NSFileProviderDomain.supportsSyncingTrash`: no. It is on by default (the domain dump showed
    /// "syncTrash" without our asking), and then the system enumerates the trash container (finding 75).
    public static let syncsTrash = false

    public static func answer(for id: ItemID) -> ContainerAnswer { id == .trash ? .emptyTrash : .items(id) }
}

// MARK: error names for logs (review finding 74)

extension Redact {
    /// An error's domain, code and our own case name, with nothing from its payload (no URL, path, name or
    /// token): safe to log as public. "SeafileError.server(503)", "EngineError.noSuchItem",
    /// "NSFileProviderErrorDomain -1005", "NSURLErrorDomain -1009 < NSPOSIXErrorDomain 61".
    public static func code(_ e: any Error) -> String {
        switch e {
        case let s as SeafileError:
            if case .server(let status, _) = s { return "SeafileError.server(\(status))" }
            return "SeafileError." + caseName(s)
        case let x as EngineError: return "EngineError." + caseName(x)
        case let x as ExecutorError: return "ExecutorError." + caseName(x)
        case is CancellationError: return "CancellationError"
        default:
            let ns = e as NSError
            var s = "\(ns.domain) \(ns.code)"
            if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError { s += " < " + code(u) }
            return s
        }
    }

    static func caseName(_ v: Any) -> String {
        let m = Mirror(reflecting: v)
        if m.displayStyle == .enum, let label = m.children.first?.label { return label }
        let s = String(describing: v)
        return s.firstIndex(of: "(").map { String(s[..<$0]) } ?? s
    }
}

extension ProviderErrorKind {
    /// The kind's name without its payload (safe to log as public).
    public var name: String { Redact.caseName(self) }
}
