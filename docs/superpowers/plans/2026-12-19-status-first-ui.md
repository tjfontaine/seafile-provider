# Status-first UI Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Rebuild the menu panel as a status-first panel, and carry the same visual language (status and kind
icons, compact rows, extra actions in a menu) to Needs a Look and Settings. Add previews that open each window
in its interesting states.

**Architecture:** All state-to-presentation decisions live in one tested place, `StatusPresentation` in
ProviderShared. It turns state into SF Symbol names, tints, short labels and the header line, as plain Swift
with no SwiftUI. The SwiftUI views in `Apple/App` only lay out what it returns. Views whose interesting state
is private `@State` get an initializer parameter that only seeds that state, so previews can open them there.

**Tech Stack:** Swift 6, SwiftUI on macOS 26, Swift Testing (`ProviderSharedTests`, `SeafileCoreTests`),
xcodegen, the Xcode MCP `RenderPreview` tool.

**Spec:** `docs/superpowers/specs/2026-12-19-status-first-ui-design.md`. Read it before starting a task.

## Global Constraints

- macOS 26 minimum. Only SF Symbols and SwiftUI APIs available on macOS 26.
- Every SwiftUI API newly used in `Apple/App` gets a signature stub in `Apple/Stubs/SwiftUI.swift` in the
  same task. The Linux type-check of `Apple/App` must still compile.
- Every existing accessibility identifier stays on the visible control that performs its action.
  `AccessibilityIDTests.all` stays unique. New identifier: `A11yID.Menu.more` = `"seafile.menu.more"`.
- Icons never carry state alone: each status icon sits beside words, and each state has a distinct symbol
  shape.
- Every icon-only button has the old visible text as both its `.accessibilityLabel` and its `.help`.
- ⌘, ⌘Q ⌘R ⌘I ⌘N keep working from the panel.
- Names wrap and never truncate in the menu panel (finding 136). `.secondaryText()` stays the secondary
  style, because it switches to primary under Increase Contrast.
- VoiceOver strings come from `AccountSpeech`, unchanged.
- SeafileCore wording isn't changed. Short forms live in `StatusPresentation` (ProviderShared). The only
  SeafileCore change allowed is the public `ServerSummary` init in Task 5, and the integrator is told about
  it.
- Short status keeps the verb "Syncing", with the count `max(activeTransfers, pendingUploads)`.
- No change to what any action does.
- Each task: render the previews it touches with Xcode MCP `RenderPreview` (workspace
  `Apple/SeafileProvider.xcodeproj`) and look at each snapshot. Run `cd Apple && xcodegen generate &&
  xcodebuild -project SeafileProvider.xcodeproj -scheme SeafileProvider -allowProvisioningUpdates test`
  (expect `** TEST SUCCEEDED **`). Run `swift test` at the repo root (all pass). Commit on `mac/bringup`.

## Review Focus

1. An account that is signed out *and* has no status file yet: its row says "Signed out" once and offers
   Sign In…, never "Starting…". (Task 1 test `shortLine_signedOutWins`.)
2. A syncing account whose counts are both 0: "Syncing", never "Syncing 0 items". The header follows the
   same rule. (Task 1 tests `shortLine_syncingZero`, `headerDetail_syncingZero`.)
3. Everything up to date but `lastSync` nil on every account: the header has no second line, never
   "Last synced never". (Task 1 test `headerDetail_upToDateNeverSynced`.)
4. A Needs a Look item with exactly one action shows that button and no empty "⋯" menu. (Task 3 preview
   "Row – one action" plus the rule in Step 3.)
5. A wrapped two-line account name keeps the folder button at the trailing edge, visible and reachable.
   (Task 2 preview "Menu – long names, errors", checked by eye.)

---

### Task 1: StatusPresentation, the tested mapping from state to icon and words

**Files:**
- Create: `Apple/Shared/StatusPresentation.swift`
- Test: `Apple/Tests/ProviderSharedTests/StatusPresentationTests.swift`

**Interfaces:**
- Produces (all `public`, in ProviderShared):
  - `enum StatusTint: String, Sendable { case ok, active, attention, quiet }`
  - `extension MenuBarState { var panelSymbol: String; var tint: StatusTint }`
  - `enum StatusPresentation` with:
    - `static func accountState(_ s: StatusSnapshot?, signedOut: Bool) -> MenuBarState`
    - `static func shortLine(_ s: StatusSnapshot?, signedOut: Bool) -> String`
    - `static func headerDetail(_ statuses: [StatusSnapshot], now: Date = Date()) -> String?`
    - `static func notice(_ step: OnboardingStep) -> (symbol: String, label: String)`
    - `static func kindSymbol(_ k: NeedsALookItem.Kind) -> String`
    - `static func librarySymbol(_ l: Library) -> String`
    - `static func libraryKind(_ l: Library) -> String`
    - `static var allSymbols: [String]`

- [ ] **Step 1: Write the failing tests** in `StatusPresentationTests.swift` (`@Suite struct
  StatusPresentationTests`, `@testable import ProviderShared`, `import SeafileCore`). Use
  `StatusSnapshot(accountID: "a", state: …)`.
  ```swift
  @Test func panelSymbol_followsBadgeAndUpToDateIsACheck() {
      #expect(MenuBarState.upToDate.panelSymbol == "checkmark.circle.fill")
      for s in MenuBarState.allCases where s != .upToDate { #expect(s.panelSymbol == s.badgeSymbol) }
      #expect(Set(MenuBarState.allCases.map(\.panelSymbol)).count == MenuBarState.allCases.count)
  }
  @Test func tints() {
      #expect(MenuBarState.upToDate.tint == .ok); #expect(MenuBarState.syncing.tint == .active)
      for s in [MenuBarState.needsALook, .cantSync, .signedOut] { #expect(s.tint == .attention) }
      for s in [MenuBarState.offline, .notSetUp] { #expect(s.tint == .quiet) }
  }
  @Test func shortLine_signedOutWins() {
      #expect(StatusPresentation.shortLine(nil, signedOut: true) == "Signed out")
      #expect(StatusPresentation.accountState(nil, signedOut: true) == .signedOut)
  }
  @Test func shortLine_states() {
      func l(_ st: StatusSnapshot.State, p: Int = 0, a: Int = 0) -> String {
          StatusPresentation.shortLine(StatusSnapshot(accountID: "a", state: st, pendingUploads: p, activeTransfers: a), signedOut: false) }
      #expect(StatusPresentation.shortLine(nil, signedOut: false) == "Starting…")
      #expect(l(.upToDate) == "Up to date")
      #expect(l(.upToDate, p: 3) == "3 items waiting to upload")
      #expect(l(.syncing, p: 6, a: 2) == "Syncing 6 items")
      #expect(l(.syncing, p: 1) == "Syncing 1 item")
      #expect(l(.offline, p: 3) == "Can't reach the server")
      #expect(l(.paused) == "Paused")
      #expect(l(.error) == "Can't sync right now")
  }
  @Test func shortLine_syncingZero() {
      #expect(StatusPresentation.shortLine(StatusSnapshot(accountID: "a", state: .syncing), signedOut: false) == "Syncing")
  }
  @Test func headerDetail_sumsSyncingAccounts() {
      let a = StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 6, activeTransfers: 2)
      let b = StatusSnapshot(accountID: "b", state: .syncing, activeTransfers: 3)
      let c = StatusSnapshot(accountID: "c", state: .upToDate, pendingUploads: 9)
      #expect(StatusPresentation.headerDetail([a, b, c]) == "Syncing 9 items")
  }
  @Test func headerDetail_syncingZero() {
      #expect(StatusPresentation.headerDetail([StatusSnapshot(accountID: "a", state: .syncing)]) == "Syncing")
  }
  @Test func headerDetail_lastSynced() {
      let now = Date(timeIntervalSince1970: 1_000_000)
      let a = StatusSnapshot(accountID: "a", state: .upToDate, lastSync: now.addingTimeInterval(-180))
      let b = StatusSnapshot(accountID: "b", state: .upToDate, lastSync: now.addingTimeInterval(-7_200))
      #expect(StatusPresentation.headerDetail([a, b], now: now) == "Last synced " + RelativeTime.ago(now.addingTimeInterval(-180), now: now))
  }
  @Test func headerDetail_upToDateNeverSynced() {
      #expect(StatusPresentation.headerDetail([StatusSnapshot(accountID: "a", state: .upToDate)]) == nil)
  }
  @Test func headerDetail_nilWhenSomethingIsWrong() {
      #expect(StatusPresentation.headerDetail([StatusSnapshot(accountID: "a", state: .offline)]) == nil)
  }
  @Test func noticeLabels() {
      #expect(StatusPresentation.notice(.enableInSettings).label == "Turn on in System Settings")
      #expect(StatusPresentation.notice(.loginItem).label == "Allow in Login Items")
      #expect(StatusPresentation.notice(.addDomain).label == "Not in Finder")
      #expect(StatusPresentation.notice(.firstListing).label == "Waiting for the first sync")
      #expect(StatusPresentation.notice(.signIn).label == "Signed out")
      #expect(StatusPresentation.notice(.keychain).label == "Keychain problem")
      #expect(StatusPresentation.notice(.saveAccount).label == "Couldn't save the account")
  }
  @Test func libraries() {
      func lib(_ t: String, _ p: String, enc: Bool = false) -> Library {
          Library(id: RepoID("6f1c2d3e-0000-4000-8000-000000000001")!, name: "L", type: t, permission: p, encrypted: enc) }
      #expect(StatusPresentation.librarySymbol(lib("repo", "rw")) == "folder")
      #expect(StatusPresentation.librarySymbol(lib("srepo", "rw")) == "person.2")
      #expect(StatusPresentation.librarySymbol(lib("grepo", "rw")) == "person.3")
      #expect(StatusPresentation.librarySymbol(lib("grepo", "r")) == "lock")
      #expect(StatusPresentation.librarySymbol(lib("repo", "rw", enc: true)) == "lock.shield")
      #expect(StatusPresentation.libraryKind(lib("repo", "rw")) == "Your library")
      #expect(StatusPresentation.libraryKind(lib("srepo", "rw")) == "Shared with you")
      #expect(StatusPresentation.libraryKind(lib("grepo", "rw")) == "Group library")
      #expect(StatusPresentation.libraryKind(lib("srepo", "r")) == "Read-only")
      #expect(StatusPresentation.libraryKind(lib("repo", "rw", enc: true)) == "Encrypted")
  }
  #if canImport(AppKit)
  @Test func everySymbolExists() {
      for name in StatusPresentation.allSymbols {
          #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
      }
  }
  #endif
  ```

- [ ] **Step 2: Run the tests and check they fail.** Run: `cd Apple && xcodebuild -project
  SeafileProvider.xcodeproj -scheme SeafileProvider -allowProvisioningUpdates test`. Expected: the build
  fails because `StatusPresentation` is not defined.

- [ ] **Step 3: Implement `StatusPresentation.swift`.**
  - `accountState`: `MenuBarState.derive(accounts: 1, signedOut: signedOut ? 1 : 0, needsALook: 0,
    states: [s?.state])`.
  - `shortLine`: signed out → "Signed out"; nil → "Starting…". Syncing uses the count rule with
    `Wording.count(n, "item")`. Up to date with pending > 0 → "\(Wording.count(p, "item")) waiting to
    upload". Error → "Can't sync right now"; the snapshot's `message` is for the tooltip, not this line.
  - `headerDetail`:
    - any syncing → "Syncing" plus the summed count if > 0;
    - else, if every state is `.upToDate` and some `lastSync` exists → "Last synced " +
      `RelativeTime.ago(latest, now:)`;
    - else nil.
  - Notice symbols:

    | Step | Symbol |
    |---|---|
    | enableInSettings | `switch.2` |
    | loginItem | `person.badge.clock` |
    | addDomain | `folder.badge.questionmark` |
    | firstListing | `hourglass` |
    | signIn | `person.crop.circle.badge.exclamationmark` |
    | keychain | `key` |
    | saveAccount | `exclamationmark.triangle` |

  - Kind symbols:

    | Kind | Symbol |
    |---|---|
    | keptBoth | `doc.on.doc` |
    | deleteRefused | `trash.slash` |
    | uploadFailed | `exclamationmark.arrow.triangle.2.circlepath` |
    | encryptedLibrary | `lock.shield` |
    | readOnlyEdit | `pencil.slash` |
    | signInNeeded | `person.crop.circle.badge.exclamationmark` |
    | caseTwin | `textformat` |
    | refusedHere | `nosign` |
    | stuckFolder | `folder.badge.questionmark` |
    | leftover | `folder.badge.plus` |
    | deleteHeld | `hand.raised` |

  - Library precedence: encrypted, then read-only, then type.
  - `allSymbols`: every symbol above plus every `panelSymbol`.
  - If `everySymbolExists` fails on a name, pick the nearest existing symbol and update both the table and
    the test.

- [ ] **Step 4: Run the tests and check they pass.** Same command. Expected: `** TEST SUCCEEDED **`, and
  the Swift Testing run includes the new tests. Then `swift build` at the repo root (the Linux layout is
  unchanged).

- [ ] **Step 5: Commit.** `git add Apple/Shared/StatusPresentation.swift
  Apple/Tests/ProviderSharedTests/StatusPresentationTests.swift && git commit -m "StatusPresentation: one
  tested mapping from state to icon, tint and short words"`.

### Task 2: The status-first menu panel

**Files:**
- Modify: `Apple/App/MenuView.swift`. Body becomes header, accounts, Needs a Look, in-flight section,
  problem banner, footer. Keep `fromMenu`, `SecondaryText` and `ProblemRow`.
- Create: `Apple/App/MenuRows.swift`, holding `MenuHeader`, `AccountRow` (replaces `AccountBlock`),
  `ImportRow` (moved here and compacted) and `MenuFooter`.
- Modify: `Apple/Shared/AccessibilityIDs.swift` (add `Menu.more`).
- Modify: `Apple/Tests/ProviderSharedTests/AccessibilityIDTests.swift` (add `A11yID.Menu.more` to `all`).
- Modify: `Apple/Stubs/SwiftUI.swift` (stubs for any new API, for example `contextMenu`, `symbolEffect`,
  `ProgressView` with `.controlSize`).
- Modify: `Apple/App/AppModel.swift` (add `var headerState: MenuBarState` if no existing property fits;
  `menuBarState` already exists, so use it).

**Interfaces:**
- Consumes: Task 1 (`panelSymbol`, `tint`, `accountState`, `shortLine`, `headerDetail`, `notice`).
- Produces:
  - `struct MenuHeader: View { let state: MenuBarState; let title: String; let detail: String? }`
  - `struct AccountRow: View { let model: AppModel; let account: AccountConfig }`
  - `struct MenuFooter: View { let model: AppModel; let close: () -> Void }`
  - `extension StatusTint { var color: Color }` in `MenuRows.swift`: ok `.green`, active `.accentColor`,
    attention `.orange`, quiet `.secondary`.
  - `A11yID.Menu.more`.

- [ ] **Step 1: Write the failing test.** Add `A11yID.Menu.more` to `AccessibilityIDTests.all`, plus
  `@Test func moreButtonID() { #expect(A11yID.Menu.more == "seafile.menu.more") }`.

- [ ] **Step 2: Run the tests and check they fail** (`Menu.more` is undefined). Same xcodebuild test
  command.

- [ ] **Step 3: Add `public static let more = "\(prefix).more"`** to `A11yID.Menu`. Run the tests; they
  pass.

- [ ] **Step 4: Build `MenuHeader`.**
  - Layout: `Image(systemName: state.panelSymbol)`, `.font(.title2)`, `.foregroundStyle(state.tint.color)`,
    with `.symbolEffect(.rotate, isActive: state == .syncing && !reduceMotion)` (reading
    `accessibilityReduceMotion`). Beside it, the title in `.headline` and the detail in `.callout`
    `.secondaryText()`.
  - Accessibility: one element (`children: .combine`) with the label
    `MenuBarState.accessibilityLabel(title)`.
  - In `MenuView`: `MenuHeader(state: model.menuBarState, title: model.menuLabel, detail:
    StatusPresentation.headerDetail(Array(model.status.values)))`, shown only when there are accounts.

- [ ] **Step 5: Build `AccountRow`.**
  - Left: the state symbol, tinted.
  - Centre:
    - the name in `.headline`, `.fixedSize(horizontal: false, vertical: true)`, keeping
      `A11yID.Menu.accountName`;
    - the short line in `.callout` `.secondaryText()`, keeping `A11yID.Menu.accountStatus`, with
      `.help(model.line(account))` for the full sentence;
    - each notice whose step isn't `.signIn`, as one line: a `Label(notice.label, systemImage:
      notice.symbol)` in `.callout`, then its button (text as today, keeping `accountNoticeButton`).
      Its `.help` and `.accessibilityHint` are the full `n.message`, and it keeps `accountNotice`.
  - Trailing, in order:
    - a small `ProgressView().controlSize(.small)` when the state is `.syncing`;
    - "Sign In…" when `model.isSignedOut(account)`, calling `model.showSignIn(account)` with label
      `AccountSpeech.signIn(name)`. The `.signIn` notice's button identifier
      `accountNoticeButton(id, step: "signIn")` moves onto this button;
    - the folder button, always present: `Image(systemName: "folder")`, `.buttonStyle(.borderless)`,
      label and help `AccountSpeech.openInFinder(name)`, keeping `A11yID.Menu.accountFinder`.
  - Context menu: Open in Finder, and "Open Website" (no identifier).
  - The row container keeps `A11yID.Menu.account(id)`, `.accessibilityElement(children: .contain)` and
    the summary label, as `AccountBlock` had them.

- [ ] **Step 6: Compact `ImportRow`.**
  - Running: an `arrow.up.circle` icon, then `job.runningTitle`, the bar and `job.progressLine`, then an
    `xmark.circle.fill` borderless Stop button labelled "Stop" (keeps `importJobStop`).
  - Stopped: as today, with the icon.
  - Done: one line with a `checkmark.circle` icon, the summary, a borderless "Show in Finder" folder
    button (keeps `importJobShow`), and close (keeps `importJobRemove`).
  - Keep every identifier and the bar's name and value.

- [ ] **Step 7: Build `MenuFooter`.**
  - Needs a Look, shown only when the count is > 0: a bordered button `Label("\(n)", systemImage:
    "exclamationmark.circle.fill")`, labelled and helped `Wording.needsALookButton(n)`, keeping
    `Menu.needsALook`.
  - Sync Now: icon `arrow.clockwise`, keeping `Menu.syncNow` and ⌘R; closes the panel as today.
  - Spacer.
  - Settings: icon `gearshape`, keeping `Menu.settings` and ⌘,.
  - "⋯": `Menu { … } label: { Image(systemName: "ellipsis.circle") }` with `.menuStyle(.button)`,
    `.menuIndicator(.hidden)`, label and help "More", and identifier `Menu.more`. Items:
    - Import Folder… (`Menu.importFolder`, disabled with no accounts);
    - Add Account… (`Menu.addAccount`);
    - a divider;
    - one "Open Website" item per account, named by the account when there is more than one
      (`accountBrowser(id)`);
    - a divider;
    - Quit Seafile (`Menu.quit`).
  - Shortcuts ⌘I ⌘N ⌘Q: three hidden buttons inside the footer (`.frame(width: 0, height: 0)
    .opacity(0).accessibilityHidden(true)`, no identifier) with the same actions.
  - Icon buttons stay `.bordered` unless the Increased Contrast variant of a `.borderless` render still
    reads clearly as a button. Decide by rendering both variants (see Global Constraints).

- [ ] **Step 8: Remove the old two button rows and `AccountBlock`.** Keep the first-launch branch (no
  accounts) and the problem banner. Drop `Diagnostics` from the menu as today (it lives in Settings).

- [ ] **Step 9: Add stubs** to `Apple/Stubs/SwiftUI.swift` for each new API used (signature only, as in the
  file's existing style). Run `swift build` at the repo root; it compiles.

- [ ] **Step 10: Update the previews and render each one.**
  - Keep the existing previews.
  - Add "Menu – syncing": the `typical()` scenario with `work` syncing; check the spinner and the header
    "Syncing 6 items".
  - Add "Menu – every header state": one `MenuHeader` per `MenuBarState` in a `VStack`.
  - Render every menu preview, plus the Light/Dark and Increased Contrast variants of "Menu – trouble".
  - Check by eye: each status has words beside its icon; the long name wraps with the folder button
    visible; "Signed out" appears once.

- [ ] **Step 11: Run the full checks** (Global Constraints) **and commit**: "Menu: status-first panel with
  header, compact account rows, in-flight imports and an icon footer".

### Task 3: Denser Needs a Look rows

**Files:**
- Modify: `Apple/App/NeedsALookView.swift` (`NeedsALookRow`).

**Interfaces:**
- Consumes: `StatusPresentation.kindSymbol`.
- Produces: `NeedsALookRow.init(item:accountName:act:confirming:)`, where `confirming:
  NeedsALookItem.Action? = nil` seeds `@State confirming`. Task 5 uses it.

- [ ] **Step 1: Restructure the row.**
  - Leading: the kind symbol, `.foregroundStyle(.orange)` for upload failures and refused deletes, else
    `.secondary`.
  - Then `item.fileName` in `.headline`.
  - Then `item.locationLine(accountName:)` in `.caption` `.secondaryText()` (keeps `itemLocation`).
  - Then `item.headline` in `.callout`. It keeps the `itemHeadline` identifier: it is the reason sentence.
  - Then `detailLine` as today.

- [ ] **Step 2: Rework the actions.**
  - The first of `item.actions` becomes a bordered button.
  - The rest go in `Menu { … } label: { Image(systemName: "ellipsis.circle") }`, `.menuStyle(.button)`,
    `.menuIndicator(.hidden)`, labelled and helped "More Actions: \(item.fileName)", with one item per
    action. Each keeps `itemAction(id, action:)`, its `AccountSpeech.itemAction` label and its
    confirmation path.
  - No menu when there is a single action (Review Focus 4).
  - `RowActions` and `confirmationDialog` stay unchanged.

- [ ] **Step 3: Add the seeding init.** `init(item:accountName:act:confirming: NeedsALookItem.Action? =
  nil)` sets `_confirming = State(initialValue: confirming)`.

- [ ] **Step 4: Add previews.**
  - "Row – one action": an `.encryptedLibrary` item.
  - "Row – confirming Don't Upload": `everyLook[2]` with `confirming: .dontUpload`.
  - Render all the Needs a Look previews, light and dark.

- [ ] **Step 5: Run the full checks and commit**: "Needs a Look: kind icons, file name first, one action
  plus a menu".

### Task 4: Settings, status icons on accounts and kind icons on libraries

**Files:**
- Modify: `Apple/App/SettingsView.swift` (the `AccountsSettings` list row and the `AccountDetail` library
  rows).

**Interfaces:**
- Consumes: `accountState`, `panelSymbol`, `tint`, `librarySymbol`, `libraryKind`; `StatusTint.color`
  from Task 2.
- Produces: `AccountsSettings.init(model:selected: String? = nil)` and `AccountDetail.init(model:account:
  remove:load: AccountDetail.LoadState = .loading)`. Each seeds its `@State` (the `.task` still reloads
  libraries). Task 5 uses them.

- [ ] **Step 1: Account list rows.** Add a leading state symbol, tinted, `.accessibilityHidden(true)`; the
  row's combined label already says the state. Keep the three text lines and their truncation rules
  (finding 152).

- [ ] **Step 2: Library rows.**
  - The toggle's label becomes `Label(l.name, systemImage: librarySymbol(l))`.
  - Add `.accessibilityValue(libraryKind(l))`.
  - Keep the identifiers and the allow-changes sub-row.
  - Remove the separate "Shared with you, read-only." text line, since the lock icon and the value now say
    it. Keep `SettingsText.sharedFooter` under the allow-changes toggle.

- [ ] **Step 3: Add the seeding inits** (Interfaces). `AccountDetail` keeps reloading in `.task`. A preview
  that seeds `.failed` passes an account the preview model treats as signed in. Add `AppModel` support for a
  preview library load that throws a plain error: `previewLibraryFailure: Set<String>` (account ids) in the
  `#if DEBUG` block, checked in `loadLibraries` after the signed-out check.

- [ ] **Step 4: Previews.**
  - "Accounts – second selected" (`selected: PreviewData.work.id`).
  - "Account detail – libraries failed".
  - "Account detail – loading" (with the preview model's libraries delayed: in `loadLibraries`'s preview
    branch, `try await Task.sleep(for: .seconds(3600))` when the account id is in
    `previewLibrarySlow: Set<String>`).
  - Render each.

- [ ] **Step 5: Run the full checks and commit**: "Settings: status icons on accounts, kind icons on
  libraries; previews open a selected account and each load state".

### Task 5: Previews of the setup flow's states

**Files:**
- Modify: `Sources/SeafileCore/Account.swift` (add `public init(version: String, method: Method,
  reachable: [URL])` to `SignInFlow.ServerSummary`).
- Modify: `Apple/App/OnboardingView.swift`.
- Modify: `Apple/App/Previews/PreviewData.swift`.

**Interfaces:**
- Consumes: Task 3's and Task 4's seeding inits (for the gallery).
- Produces: `OnboardingView.init(model:seed: OnboardingView.Seed = .init())`, where `struct Seed { var
  server = ""; var summary: SignInFlow.ServerSummary?; var problem: Problem?; var added: AccountConfig?;
  var busy = false }`. Each field seeds the matching `@State`.

- [ ] **Step 1: Write the failing core test** in `Tests/SeafileCoreTests`:
  `@Test func serverSummaryInit() { let s = SignInFlow.ServerSummary(version: "11.0", method: .both,
  reachable: []); #expect(s.method == .both) }`. Run `swift test --filter serverSummaryInit`; it fails to
  compile.

- [ ] **Step 2: Add the public init.** Run the test; it passes.

- [ ] **Step 3: Add `Seed` and the init to `OnboardingView`.** Keep `.onAppear { prefill(…) }`, but don't let
  it overwrite a seeded `server`.

- [ ] **Step 4: Add previews**, each rendered and checked:
  - "Set up – server checked (password and SSO)": `seed.server = "files.example.org"`, summary method
    `.both`.
  - "Set up – server problem": `problem = Problem(place: .server, message:
    OnboardingFailure(.signIn, URLError(.cannotFindHost)).description)`. Use the real failure text, from
    the code path `OnboardingView` uses for its own errors.
  - "Set up – signing in": summary set, `busy = true`.
  - "Set up – done": `added = PreviewData.home`.

- [ ] **Step 5: Run the full checks and commit**: "Previews: the setup window's checked, failed, busy and
  done states". In the same turn, tell the integrator about the `ServerSummary` public init.

### Task 6: Check on the Mac and hand off

**Files:** none changed unless a check fails.

- [ ] **Step 1: Install the dev build** with the usual recipe: build, pkill the three processes, ditto to
  /Applications, lsregister, pluginkit, open. Check the menu on the fork scratch account (user2, 8092)
  only.

- [ ] **Step 2: Check through the accessibility tree** with the existing helpers (`axpos`/`axpress`):
  - `seafile.menu.account.<id>.finder` opens the folder;
  - `seafile.menu.more` opens the menu, and `seafile.menu.importFolder` inside it starts Import;
  - ⌘R, ⌘, and ⌘Q work with the panel open;
  - VoiceOver label of the header: the read value equals "Seafile: Up to date" when up to date.

  Write results to the scratchpad, not the repo.

- [ ] **Step 3: Send the integrator the work.** Send the `git format-patch` range for the five commits (or
  a diff summary if it is too large), the `ServerSummary` and `Library` core notes, and any check that
  failed.
