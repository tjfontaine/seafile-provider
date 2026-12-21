/// The menu panel's rows: the overall header, one compact row per account, imports in flight, and the
/// icon footer. Short words come from `StatusPresentation`; the full sentences stay as tooltips and
/// VoiceOver text.

extension StatusTint {
    /// Meaning, never the only cue: every state also has its own symbol shape and words beside it.
    /// Quiet is secondary, and primary under Increase Contrast, like `.secondaryText()` (finding 149).
    func color(_ contrast: ColorSchemeContrast) -> Color {
        switch self {
        case .ok: .green
        case .active: .accentColor
        case .attention: .orange
        case .quiet: contrast == .increased ? .primary : .secondary
        }
    }
}

/// A status tint, read live from the environment so Increase Contrast applies at once.
struct Tinted: ViewModifier {
    let tint: StatusTint
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View { content.foregroundStyle(tint.color(contrast)) }
}

extension View {
    func tinted(_ tint: StatusTint) -> some View { modifier(Tinted(tint: tint)) }
}

/// The overall state: its symbol, the title, and one secondary line (last synced, or what is moving).
struct MenuHeader: View {
    let state: MenuBarState
    let title: String
    let detail: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: state.panelSymbol).font(.title2).tinted(state.tint)
                .frame(width: 28)
                .symbolEffect(.rotate, isActive: state == .syncing && !reduceMotion)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
                if let detail { Text(detail).font(.callout).secondaryText() }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(MenuBarState.accessibilityLabel(title))
        .accessibilityValue(detail ?? "")
    }
}

/// One account: state symbol, name (wraps, finding 136), short state, setup notices as one line each,
/// and at the trailing edge a spinner while syncing, Sign In… while signed out, and Open in Finder always.
struct AccountRow: View {
    let model: AppModel
    let account: AccountConfig

    var body: some View {
        let snap = model.status[account.id]
        let signedOut = model.isSignedOut(account)
        let state = StatusPresentation.accountState(snap, signedOut: signedOut)
        let notices = model.notices[account.id] ?? []
        let name = account.displayName
        HStack(alignment: .top, spacing: 8) {
            // one column for every shape, so the names line up
            // a check only when synced: no status yet is a clock, paused a pause
            Image(systemName: StatusPresentation.rowSymbol(snap, signedOut: signedOut))
                .tinted(StatusPresentation.rowTint(snap, signedOut: signedOut))
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                // name and status read as one element, "My Files, Up to date" (finding 158)
                VStack(alignment: .leading, spacing: 2) {
                    // the name wraps rather than truncating (finding 136)
                    Text(name).font(.headline).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(A11yID.Menu.accountName(account.id))
                    // "Signed out" once (finding 91), "Can't reach the server" (finding 148); the full
                    // sentence is the tooltip
                    Text(StatusPresentation.shortLine(snap, signedOut: signedOut)).font(.callout).secondaryText()
                        .fixedSize(horizontal: false, vertical: true)
                        .help(model.line(account))
                        .accessibilityIdentifier(A11yID.Menu.accountStatus(account.id))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(AccountSpeech.summary(name, status: model.line(account)))
                // what the person still has to do (findings 73, 76), one line each; sign-in is the
                // trailing button instead
                ForEach(notices.filter { $0.step != .signIn }, id: \.message) { n in
                    let short = StatusPresentation.notice(n.step)
                    // the words on their own line and the button under them: side by side, the words were
                    // squeezed to two or three letters a line (a Mac check of 6eac60c: "Tu / rn / on")
                    VStack(alignment: .leading, spacing: 4) {
                        Label(short.label, systemImage: short.symbol).font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(n.message)
                            .accessibilityHint(n.message)
                            .accessibilityIdentifier(A11yID.Menu.accountNotice(account.id, step: n.step.rawValue))
                        if let action = n.action, let title = n.button {
                            Button(title) { model.perform(action, account: account) }
                                .fixedSize()
                                .help(n.message)
                                .accessibilityLabel(AccountSpeech.itemAction(title, file: name))
                                .accessibilityHint(n.message)
                                .accessibilityIdentifier(A11yID.Menu.accountNoticeButton(account.id, step: n.step.rawValue))
                        }
                    }
                }
            }
            .layoutPriority(1) // the words take the width before the trailing buttons do
            Spacer(minLength: 4)
            // the row's words already say "Syncing"
            if state == .syncing { ProgressView().controlSize(.small).accessibilityHidden(true) }
            if signedOut || notices.contains(where: { $0.step == .signIn }) {
                Button("Sign In…") { model.showSignIn(account) }
                    .fixedSize()
                    .accessibilityLabel(AccountSpeech.signIn(name))
                    .accessibilityIdentifier(A11yID.Menu.accountNoticeButton(account.id, step: OnboardingStep.signIn.rawValue))
            }
            // never leaves the row (spec); VoiceOver hears which account (finding 158)
            Button { model.openInFinder(account) } label: { Image(systemName: "folder") }
                .help(AccountSpeech.openInFinder(name))
                .accessibilityLabel(AccountSpeech.openInFinder(name))
                .accessibilityIdentifier(A11yID.Menu.accountFinder(account.id))
        }
        .contextMenu {
            Button("Open in Finder") { model.openInFinder(account) }
            // no identifier: the footer's "⋯" item carries accountBrowser
            Button("Open Website") { model.openInBrowser(account) }
        }
        .focusSection()
        .accessibilityElement(children: .contain)
        // heard without entering the group (finding 166)
        .accessibilityLabel(AccountSpeech.summary(name, status: model.line(account)))
        .accessibilityIdentifier(A11yID.Menu.account(account.id))
    }
}

/// Running: icon, title, progress, count, Stop. Stopped: the reason, Try Again, Remove; no progress bar.
/// Done: one line with what was imported, Show in Finder, close (finding 125). The bar has a name and a
/// value (finding 126).
struct ImportRow: View {
    let model: AppModel
    let job: ImportJob

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch job.row {
            case .running:
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "arrow.up.circle").accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.runningTitle).font(.callout).fixedSize(horizontal: false, vertical: true)
                        ProgressView(job.runningTitle, value: Double(job.bytesDone), total: Double(max(job.bytesTotal, 1)))
                            .labelsHidden()
                            .accessibilityValue(job.progressLine)
                            .accessibilityIdentifier(A11yID.Menu.importJobProgress(job.id))
                        Text(job.progressLine).font(.caption).secondaryText()
                    }
                    Button { model.imports.cancel(job.id) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.bordered) // every icon button is bordered
                        .help("Stop")
                        .accessibilityLabel("Stop")
                        .accessibilityIdentifier(A11yID.Menu.importJobStop(job.id))
                }
            case .stopped:
                Label(job.stoppedLine, systemImage: "exclamationmark.triangle.fill").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Try Again") { model.imports.retry(job.id) { model.client(for: $0) } }
                        .accessibilityIdentifier(A11yID.Menu.importJobRetry(job.id))
                    Button("Remove") { model.imports.remove(job.id) }
                        .accessibilityIdentifier(A11yID.Menu.importJobRemove(job.id))
                }
            case .done:
                HStack(alignment: .top, spacing: 6) {
                    Label(job.doneLine, systemImage: "checkmark.circle").font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if let a = model.accounts.first(where: { $0.id == job.accountID }) {
                        Button { model.openInFinder(a) } label: { Image(systemName: "folder") }
                            .buttonStyle(.bordered) // every icon button is bordered
                            .help("Show in Finder")
                            .accessibilityLabel("Show in Finder")
                            .accessibilityIdentifier(A11yID.Menu.importJobShow(job.id))
                    }
                    Button { model.imports.remove(job.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.bordered) // every icon button is bordered
                        .help("Close")
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier(A11yID.Menu.importJobRemove(job.id))
                }
            case .hidden:
                EmptyView()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(A11yID.Menu.importJob(job.id))
    }
}

/// Needs a Look (only when there is something), Sync Now and Settings as icons, and a "⋯" menu with
/// Import Folder…, Add Account…, Open Website and Quit Seafile. Each icon button has its old text as label
/// and tooltip and keeps its identifier. ⌘I ⌘N ⌘Q stay on hidden buttons, since a closed menu's items
/// don't answer shortcuts.
struct MenuFooter: View {
    let model: AppModel
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            let n = model.needsALookCount
            if n > 0 {
                Button { fromMenu { model.showNeedsALook() } } label: { // findings 92, 105
                    Label("\(n)", systemImage: "exclamationmark.circle.fill")
                }
                .fixedSize()
                .help(Wording.needsALookButton(n))
                .accessibilityLabel(Wording.needsALookButton(n))
                .accessibilityIdentifier(A11yID.Menu.needsALook)
            }
            // closes the panel: the person asked for something to happen elsewhere (finding 156)
            Button { model.syncNow(); close() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(model.accounts.isEmpty)
                .keyboardShortcut("r")
                .help("Sync Now")
                .accessibilityLabel("Sync Now")
                .accessibilityIdentifier(A11yID.Menu.syncNow)
            // stops every download and upload until Resume, also across restarts (SyncPause); the panel
            // stays open, so the state it shows changes under the person's eyes
            let paused = model.paused
            Button { model.setPaused(!paused) } label: { Image(systemName: paused ? "play.circle" : "pause.circle") }
                .disabled(model.accounts.isEmpty)
                .help(paused ? PauseText.resume : PauseText.pause)
                .accessibilityLabel(paused ? PauseText.resume : PauseText.pause)
                .accessibilityIdentifier(A11yID.Menu.pause)
            Spacer(minLength: 8)
            // Diagnostics lives in Settings › General (finding 129)
            Button { fromMenu { model.show(WindowID.settings) } } label: { Image(systemName: "gearshape") }
                .keyboardShortcut(",")
                .help("Settings…")
                .accessibilityLabel("Settings…")
                .accessibilityIdentifier(A11yID.Menu.settings)
            Menu {
                Button("Import Folder…") { fromMenu { model.beginImport() } }
                    .disabled(model.accounts.isEmpty)
                    .accessibilityIdentifier(A11yID.Menu.importFolder)
                if !model.accounts.isEmpty { // finding 89
                    Button("Add Account…") { fromMenu { model.showSignIn(nil) } }
                        .accessibilityIdentifier(A11yID.Menu.addAccount)
                    Divider()
                    ForEach(model.accounts) { a in
                        Button(model.accounts.count > 1 ? AccountSpeech.openWebsite(a.displayName) : "Open Website") { model.openInBrowser(a) }
                            .accessibilityLabel(AccountSpeech.openWebsite(a.displayName))
                            .accessibilityIdentifier(A11yID.Menu.accountBrowser(a.id))
                    }
                    Divider()
                    // the local copies go, the server keeps everything (NSFileProviderManager.evictItem)
                    ForEach(model.accounts) { a in
                        Button(model.accounts.count > 1 ? "\(PauseText.freeUpSpace) (\(a.displayName))" : PauseText.freeUpSpace) { model.freeUpSpace(a) }
                            .accessibilityIdentifier(A11yID.Menu.freeUpSpace(a.id))
                    }
                }
                Divider()
                Button("Quit Seafile") { NSApplication.shared.terminate(nil) }
                    .accessibilityIdentifier(A11yID.Menu.quit)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(StatusPresentation.more)
            .accessibilityLabel(StatusPresentation.more)
            .accessibilityIdentifier(A11yID.Menu.more)
        }
        .background { shortcuts }
        .focusSection()
    }

    /// ⌘I ⌘N ⌘Q, the same actions as the "⋯" items: zero-size, invisible, out of the accessibility tree,
    /// the Tab order and the pointer's way, no identifier (spec, "Identifiers for moved actions").
    private var shortcuts: some View {
        HStack(spacing: 0) {
            Button("Import Folder…") { fromMenu { model.beginImport() } }.disabled(model.accounts.isEmpty)
                .keyboardShortcut("i").focusable(false)
            if !model.accounts.isEmpty {
                Button("Add Account…") { fromMenu { model.showSignIn(nil) } }
                    .keyboardShortcut("n").focusable(false)
            }
            Button("Quit Seafile") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q").focusable(false)
        }
        .allowsHitTesting(false)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    func fromMenu(_ open: @escaping @MainActor () -> Void) { MenuView.fromMenu(dismiss: close, open) }
}
