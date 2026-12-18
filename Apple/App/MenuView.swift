/// The menu bar window: one block per account, then the app's actions.
/// Kept as a window (decision on finding 104), with keyboard shortcuts for its commands: ⌘, Settings,
/// ⌘Q Quit, ⌘R Sync Now, ⌘I Import Folder…, ⌘N Add Account…. Every control is a standard button, so Tab
/// and Full Keyboard Access reach them. Window requests no longer start here (finding 100: WindowRouter).
struct MenuView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.accounts.isEmpty {
                Text("Seafile isn't set up yet.").font(.headline)
                Button("Set Up Seafile…") { model.showSignIn(nil) }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier(A11yID.Menu.setUp)
            }
            ForEach(model.accounts) { account in
                AccountBlock(model: model, account: account)
            }
            if model.needsALookCount > 0 {
                Button(Wording.needsALookButton(model.needsALookCount)) { // findings 92, 105
                    model.show(WindowID.needsALook)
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
            HStack {
                Button("Import Folder…") { model.beginImport() }.disabled(model.accounts.isEmpty)
                    .keyboardShortcut("i")
                    .accessibilityIdentifier(A11yID.Menu.importFolder)
                if !model.accounts.isEmpty { // finding 89
                    Button("Add Account…") { model.showSignIn(nil) }
                        .keyboardShortcut("n")
                        .accessibilityIdentifier(A11yID.Menu.addAccount)
                }
                Button("Sync Now") { model.syncNow() }.disabled(model.accounts.isEmpty)
                    .keyboardShortcut("r")
                    .accessibilityIdentifier(A11yID.Menu.syncNow)
            }
            HStack {
                // Diagnostics lives in Settings › General (finding 129)
                Button("Settings…") { model.show(WindowID.settings) }
                    .keyboardShortcut(",")
                    .accessibilityIdentifier(A11yID.Menu.settings)
                Spacer()
                Button("Quit Seafile") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
                    .accessibilityIdentifier(A11yID.Menu.quit)
            }
        }
        .padding(14)
        // bordered buttons, so Increase Contrast draws their outlines (Mac HIG baseline)
        .buttonStyle(.bordered)
        .frame(minWidth: 320, idealWidth: 360) // grows with larger text (finding 136)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(A11yID.Menu.window)
    }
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
            // the name on its own line, wrapping rather than truncating (finding 136)
            Text(account.displayName).font(.headline).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(A11yID.Menu.accountName(account.id))
            // "Signed out" whenever it is (finding 91)
            Text(model.line(account)).font(.callout).foregroundStyle(.secondary)
                .accessibilityIdentifier(A11yID.Menu.accountStatus(account.id))
            // what the person still has to do (findings 73, 76), at a size people read (finding 108)
            ForEach(model.notices[account.id] ?? [], id: \.message) { n in
                Text(n.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.Menu.accountNotice(account.id, step: n.step.rawValue))
                if let action = n.action, let title = n.button {
                    Button(title) { model.perform(action, account: account) }
                        .accessibilityIdentifier(A11yID.Menu.accountNoticeButton(account.id, step: n.step.rawValue))
                }
            }
            HStack {
                Button("Open in Finder") { model.openInFinder(account) }
                    .accessibilityIdentifier(A11yID.Menu.accountFinder(account.id))
                Button("Open Website") { model.openInBrowser(account) }
                    .accessibilityIdentifier(A11yID.Menu.accountBrowser(account.id))
            }
        }
        .accessibilityElement(children: .contain)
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
                    Text(job.progressLine).font(.caption).foregroundStyle(.secondary)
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
