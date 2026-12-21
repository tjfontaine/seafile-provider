/// The menu bar window, status first: the overall header, one compact row per account, imports in
/// flight, the problem banner, then the icon footer (MenuRows.swift).
/// Kept as a window (decision on finding 104), with keyboard shortcuts for its commands: ⌘, Settings,
/// ⌘Q Quit, ⌘R Sync Now, ⌘I Import Folder…, ⌘N Add Account…. Every control is a standard button, so Tab
/// and Full Keyboard Access reach them. Window requests no longer start here (finding 100: WindowRouter).
struct MenuView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.accounts.isEmpty {
                HStack(spacing: 12) {
                    BrandBadge(size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Welcome to Seafile").font(.headline)
                        Text("Add a server to sync libraries in Finder.")
                            .font(.callout).secondaryText()
                    }
                }
                .padding(.vertical, 2)
                Button("Set Up Seafile…") { fromMenu { model.showSignIn(nil) } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier(A11yID.Menu.setUp)
            } else {
                let header = MenuHeader(state: model.menuBarState, title: model.menuLabel,
                                        detail: StatusPresentation.headerDetail(Array(model.status.values)))
                // "N items need a look" opens the list of exactly those N (Mac test: "need a look should be
                // clickable and open the state"); the footer's "! N" badge does the same
                if model.needsALookCount > 0 {
                    Button { fromMenu { model.showNeedsALook() } } label: { header }
                        .buttonStyle(.borderless)
                        .help(Wording.needsALookButton(model.needsALookCount))
                        .accessibilityHint("Opens the list")
                        .accessibilityIdentifier(A11yID.Menu.header)
                } else {
                    header
                }
                Divider()
                ForEach(model.accounts) { account in
                    AccountRow(model: model, account: account)
                }
            }
            // running, stopped and finished imports (findings 50, 125)
            let jobs = model.imports.jobs.filter { $0.row != .hidden }
            if !jobs.isEmpty {
                Divider()
                ForEach(jobs) { job in
                    ImportRow(model: model, job: job)
                }
            }
            // Free Up Space: progress while it runs, then its result until closed (info or success,
            // a problem only when nothing was freed: then it is in the problem row below)
            ForEach(model.freeingSpace.sorted(by: { $0.key < $1.key }), id: \.key) { _, line in
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(line).font(.callout)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(A11yID.Menu.freeingSpace)
            }
            if let r = model.spaceResult {
                ResultRow(result: r, close: { model.spaceResult = nil })
            }
            if let p = model.problem {
                ProblemRow(problem: p, act: { a in if let first = model.accounts.first { model.perform(a, account: first) } else if a == .openLoginItemsSettings { SMAppService.openSystemSettingsLoginItems() } },
                           close: { model.clearProblem() })
            }
            Divider()
            MenuFooter(model: model, close: { dismiss() })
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
    static func fromMenu(dismiss: () -> Void, _ open: @escaping @MainActor () -> Void) {
        Activation.duringClick("menu") // within the person's click, before the panel closes (finding 172)
        dismiss()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(MenuPanelKey.afterDismissMS))
            open()
        }
    }

    func fromMenu(_ open: @escaping @MainActor () -> Void) { Self.fromMenu(dismiss: { dismiss() }, open) }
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

/// Free Up Space's outcome: a check when every library was freed, an info sign when some kept files;
/// the words name the library and the one reason that applied. Not a warning and not a "needs a look".
struct ResultRow: View {
    let result: AppModel.SpaceResult
    let close: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let tint: StatusTint = result.level == .success ? .ok : .active
        let color = tint.color(contrast)
        HStack(alignment: .top, spacing: 8) {
            Label {
                Text(result.text).font(.callout).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: result.level == .success ? "checkmark.circle.fill" : "info.circle.fill")
                    .tinted(tint)
            }
            .accessibilityIdentifier(A11yID.Menu.spaceResult)
            Spacer()
            Button { close() } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Close")
                .accessibilityIdentifier(A11yID.Menu.spaceResultClose)
        }
        .padding(10)
        .background(color.mix(with: .clear, by: contrast == .increased ? 0.82 : 0.90), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(color.mix(with: .clear, by: contrast == .increased ? 0.55 : 0.82), lineWidth: 1)
        )
    }
}

/// A problem with an icon (not colour alone, finding 134), the action that fixes it, and a close button
/// (finding 107).
struct ProblemRow: View {
    let problem: AppProblem
    let act: (SetupAction) -> Void
    let close: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let color = StatusTint.attention.color(contrast)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Label {
                    Text(problem.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .tinted(.attention)
                }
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
        .padding(10)
        .background(color.mix(with: .clear, by: contrast == .increased ? 0.82 : 0.90), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(color.mix(with: .clear, by: contrast == .increased ? 0.55 : 0.82), lineWidth: 1)
        )
    }
}

#if DEBUG && canImport(SwiftUI)
#Preview("Menu – typical") { MenuView(model: PreviewData.typical()) }
#Preview("Menu – first launch") { MenuView(model: PreviewData.empty()) }
#Preview("Menu – needs setup") { MenuView(model: PreviewData.needsSetup()) }
#Preview("Menu – trouble") { MenuView(model: PreviewData.trouble()) }
// macOS has no Dynamic Type: larger text is the system's Text Size setting, which previews can't set.
#Preview("Menu – long names, errors") { MenuView(model: PreviewData.crowded()).frame(width: 360) } // the panel's ideal width
// Increased contrast is read-only in the environment: use the canvas's Variants control for it.
#Preview("Menu – dark") { MenuView(model: PreviewData.trouble()).preferredColorScheme(.dark) }
// typical() already shows "Syncing 6 items"; this is the count-less case: spinner, "Syncing" in row and header
#Preview("Menu – syncing") { MenuView(model: PreviewData.syncing()) }
#Preview("Menu – every header state") {
    VStack(alignment: .leading, spacing: 12) {
        ForEach(MenuBarState.allCases, id: \.self) { s in
            // the detail line from the real wording: what is moving, or when everything last finished
            let snap: StatusSnapshot? = switch s {
            case .syncing: StatusSnapshot(accountID: "a", state: .syncing, pendingUploads: 6, activeTransfers: 2)
            case .upToDate: StatusSnapshot(accountID: "a", state: .upToDate, lastSync: .now.addingTimeInterval(-180))
            default: nil
            }
            MenuHeader(state: s, title: s.title(needsALook: 3), detail: snap.flatMap { StatusPresentation.headerDetail([$0]) })
        }
    }
    .padding(14)
    .frame(width: 360)
}
#endif
