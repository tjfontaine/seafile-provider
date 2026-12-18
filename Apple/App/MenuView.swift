/// The menu bar window: one block per account, then the app's actions.
struct MenuView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.accounts.isEmpty {
                Text("Seafile isn't set up yet.").font(.headline)
                Button("Set up…") { model.showSignIn(nil) }
                    .accessibilityIdentifier(A11yID.Menu.setUp)
            }
            ForEach(model.accounts) { account in
                AccountBlock(model: model, account: account)
            }
            if model.needsALookCount > 0 {
                Button("\(Wording.needsALook(model.needsALookCount))…") { // finding 92
                    openWindow(id: WindowID.needsALook)
                }
                .accessibilityIdentifier(A11yID.Menu.needsALook)
            }
            // running imports, and failed ones until removed (review finding 50)
            ForEach(model.imports.jobs.filter { $0.isRunning || $0.outcome == .failed }) { job in
                ImportRow(job: job, remove: { model.imports.remove(job.id) })
            }
            Divider()
            HStack {
                Button("Import folder…") { model.beginImport() }.disabled(model.accounts.isEmpty)
                    .accessibilityIdentifier(A11yID.Menu.importFolder)
                if !model.accounts.isEmpty { // finding 89
                    Button("Add account…") { model.showSignIn(nil) }
                        .accessibilityIdentifier(A11yID.Menu.addAccount)
                }
                Button("Sync now") { model.syncNow() }.disabled(model.accounts.isEmpty)
                    .accessibilityIdentifier(A11yID.Menu.syncNow)
            }
            HStack {
                Button("Diagnostics…") { openWindow(id: WindowID.diagnostics) }
                    .accessibilityIdentifier(A11yID.Menu.diagnostics)
                Button("Settings…") { openSettings() }
                    .accessibilityIdentifier(A11yID.Menu.settings)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .accessibilityIdentifier(A11yID.Menu.quit)
            }
            if let e = model.lastError {
                Text(e).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier(A11yID.Menu.lastError)
            }
        }
        .padding(14)
        .frame(width: 340)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(A11yID.Menu.window)
        .onReceive(NotificationCenter.default.publisher(for: .showOnboarding)) { _ in openWindow(id: WindowID.onboarding) }
        .onReceive(NotificationCenter.default.publisher(for: .showImport)) { _ in openWindow(id: WindowID.importFolder) }
    }
}

struct AccountBlock: View {
    let model: AppModel
    let account: AccountConfig

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(account.displayName).font(.headline)
                    .accessibilityIdentifier(A11yID.Menu.accountName(account.id))
                Spacer()
                Button("Finder") { model.openInFinder(account) }
                    .accessibilityIdentifier(A11yID.Menu.accountFinder(account.id))
                Button("Browser") { model.openInBrowser(account) }
                    .accessibilityIdentifier(A11yID.Menu.accountBrowser(account.id))
            }
            // "Signed out" whenever it is (finding 91)
            Text(model.line(account)).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier(A11yID.Menu.accountStatus(account.id))
            // what the person still has to do (findings 73, 76)
            ForEach(model.notices[account.id] ?? [], id: \.message) { n in
                Text(n.message).font(.caption)
                    .accessibilityIdentifier(A11yID.Menu.accountNotice(account.id, step: n.step.rawValue))
                if let action = n.action, let title = n.button {
                    Button(title) { model.perform(action, account: account) }
                        .accessibilityIdentifier(A11yID.Menu.accountNoticeButton(account.id, step: n.step.rawValue))
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(A11yID.Menu.account(account.id))
    }
}

struct ImportRow: View {
    let job: ImportJob
    let remove: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if job.outcome == .failed {
                Text("Import of \(job.displayName) stopped: \(job.lastError ?? "unknown error")").font(.caption)
                Button("Remove") { remove() }
                    .accessibilityIdentifier(A11yID.Menu.importJobRemove(job.id))
            }
            Text("Importing \(job.displayName) → \(job.libraryName)").font(.caption)
            ProgressView(value: Double(job.bytesDone), total: Double(max(job.bytesTotal, 1)))
                .accessibilityIdentifier(A11yID.Menu.importJobProgress(job.id))
            Text("\(job.filesDone) of \(job.filesTotal) files\(job.failed > 0 ? ", \(job.failed) failed" : "")")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(A11yID.Menu.importJob(job.id))
    }
}
