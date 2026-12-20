/// Accessibility identifiers for the app's windows and the Finder action sheet.
///
/// UI tests and automation (XCUITest, Peekaboo, AppleScript's UI scripting) find controls by these
/// identifiers instead of by visible titles, which change with wording, plurals, localization and state.
/// They are never shown to the person and never read back by the app. One place holds them all so tests
/// and scripts can use the same names.
///
/// Scheme: `seafile.<surface>.<control>`, with `.account.<accountID>` (the File Provider domain identifier)
/// or another stable key inserted where a control repeats. A key is used verbatim; it is never a name the
/// person typed, so it does not change when they rename an account or a library.
public enum A11yID {
    static let root = "seafile"

    // MARK: menu bar window

    public enum Menu {
        static let prefix = "\(root).menu"
        public static let window = "\(prefix).window"
        public static let setUp = "\(prefix).setUp"
        public static let addAccount = "\(prefix).addAccount"
        public static let needsALook = "\(prefix).needsALook"
        public static let importFolder = "\(prefix).importFolder"
        public static let syncNow = "\(prefix).syncNow"
        /// Pause Syncing / Resume Syncing in the footer (SyncPause).
        public static let pause = "\(prefix).pause"
        public static let diagnostics = "\(prefix).diagnostics"
        public static let settings = "\(prefix).settings"
        public static let quit = "\(prefix).quit"
        /// The footer's "⋯" menu: Import Folder…, Add Account…, Open Website, Quit Seafile.
        public static let more = "\(prefix).more"
        public static let lastError = "\(prefix).lastError"
        public static let lastErrorAction = "\(prefix).lastError.action"
        public static let lastErrorClose = "\(prefix).lastError.close"
        /// Free Up Space: its progress line while it runs, then its result row (not a problem).
        public static let freeingSpace = "\(prefix).freeingSpace"
        public static let spaceResult = "\(prefix).spaceResult"
        public static let spaceResultClose = "\(prefix).spaceResult.close"
        /// The header, a button to the Needs a Look list while something needs a look.
        public static let header = "\(prefix).header"
        /// The menu bar item itself (its glyph, label and tooltip; findings 102, 103).
        public static let statusItem = "\(prefix).statusItem"

        public static func account(_ accountID: String) -> String { "\(prefix).account.\(accountID)" }
        public static func accountName(_ accountID: String) -> String { "\(account(accountID)).name" }
        public static func accountFinder(_ accountID: String) -> String { "\(account(accountID)).finder" }
        public static func accountBrowser(_ accountID: String) -> String { "\(account(accountID)).browser" }
        /// Free Up Space for the account, in the footer's "⋯" menu.
        public static func freeUpSpace(_ accountID: String) -> String { "\(account(accountID)).freeUpSpace" }
        public static func accountStatus(_ accountID: String) -> String { "\(account(accountID)).status" }
        /// `step` is the notice's OnboardingStep, so "the sign-in notice" has the same identifier every time.
        public static func accountNotice(_ accountID: String, step: String) -> String { "\(account(accountID)).notice.\(step)" }
        public static func accountNoticeButton(_ accountID: String, step: String) -> String { "\(accountNotice(accountID, step: step)).button" }

        public static func importJob(_ jobID: String) -> String { "\(prefix).import.\(jobID)" }
        public static func importJobRemove(_ jobID: String) -> String { "\(importJob(jobID)).remove" }
        public static func importJobProgress(_ jobID: String) -> String { "\(importJob(jobID)).progress" }
        public static func importJobStop(_ jobID: String) -> String { "\(importJob(jobID)).stop" }
        public static func importJobRetry(_ jobID: String) -> String { "\(importJob(jobID)).retry" }
        public static func importJobShow(_ jobID: String) -> String { "\(importJob(jobID)).show" }
    }

    // MARK: Settings window

    public enum Settings {
        static let prefix = "\(root).settings"
        public static let startAtLogin = "\(prefix).startAtLogin"
        public static let noAccounts = "\(prefix).noAccounts"
        public static let addAccount = "\(prefix).addAccount"
        public static let general = "\(prefix).general"
        public static let accounts = "\(prefix).accounts"
        public static let accountList = "\(prefix).accountList"
        public static let removeSelected = "\(prefix).removeSelected"
        public static let diagnostics = "\(prefix).diagnostics"
        public static let removedFolderShow = "\(prefix).removedFolder.show"

        public static func account(_ accountID: String) -> String { "\(prefix).account.\(accountID)" }
        public static func alternateProblem(_ accountID: String) -> String { "\(account(accountID)).alternate.problem" }
        public static func librariesState(_ accountID: String) -> String { "\(account(accountID)).libraries.state" }
        public static func librariesRetry(_ accountID: String) -> String { "\(account(accountID)).libraries.retry" }
        public static func server(_ accountID: String) -> String { "\(account(accountID)).server" }
        public static func alternate(_ accountID: String) -> String { "\(account(accountID)).alternate" }
        public static func alternateSave(_ accountID: String) -> String { "\(account(accountID)).alternate.save" }
        public static func library(_ accountID: String, repoID: String) -> String { "\(account(accountID)).library.\(repoID)" }
        public static func allowChanges(_ accountID: String, repoID: String) -> String { "\(account(accountID)).allowChanges.\(repoID)" }
        public static func signOut(_ accountID: String) -> String { "\(account(accountID)).signOut" }
        /// Shown instead of Sign out while the account is signed out (finding 91); opens the pre-filled sign-in.
        public static func signIn(_ accountID: String) -> String { "\(account(accountID)).signIn" }
        public static func remove(_ accountID: String) -> String { "\(account(accountID)).remove" }
        /// Restore Deleted Files is in Settings, so its id is too (finding 145: it had the menu's).
        public static func restoreDeleted(_ accountID: String) -> String { "\(account(accountID)).restoreDeleted" }
        public static func newLibrary(_ account: String) -> String { "\(prefix).newLibrary.\(account)" }
        /// A row of the Accounts list (finding 144).
        public static func accountRow(_ accountID: String) -> String { "\(accounts).row.\(accountID)" }
        public static func removeConfirm(_ accountID: String) -> String { "\(account(accountID)).remove.confirm" }
        public static func removeCancel(_ accountID: String) -> String { "\(account(accountID)).remove.cancel" }
    }

    // MARK: Set up Seafile (onboarding) window

    public enum Onboarding {
        static let prefix = "\(root).onboarding"
        public static let server = "\(prefix).server"
        public static let alternate = "\(prefix).alternate"
        public static let allowHTTP = "\(prefix).allowHTTP"
        public static let allowHTTPAlternate = "\(prefix).allowHTTPAlternate"
        public static let checkServer = "\(prefix).checkServer"
        public static let serverSummary = "\(prefix).serverSummary"
        public static let name = "\(prefix).name"
        public static let deviceName = "\(prefix).deviceName"
        public static let username = "\(prefix).username"
        public static let password = "\(prefix).password"
        public static let signIn = "\(prefix).signIn"
        public static let signInSSO = "\(prefix).signInSSO"
        public static let startAtLogin = "\(prefix).startAtLogin"
        public static let ready = "\(prefix).ready"
        public static let done = "\(prefix).done"
        public static let busy = "\(prefix).busy"
        public static let problem = "\(prefix).problem"
        public static let cancel = "\(prefix).cancel"
        public static let options = "\(prefix).options"
        public static let openInFinder = "\(prefix).openInFinder"
        public static let deletedFilesNote = "\(prefix).deletedFilesNote"
        /// The "Connect Anyway" confirmation for plain http (finding 112).
        public static let connectAnyway = "\(prefix).connectAnyway"
        /// The "Sign in again to <name>" heading when signing in again to a stored account (finding 90).
        public static func signInAgain(_ accountID: String) -> String { "\(prefix).signInAgain.\(accountID)" }
        /// Add account found this server and user signed out: the button that switches to signing in again (finding 99).
        public static let signInAgainOffer = "\(prefix).signInAgainOffer"
        public static func notice(step: String) -> String { "\(prefix).notice.\(step)" }
        public static func noticeButton(step: String) -> String { "\(notice(step: step)).button" }
    }

    // MARK: Needs a look window

    public enum NeedsALook {
        static let prefix = "\(root).needsALook"
        public static let empty = "\(prefix).empty"
        public static func itemDetail(_ itemID: String) -> String { "\(item(itemID)).detail" }
        public static let confirmDontUpload = "\(prefix).confirm.dontUpload"
        public static func item(_ itemID: String) -> String { "\(prefix).item.\(itemID)" }
        public static func itemHeadline(_ itemID: String) -> String { "\(item(itemID)).headline" }
        public static func itemLocation(_ itemID: String) -> String { "\(item(itemID)).location" }
        /// `action` is NeedsALookItem.Action's raw value: openInBrowser, revealInFinder, retry, dismiss, signIn.
        public static func itemAction(_ itemID: String, action: String) -> String { "\(item(itemID)).\(action)" }
    }

    // MARK: Import window

    public enum Import {
        static let prefix = "\(root).import"
        public static let account = "\(prefix).account"
        public static let library = "\(prefix).library"
        public static let destination = "\(prefix).destination"
        public static let tip = "\(prefix).tip"
        public static let cancel = "\(prefix).cancel"
        public static let start = "\(prefix).start"
    }

    // MARK: Diagnostics window

    public enum Diagnostics {
        static let prefix = "\(root).diagnostics"
        public static let report = "\(prefix).report"
        public static let copyReport = "\(prefix).copyReport"
        public static let saveReport = "\(prefix).saveReport"
        public static let syncNow = "\(prefix).syncNow"
        public static let account = "\(prefix).account"
        public static let rescan = "\(prefix).rescan"
    }

    // MARK: Finder action sheet (FileProviderUI)

    public enum Action {
        static let prefix = "\(root).action"
        public static let title = "\(prefix).title"
        public static let message = "\(prefix).message"
        public static let close = "\(prefix).close"
        public static let signIn = "\(prefix).signIn"
    }
}
