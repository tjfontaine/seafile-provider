/// The menu bar window: one block per account, then the app's actions.
struct MenuView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.accounts.isEmpty {
                Text("Seafile isn't set up yet.").font(.headline)
                Button("Set up…") { openWindow(id: WindowID.onboarding) }
            }
            ForEach(model.accounts) { account in
                AccountBlock(model: model, account: account)
            }
            if model.needsALookCount > 0 {
                Button("\(model.needsALookCount) item\(model.needsALookCount == 1 ? "" : "s") need a look…") {
                    openWindow(id: WindowID.needsALook)
                }
            }
            // running imports, and failed ones until removed (review finding 50)
            ForEach(model.imports.jobs.filter { $0.isRunning || $0.outcome == .failed }) { job in
                ImportRow(job: job, remove: { model.imports.remove(job.id) })
            }
            Divider()
            HStack {
                Button("Import folder…") { model.beginImport() }.disabled(model.accounts.isEmpty)
                Button("Sync now") { model.syncNow() }.disabled(model.accounts.isEmpty)
            }
            HStack {
                Button("Diagnostics…") { openWindow(id: WindowID.diagnostics) }
                Button("Settings…") { openSettings() }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
            if let e = model.lastError {
                Text(e).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(width: 340)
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
                Spacer()
                Button("Finder") { model.openInFinder(account) }
                Button("Browser") { model.openInBrowser(account) }
            }
            Text(model.status[account.id]?.line() ?? "Starting…").font(.caption).foregroundStyle(.secondary)
            // what the person still has to do (findings 73, 76)
            ForEach(model.notices[account.id] ?? [], id: \.message) { n in
                Text(n.message).font(.caption)
                if let action = n.action, let title = n.button { Button(title) { model.perform(action, account: account) } }
            }
        }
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
            }
            Text("Importing \(job.displayName) → \(job.libraryName)").font(.caption)
            ProgressView(value: Double(job.bytesDone), total: Double(max(job.bytesTotal, 1)))
            Text("\(job.filesDone) of \(job.filesTotal) files\(job.failed > 0 ? ", \(job.failed) failed" : "")")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}
