/// The menu bar window: one block per account, then the app's actions.
/// Kept as a window (decision on finding 104), with keyboard shortcuts for its commands: ⌘, Settings,
/// ⌘Q Quit, ⌘R Sync Now, ⌘I Import Folder…, ⌘N Add Account…. Every control is a standard button, so Tab
/// and Full Keyboard Access reach them. Window requests no longer start here (finding 100: WindowRouter).
struct MenuView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.accounts.isEmpty {
                Text("Seafile isn't set up yet.").font(.headline)
                Button("Set Up Seafile…") { fromMenu { model.showSignIn(nil) } }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier(A11yID.Menu.setUp)
            }
            ForEach(model.accounts) { account in
                AccountBlock(model: model, account: account)
            }
            if model.needsALookCount > 0 {
                Button(Wording.needsALookButton(model.needsALookCount)) { // findings 92, 105
                    fromMenu { model.show(WindowID.needsALook) }
                }
                .accessibilityIdentifier(A11yID.Menu.needsALook)
            }
            // running, stopped and finished imports (findings 50, 125)
            ForEach(model.imports.jobs.filter { $0.row != .hidden }) { job in
                ImportRow(model: model, job: job)
            }
            if let p = model.problem {
                ProblemRow(problem: p, act: { a in if let first = model.accounts.first { model.perform(a, account: first) } else if a == .openLoginItemsSettings { SMAppService.openSystemSettingsLoginItems() } },
                           close: { model.clearProblem() })
            }
            Divider()
            // two rows of buttons at their natural width, so none is cut ("Import Folde…", finding 147)
            HStack {
                Button("Import Folder…") { fromMenu { model.beginImport() } }.disabled(model.accounts.isEmpty)
                    .keyboardShortcut("i")
                    .fixedSize()
                    .accessibilityIdentifier(A11yID.Menu.importFolder)
                if !model.accounts.isEmpty { // finding 89
                    Button("Add Account…") { fromMenu { model.showSignIn(nil) } }
                        .keyboardShortcut("n")
                        .fixedSize()
                        .accessibilityIdentifier(A11yID.Menu.addAccount)
                }
                Spacer(minLength: 0)
            }
            .focusSection()
            HStack {
                // closes the panel: the person asked for something to happen elsewhere (finding 156)
                Button("Sync Now") { model.syncNow(); dismiss() }.disabled(model.accounts.isEmpty)
                    .keyboardShortcut("r")
                    .fixedSize()
                    .accessibilityIdentifier(A11yID.Menu.syncNow)
                // Diagnostics lives in Settings › General (finding 129)
                Button("Settings…") { fromMenu { model.show(WindowID.settings) } }
                    .keyboardShortcut(",")
                    .fixedSize()
                    .accessibilityIdentifier(A11yID.Menu.settings)
                Spacer(minLength: 8)
                Button("Quit Seafile") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
                    .fixedSize()
                    .accessibilityIdentifier(A11yID.Menu.quit)
            }
            .focusSection()
        }
        .padding(14)
        // bordered buttons, so Increase Contrast draws their outlines (Mac HIG baseline)
        .buttonStyle(.bordered)
        .frame(minWidth: 320, idealWidth: 360) // grows with larger text (finding 136)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(A11yID.Menu.window)
        .onAppear { MenuPanelKey.makeKey() }
    }

    /// A window opened from the menu: the panel closes first, then the window opens and the app is
    /// activated (finding 168: opened while the panel was up, the panel's closing gave Finder the front
    /// back after our activation).
    func fromMenu(_ open: @escaping @MainActor () -> Void) {
        Activation.duringClick("menu") // within the person's click, before the panel closes (finding 172)
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(MenuPanelKey.afterDismissMS))
            open()
        }
    }
}

/// Makes the menu bar extra's panel the key window when it opens, so Tab and the arrow keys reach its
/// buttons without a click first (finding 150). VERIFY-ON-MAC (handoff VERIFY 80): with a real
/// keyboard, and with System Settings › Keyboard › Keyboard navigation both on and off.
@MainActor enum MenuPanelKey {
    static let afterDismissMS = 120
    static func makeKey() {
        Task { @MainActor in
            // the panel is ordered front after onAppear; try until it is key (finding 165: Tab moved
            // nothing, the app wasn't active)
            for wait in [50, 200, 500] {
                try? await Task.sleep(for: .milliseconds(wait))
                let all = NSApplication.shared.windows
                guard let panel = all.first(where: { $0.isVisible && MenuBarVisibility.isMenuPanel(typeName: String(describing: type(of: $0))) })
                else { continue }
                NSApplication.shared.activate()
                if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
                AppModel.log.notice("menu panel: \(String(describing: type(of: panel)), privacy: .public) key=\(panel.isKeyWindow) after \(wait) ms")
                if panel.isKeyWindow { return }
            }
        }
    }
}

/// Secondary text that turns primary under Increase Contrast (finding 149), read live from the
/// environment so a change in System Settings applies at once.
struct SecondaryText: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        content.foregroundStyle(contrast == .increased ? HierarchicalShapeStyle.primary : HierarchicalShapeStyle.secondary)
    }
}

extension View {
    func secondaryText() -> some View { modifier(SecondaryText()) }
}

/// A problem with an icon (not colour alone, finding 134), the action that fixes it, and a close button
/// (finding 107).
struct ProblemRow: View {
    let problem: AppProblem
    let act: (SetupAction) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                Label(problem.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.Menu.lastError)
                Spacer()
                Button { close() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier(A11yID.Menu.lastErrorClose)
            }
            if let a = problem.action, let title = problem.button {
                Button(title) { act(a) }.accessibilityIdentifier(A11yID.Menu.lastErrorAction)
            }
        }
    }
}

struct AccountBlock: View {
    let model: AppModel
    let account: AccountConfig

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // name and status read as one element, "My Files, Up to date" (finding 158)
            VStack(alignment: .leading, spacing: 4) {
                // the name on its own line, wrapping rather than truncating (finding 136)
                Text(account.displayName).font(.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.Menu.accountName(account.id))
                // "Signed out" whenever it is (finding 91), "Can't reach the server" (finding 148)
                Text(model.line(account)).font(.callout).secondaryText()
                    .accessibilityIdentifier(A11yID.Menu.accountStatus(account.id))
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(AccountSpeech.summary(account.displayName, status: model.line(account)))
            // what the person still has to do (findings 73, 76), at a size people read (finding 108)
            ForEach(model.notices[account.id] ?? [], id: \.message) { n in
                Text(n.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.Menu.accountNotice(account.id, step: n.step.rawValue))
                if let action = n.action, let title = n.button {
                    Button(title) { model.perform(action, account: account) }
                        .accessibilityLabel(AccountSpeech.itemAction(title, file: account.displayName))
                        .accessibilityIdentifier(A11yID.Menu.accountNoticeButton(account.id, step: n.step.rawValue))
                }
            }
            HStack {
                // the visible text stays short; VoiceOver hears which account (finding 158)
                Button("Open in Finder") { model.openInFinder(account) }
                    .accessibilityLabel(AccountSpeech.openInFinder(account.displayName))
                    .accessibilityIdentifier(A11yID.Menu.accountFinder(account.id))
                Button("Open Website") { model.openInBrowser(account) }
                    .accessibilityLabel(AccountSpeech.openWebsite(account.displayName))
                    .accessibilityIdentifier(A11yID.Menu.accountBrowser(account.id))
            }
        }
        .focusSection()
        .accessibilityElement(children: .contain)
        // heard without entering the group (finding 166)
        .accessibilityLabel(AccountSpeech.summary(account.displayName, status: model.line(account)))
        .accessibilityIdentifier(A11yID.Menu.account(account.id))
    }
}

/// Running: title, progress, count, Stop. Stopped: the reason, Try Again, Remove; no progress bar.
/// Done: what was imported, Show in Finder, close (finding 125). The bar has a name and a value
/// (finding 126).
struct ImportRow: View {
    let model: AppModel
    let job: ImportJob

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch job.row {
            case .running:
                Text(job.runningTitle).font(.callout)
                ProgressView(job.runningTitle, value: Double(job.bytesDone), total: Double(max(job.bytesTotal, 1)))
                    .labelsHidden()
                    .accessibilityValue(job.progressLine)
                    .accessibilityIdentifier(A11yID.Menu.importJobProgress(job.id))
                HStack {
                    Text(job.progressLine).font(.caption).secondaryText()
                    Spacer()
                    Button("Stop") { model.imports.cancel(job.id) }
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
                HStack(alignment: .top) {
                    Label(job.doneLine, systemImage: "checkmark.circle").font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { model.imports.remove(job.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier(A11yID.Menu.importJobRemove(job.id))
                }
                if let a = model.accounts.first(where: { $0.id == job.accountID }) {
                    Button("Show in Finder") { model.openInFinder(a) }
                        .accessibilityIdentifier(A11yID.Menu.importJobShow(job.id))
                }
            case .hidden:
                EmptyView()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(A11yID.Menu.importJob(job.id))
    }
}

#if DEBUG && canImport(SwiftUI)
#Preview("Menu – typical") { MenuView(model: PreviewData.typical()) }
#Preview("Menu – first launch") { MenuView(model: PreviewData.empty()) }
#Preview("Menu – needs setup") { MenuView(model: PreviewData.needsSetup()) }
#Preview("Menu – trouble") { MenuView(model: PreviewData.trouble()) }
// macOS has no Dynamic Type: larger text is the system's Text Size setting, which previews can't set.
#Preview("Menu – long names, errors") { MenuView(model: PreviewData.crowded()) }
// Increased contrast is read-only in the environment: use the canvas's Variants control for it.
#Preview("Menu – dark") { MenuView(model: PreviewData.trouble()).preferredColorScheme(.dark) }
#endif
