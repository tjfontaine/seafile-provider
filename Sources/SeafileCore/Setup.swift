import Foundation

// What the app tells the person while setting up, and on every launch (review findings 73, 76). The app
// gathers the facts (sign-in result, the domain's userEnabled, the login item's status, whether the
// extension has written a status file); the decisions and the words are here, tested on Linux.

/// The Apple platform the app is running on, used to keep user-facing copy accurate and testable on Linux.
public enum HostPlatform: String, Sendable, Equatable {
    case macOS, iOS

    public static var current: HostPlatform {
        #if os(iOS)
        return .iOS
        #else
        return .macOS
        #endif
    }

    public var fileAppName: String { self == .iOS ? "Files" : "Finder" }
    public var devicePhrase: String { self == .iOS ? "this device" : "this Mac" }
    public var osName: String { self == .iOS ? "iOS" : "macOS" }
}

/// The login item (`SMAppService.mainApp.status`), platform-neutral.
public enum LoginItemState: String, Sendable, Equatable {
    case enabled, notRegistered, requiresApproval, notFound
}

/// The steps of setting up an account, in order. Each one that can fail has its own message.
public enum OnboardingStep: String, Sendable, Equatable, CaseIterable {
    case signIn, keychain, saveAccount, addDomain, enableInSettings, loginItem, firstListing, extensionOff
}

/// A failed step: what to tell the person, and what they can do about it.
public struct OnboardingFailure: Error, Sendable, Equatable, CustomStringConvertible {
    public let step: OnboardingStep
    /// The technical detail, for the log and Diagnostics; never shown in the sentence (finding 114).
    public let detail: String
    /// Why signing in failed, so the sentence can say it (finding 114).
    public let cause: SignInProblem.Cause?
    public init(_ step: OnboardingStep, _ error: any Error) {
        self.step = step; detail = Redact.error(error); cause = step == .signIn ? SignInProblem.cause(error) : nil
        plainDetail = false
    }
    /// `detail` here is already a plain sentence (e.g. Setup.addDomainDetail) and is shown.
    public init(_ step: OnboardingStep, detail: String) { self.step = step; self.detail = detail; cause = nil; plainDetail = true }
    let plainDetail: Bool
    public var description: String { Setup.message(step, detail: plainDetail ? detail : "") }
}

public enum SetupAction: Sendable, Equatable {
    case openFileProviderSettings  // System Settings › General › Login Items & Extensions › File Providers
    case openLoginItemsSettings
    case signIn
    case addDomainAgain
    /// Shows a folder in Finder (finding 184: files macOS kept during an upgrade).
    case reveal(URL)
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

    public static func message(_ step: OnboardingStep, detail: String, platform: HostPlatform = .current) -> String {
        // raw error text goes to the log, not into the sentence (findings 107, 114)
        let why = detail.isEmpty ? "" : " (\(detail))"
        switch platform {
        case .macOS:
            switch step {
            case .signIn: return "Sign-in failed\(why). Check the address, your username and password, and try again."
            case .keychain: return "Signed in, but this Mac's keychain could not store what Seafile needs\(why). Nothing was added; try again, or restart the Mac if it keeps failing."
            case .saveAccount: return "Signed in, but the account could not be saved\(why). Nothing was added to Finder; try again."
            case .addDomain: return "Signed in, but Seafile could not be added to Finder\(why). Choose Try Again. If it keeps failing, check that the app is in Applications."
            case .enableInSettings: return "Turn on Seafile in System Settings › General › Login Items & Extensions › File Providers. Your files appear in Finder once it's on."
            case .loginItem: return "Seafile couldn't add itself to Login Items\(why). Open Login Items Settings to allow it; until then it notices changes only while it's open."
            case .firstListing: return "Seafile is on but has not listed your files yet\(why). Open it in Finder to start it; if nothing appears, check Diagnostics."
            case .extensionOff: return ExtensionHealth.message
            }
        case .iOS:
            switch step {
            case .signIn: return "Sign-in failed\(why). Check the address, your username and password, and try again."
            case .keychain: return "Signed in, but this device's keychain could not store what Seafile needs\(why). Nothing was added; try again, or restart the device if it keeps failing."
            case .saveAccount: return "Signed in, but the account could not be saved\(why). Nothing was added to Files; try again."
            case .addDomain: return "Signed in, but Seafile could not be added to Files\(why). Choose Try Again."
            case .enableInSettings: return "Turn on Seafile in the Files app (Browse › ⋯ › Edit). Your files appear in Files once it's on."
            case .loginItem: return ""
            case .firstListing: return "Seafile is on but has not listed your files yet\(why). Open it in Files to start it; if nothing appears, check Diagnostics."
            case .extensionOff: return ExtensionHealth.message
            }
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
        /// The system answered for the domain that its extension isn't there (ExtensionHealth.isOff).
        public var extensionOff: Bool
        public init(signedIn: Bool, domainRegistered: Bool?, userEnabled: Bool?, extensionReported: Bool, enabledFor: TimeInterval?,
                    extensionOff: Bool = false) {
            self.signedIn = signedIn; self.domainRegistered = domainRegistered; self.userEnabled = userEnabled
            self.extensionReported = extensionReported; self.enabledFor = enabledFor; self.extensionOff = extensionOff
        }

        /// Nothing syncs for this account: its extension is missing or turned off.
        public var notSyncing: Bool { extensionOff || userEnabled == false }
    }

    /// What to show for one account, most important first (empty: all well).
    public static func notices(_ f: Facts, startAtLogin: Bool, loginItem: LoginItemState, platform: HostPlatform = .current) -> [SetupNotice] {
        var out: [SetupNotice] = []
        if !f.signedIn {
            out.append(SetupNotice(step: .signIn, message: "Signed out. Sign in again to keep your files in sync.", action: .signIn, button: "Sign In…"))
        }
        if f.extensionOff, f.domainRegistered != false {
            // one line for the account, whatever else fails because of it (Mac check: 24 libraries each
            // said "macOS didn't say why (NSFileProviderErrorDomain -2001 < -2014)")
            if platform == .iOS {
                out.append(SetupNotice(step: .extensionOff, message: message(.extensionOff, detail: "", platform: platform), action: nil, button: nil))
            } else {
                out.append(SetupNotice(step: .extensionOff, message: message(.extensionOff, detail: "", platform: platform), action: .openFileProviderSettings, button: "Open System Settings"))
            }
        } else if f.domainRegistered == false {
            out.append(SetupNotice(step: .addDomain, message: message(.addDomain, detail: "not registered", platform: platform), action: .addDomainAgain, button: "Try Again"))
        } else if f.userEnabled == false {
            if platform == .iOS {
                out.append(SetupNotice(step: .enableInSettings, message: message(.enableInSettings, detail: "", platform: platform), action: nil, button: nil))
            } else {
                out.append(SetupNotice(step: .enableInSettings, message: message(.enableInSettings, detail: "", platform: platform), action: .openFileProviderSettings, button: "Open System Settings"))
            }
        } else if f.userEnabled == true, !f.extensionReported, let t = f.enabledFor, t >= firstListingGrace {
            out.append(SetupNotice(step: .firstListing, message: message(.firstListing, detail: "", platform: platform), action: nil, button: nil))
        }
        if platform == .macOS, startAtLogin, loginItem == .requiresApproval {
            out.append(SetupNotice(step: .loginItem, message: message(.loginItem, detail: "needs your approval", platform: platform), action: .openLoginItemsSettings, button: "Open Login Items Settings"))
        }
        return out
    }
}

// MARK: File Provider containers (review findings 74, 75)

/// What the extension answers for a container the system asks to enumerate.
public enum ContainerAnswer: Sendable, Equatable {
    /// The container's children. For the trash: the items in Finder's Trash (finding 151; before that,
    /// findings 74 and 75 answered an always-empty trash).
    case items(ItemID)
}

public enum ProviderContainers {
    /// `NSFileProviderDomain.supportsSyncingTrash`: yes since finding 151. Move to Trash deletes into the
    /// library trash on the server (no "deleted immediately" dialog). Finder's Trash window doesn't list
    /// those items on the Mac (finding 167); Restore Deleted Files in Settings is the way back. The trash
    /// enumerator and Put Back stay, for when the system does ask.
    public static let syncsTrash = true

    public static func answer(for id: ItemID) -> ContainerAnswer { .items(id) }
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
        case let x as EngineError:
            // a notAllowed's reason as a fixed tag, never its text (which may hold a name): the Mac's
            // "notAllowed <private>" could not be told apart (269c)
            if case .notAllowed(let why) = x { return "EngineError.notAllowed(\(EngineError.reasonTag(why)))" }
            return "EngineError." + caseName(x)
        case let x as ExecutorError: return "ExecutorError." + caseName(x)
        // which step and why, not "OnboardingFailure 1" (P1 2026-12-19)
        case let f as OnboardingFailure: return "OnboardingFailure.\(f.step.rawValue)" + (f.cause.map { "(\($0.rawValue))" } ?? "")
        case is CancellationError: return "CancellationError"
        default:
            let ns = e as NSError
            var s = "\(ns.domain) \(ns.code)"
            if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError { s += " < " + code(u) }
            // macOS 11.3: NSMultipleUnderlyingErrorsKey (Free Up Space's bare "NSCocoaErrorDomain 256")
            if let many = ns.userInfo["NSMultipleUnderlyingErrorsKey"] as? [NSError], !many.isEmpty {
                s += " < [" + many.map { code($0) }.joined(separator: ", ") + "]"
            }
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

/// Whether the account's File Provider extension can run (a Mac check: after an install it wasn't
/// registered, and turned off in System Settings it isn't either; every call then failed with
/// NSFileProviderErrorDomain -2001 < -2014 while the menu said "Up to date"). The app looks at launch,
/// every 30 s and when Free Up Space fails that way; the sandboxed app can't run pluginkit.
public enum ExtensionHealth {
    /// NSFileProviderError providerNotFound (-2001); -2014, which came under it on a trial Mac
    /// (applicationExtensionNotFound in the macOS headers as we read them; not documented by number).
    public static let offCodes: Set<Int> = [-2001, -2014]
    public static let message = "Seafile's Finder extension isn't running. Turn it on in System Settings › General › Login Items & Extensions › File Providers, or reinstall Seafile."
    /// The account's line in the menu, instead of "Up to date".
    public static let statusLine = "Not syncing: Finder extension is off"

    /// The menu's header while any account's extension is off (it wins over "N items need a look": the
    /// rows can't be acted on while nothing runs). nil when none is.
    public static func header(off: Int, accounts: Int) -> String? {
        guard off > 0 else { return nil }
        return off == accounts ? statusLine : "\(Wording.count(off, "account")) not syncing: Finder extension is off"
    }

    /// The error, or one under it, says the extension isn't there.
    public static func isOff(_ error: any Error) -> Bool {
        var e: NSError? = error as NSError
        var depth = 0
        while let n = e, depth < 8 {
            if n.domain == "NSFileProviderErrorDomain", offCodes.contains(n.code) { return true }
            e = n.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}
