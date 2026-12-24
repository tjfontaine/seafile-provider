/// First run, "Add Account…" (finding 89) and "Sign In…" for an account (finding 90, pre-filled from
/// `model.signInAccount`). One thing at a time (finding 112): the server address and Continue; then the
/// sign-in fields; the rest under Options. Plain http is offered only after the secure address fails.
/// Return does the next step and Escape cancels (finding 113); each error sits under what it is about,
/// with an icon (findings 114, 134). The form starts empty each time it is opened (finding 138).
struct OnboardingView: View {
    let model: AppModel
    #if os(macOS) || os(Linux)
    @Environment(\.dismissWindow) private var dismissWindow
    #elseif os(iOS)
    @Environment(\.dismiss) private var dismiss
    #endif

    @MainActor
    static func defaultDeviceName() -> String {
        #if os(iOS)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }

    /// Starting state for previews: each field seeds the matching @State. The default changes nothing.
    struct Seed {
        var server = ""
        var summary: SignInFlow.ServerSummary?
        var problem: Problem?
        var added: AccountConfig?
        var busy = false
        var isEmpty: Bool { server.isEmpty && summary == nil && problem == nil && added == nil && !busy }
    }
    private let seeded: Bool

    init(model: AppModel, seed: Seed = .init()) {
        self.model = model
        seeded = !seed.isEmpty
        _server = State(initialValue: seed.server)
        _summary = State(initialValue: seed.summary)
        _problem = State(initialValue: seed.problem)
        _added = State(initialValue: seed.added)
        _busy = State(initialValue: seed.busy)
    }

    @State private var server = ""
    @State private var alternate = ""
    @State private var name = "" // empty: DomainNaming picks "<host>" (findings 89, 143)
    @State private var username = ""
    @State private var password = ""
    @State private var otpCode = ""
    @State private var needsOTP = false
    @State private var trustDevice = true
    @State private var deviceName = OnboardingView.defaultDeviceName()
    @State private var allowHTTP = false
    @State private var allowHTTPAlternate = false
    @State private var showOptions = false
    @State private var offerPlainHTTP = false
    @State private var summary: SignInFlow.ServerSummary?
    @State private var busy = false
    @State private var problem: Problem?
    @State private var added: AccountConfig?
    /// The account being signed in again (finding 90); nil for a new account.
    @State private var again: AccountConfig?
    /// Add Account found a signed-out account for this server and user (finding 99).
    @State private var offerSignInAgain: String?
    @FocusState private var usernameFocused: Bool
    @FocusState private var passwordFocused: Bool
    /// The server check or sign-in in progress; Cancel and Escape stop it (Mac re-test 113b).
    @State private var work: Task<Void, Never>?
    /// The key monitor that makes Escape, Return and Enter mean Done once the account is added.
    #if os(macOS) || os(Linux)
    @State private var doneKeys: DoneKeyMonitor?
    #endif

    /// Where the message goes: under the server address, or under the sign-in fields.
    struct Problem: Equatable {
        enum Place { case server, signIn }
        let place: Place
        let message: String
    }

    var body: some View {
        Form {
            if added == nil {
                Section {
                    HStack(spacing: 14) {
                        #if os(iOS)
                        BrandBadge(size: 52)
                        #else
                        BrandBadge(size: 40)
                        #endif
                        VStack(alignment: .leading, spacing: 3) {
                            if let a = again {
                                Text("Sign in again to “\(a.displayName)”")
                                    .font(.headline)
                                    .accessibilityIdentifier(A11yID.Onboarding.signInAgain(a.id))
                            } else {
                                Text("Connect to Seafile")
                                    .font(.title3.bold())
                            }
                            Text("Sync your libraries directly in \(HostPlatform.current.fileAppName).")
                                .font(.callout)
                                .secondaryText()
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            Section {
                TextField("Server address", text: $server, prompt: Text("files.example.org"))
                    .urlInputIfIOS()
                    .onSubmit { if summary == nil { run { await check() } } }
                    .accessibilityIdentifier(A11yID.Onboarding.server)
                    .disabled(again != nil || summary != nil) // signing in again is for this account only (finding 90)
                if summary == nil {
                    HStack {
                        if busy { ProgressView().controlSize(.small).accessibilityIdentifier(A11yID.Onboarding.busy) }
                        Spacer()
                        #if os(iOS)
                        Button {
                            run { await check() }
                        } label: {
                            Text("Continue")
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .disabled(server.isEmpty || busy)
                        .accessibilityIdentifier(A11yID.Onboarding.checkServer)
                        #else
                        Button("Continue") { run { await check() } }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .disabled(server.isEmpty || busy)
                            .accessibilityIdentifier(A11yID.Onboarding.checkServer)
                        #endif
                    }
                }
                problemRow(.server)
                if let s = summary {
                    Text("Seafile \(s.version)").font(.callout).secondaryText()
                        .accessibilityIdentifier(A11yID.Onboarding.serverSummary)
                }
            }
            if again == nil && added == nil {
                // the label is a button, so VoiceOver, AXPress and the keyboard can open it, and only it
                // carries the id: an id on the group is reported by every field inside (Mac re-test of ba30fae)
                DisclosureGroup(isExpanded: $showOptions) {
                    TextField("Name in \(HostPlatform.current.fileAppName)", text: $name, prompt: Text(serverHost))
                        .accessibilityIdentifier(A11yID.Onboarding.name)
                    VStack(alignment: .leading, spacing: 2) {
                        TextField(OnboardingText.deviceName, text: $deviceName)
                            .accessibilityIdentifier(A11yID.Onboarding.deviceName)
                        Text(OnboardingText.deviceNameFooter).font(.callout).secondaryText()
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("Other address for this server", text: $alternate, prompt: Text("Optional"))
                            .urlInputIfIOS()
                            .accessibilityIdentifier(A11yID.Onboarding.alternate)
                        Text(AlternateAddress.footer).font(.callout).secondaryText()
                    }
                    if alternate.lowercased().hasPrefix("http://") {
                        Toggle("Allow plain http for this address", isOn: $allowHTTPAlternate)
                            .checkboxStyleIfMac()
                            .accessibilityIdentifier(A11yID.Onboarding.allowHTTPAlternate)
                    }
                } label: {
                    Button("Options") { showOptions.toggle() }
                        .buttonStyle(.borderless)
                        // the disclosure group reports expanded or collapsed itself; a value here made
                        // VoiceOver say it twice ("collapsed Options, collapsed", finding 159e)
                        .accessibilityLabel("Options")
                        .accessibilityIdentifier(A11yID.Onboarding.options)
                }
            }
            if let s = summary, added == nil {
                Section("Sign In") {
                    TextField("Email or username", text: $username)
                        .usernameInputIfIOS()
                        .focused($usernameFocused)
                        .onSubmit { if s.method != .sso { passwordFocused = true } }
                        .accessibilityIdentifier(A11yID.Onboarding.username)
                        .disabled(again != nil) // signing in again is for this account only (finding 90)
                    if s.method != .sso {
                        SecureField("Password", text: $password)
                            .focused($passwordFocused)
                            .onSubmit { if canSignIn { run { await signIn(sso: false) } } }
                            .accessibilityIdentifier(A11yID.Onboarding.password)
                    }
                    if needsOTP {
                        TextField("Two-factor code", text: $otpCode, prompt: Text("123456"))
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            #endif
                            .onSubmit { if canSignIn { run { await signIn(sso: false) } } }
                        Toggle("Trust this device", isOn: $trustDevice)
                            .checkboxStyleIfMac()
                    }
                    problemRow(.signIn)
                    if let id = offerSignInAgain, let a = model.accounts.first(where: { $0.id == id }) {
                        Button("Sign In Again") { offerSignInAgain = nil; model.showSignIn(a) }
                            .accessibilityIdentifier(A11yID.Onboarding.signInAgainOffer)
                    }
                    HStack {
                        if s.method != .password {
                            Button("Sign In with Single Sign-On…") { run { await signIn(sso: true) } }.disabled(busy)
                                .accessibilityIdentifier(A11yID.Onboarding.signInSSO)
                        }
                        Spacer()
                        if busy { ProgressView().controlSize(.small).accessibilityIdentifier(A11yID.Onboarding.busy) }
                        if s.method != .sso {
                            #if os(iOS)
                            Button {
                                run { await signIn(sso: false) }
                            } label: {
                                Text("Sign In")
                                    .fontWeight(.semibold)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .keyboardShortcut(.defaultAction)
                            .disabled(!canSignIn)
                            .accessibilityIdentifier(A11yID.Onboarding.signIn)
                            #else
                            Button("Sign In") { run { await signIn(sso: false) } }
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.defaultAction)
                                .disabled(!canSignIn)
                                .accessibilityIdentifier(A11yID.Onboarding.signIn)
                            #endif
                        }
                    }
                }
            }
            if let a = added {
                // after sign-in: the steps that are still the person's (findings 72, 73, 76)
                Section {
                    VStack(spacing: 10) {
                        StatusIconBadge(symbol: "checkmark.circle.fill", tint: .ok, size: 52)
                        Text("You’re all set")
                            .font(.title3.bold())
                        Text(a.displayName)
                            .font(.callout)
                            .secondaryText()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                Section("Finish Setting Up") {
                    #if os(macOS) || os(Linux)
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(SettingsText.openAtLogin, isOn: Binding(get: { model.startAtLogin }, set: { model.setStartAtLogin($0) }))
                            .checkboxStyleIfMac()
                            .accessibilityIdentifier(A11yID.Onboarding.startAtLogin)
                        Text(SettingsText.openAtLoginFooter).font(.callout).secondaryText()
                    }
                    #endif
                    ForEach(model.notices[a.id] ?? [], id: \.message) { n in
                        Text(n.message).fixedSize(horizontal: false, vertical: true) // body size (finding 108)
                            .accessibilityIdentifier(A11yID.Onboarding.notice(step: n.step.rawValue))
                        if let action = n.action, let title = n.button {
                            Button(title) { model.perform(action, account: a) }
                                .accessibilityIdentifier(A11yID.Onboarding.noticeButton(step: n.step.rawValue))
                        }
                    }
                    if (model.notices[a.id] ?? []).isEmpty { // once (finding 115)
                        Text(OnboardingText.ready).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(A11yID.Onboarding.ready)
                    }
                    Text(WebLinks.deletedFilesNote).font(.callout).secondaryText().fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(A11yID.Onboarding.deletedFilesNote) // finding 133
                    HStack {
                        Spacer()
                        Button("Open in \(HostPlatform.current.fileAppName)") { model.openInFinder(a) }
                            .accessibilityIdentifier(A11yID.Onboarding.openInFinder)
                        Button("Done") { finish() }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent) // the default button, drawn as one (finding 146)
                            .accessibilityIdentifier(A11yID.Onboarding.done)
                    }
                }
            }
            #if os(macOS) || os(Linux)
            if added == nil {
                HStack {
                    Spacer()
                    Button("Cancel") { cancel() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier(A11yID.Onboarding.cancel)
                }
            }
            #endif
        }
        #if os(iOS)
        .toolbar {
            if added == nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }
                        .accessibilityIdentifier(A11yID.Onboarding.cancel)
                }
            }
        }
        #endif
        .formStyle(.grouped)
        #if os(macOS) || os(Linux)
        .frame(minWidth: 440, idealWidth: 480) // grows with larger text (finding 136)
        // Escape cancels even while a text field has focus (Mac re-test 113b: the Cancel button's
        // shortcut alone didn't close the window)
        .onExitCommand { if added == nil { cancel() } else { finish() } }
        #endif
        .onAppear { if !seeded { prefill(model.signInAccount) } }
        // at "Seafile is ready" no field holds focus, so Return and Escape reached nothing (finding 146)
        #if os(macOS) || os(Linux)
        .onChange(of: added != nil) { _, ready in ready ? installDoneKeys() : removeDoneKeys() }
        .onDisappear { removeDoneKeys() }
        #endif
        .onChange(of: model.signInRequest) { _, _ in prefill(model.signInAccount) }
        // plain http only after the secure address failed, as a warning (finding 112)
        .confirmationDialog(OnboardingText.insecureTitle, isPresented: $offerPlainHTTP, titleVisibility: .visible) {
            Button(OnboardingText.insecureConfirm, role: .destructive) { connectInsecurely() }
                .accessibilityIdentifier(A11yID.Onboarding.connectAnyway)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(OnboardingText.insecureMessage)
        }
    }

    @ViewBuilder func problemRow(_ place: Problem.Place) -> some View {
        if let p = problem, p.place == place {
            Label(p.message, systemImage: "exclamationmark.triangle.fill")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(A11yID.Onboarding.problem)
        }
    }

    var canSignIn: Bool { !username.isEmpty && !password.isEmpty && !busy }

    var serverHost: String { (try? AccountConfig.normalize(server, allowInsecureHTTP: true))?.host ?? "server" }

    /// Starts the form over: empty for a new account, pre-filled for signing in again (findings 90, 138).
    func prefill(_ a: AccountConfig?) {
        again = a
        summary = nil; added = nil; problem = nil; password = ""; otpCode = ""; needsOTP = false; trustDevice = true; offerSignInAgain = nil; busy = false
        showOptions = false; offerPlainHTTP = false
        guard let a else {
            server = ManagedConfiguration.serverURL() ?? ""
            alternate = ""; username = ""; name = ""; allowHTTP = false; allowHTTPAlternate = false
            deviceName = OnboardingView.defaultDeviceName()
            return
        }
        server = a.primaryURL.absoluteString
        alternate = a.alternateURL?.absoluteString ?? ""
        allowHTTP = a.allowInsecureHTTP
        allowHTTPAlternate = a.allowInsecureHTTPAlternate
        username = a.username
        name = a.displayName
        deviceName = a.deviceName
    }

    /// Runs one step at a time, so Cancel can stop it.
    func run(_ step: @escaping @MainActor () async -> Void) {
        work?.cancel()
        work = Task { await step() }
    }

    /// Cancel or Escape: stops a check or sign-in in progress (its requests are cancelled, and a sign-in
    /// that hadn't saved the account saves nothing: NewAccount rolls back on any error), clears the form and
    /// closes the window.
    private func closeSheet() {
        #if os(macOS) || os(Linux)
        dismissWindow(id: WindowID.onboarding)
        #elseif os(iOS)
        dismiss()
        #endif
    }

    func cancel() {
        work?.cancel(); work = nil
        model.signInAccount = nil
        prefill(nil)
        closeSheet()
    }

    #if os(macOS) || os(Linux)
    func installDoneKeys() {
        guard doneKeys == nil else { return }
        doneKeys = DoneKeyMonitor { finish() }
    }

    func removeDoneKeys() { doneKeys?.stop(); doneKeys = nil }
    #endif

    /// Done: notifications are asked for here, at the end of setup, never at launch (finding 109).
    func finish() {
        work = nil
        model.notifier.requestPermission()
        model.signInAccount = nil
        prefill(nil)
        closeSheet()
    }

    func account() throws -> AccountConfig {
        let p = try AccountConfig.normalize(server, allowInsecureHTTP: allowHTTP)
        let a = alternate.isEmpty ? nil : try AccountConfig.normalize(alternate, allowInsecureHTTP: allowHTTPAlternate)
        // signing in again keeps the account's id (its domain and token slot) (finding 90)
        let acct = AccountConfig(id: again?.id ?? UUID().uuidString.lowercased(), displayName: name, primaryURL: p, alternateURL: a, username: username,
                                 deviceName: deviceName, allowInsecureHTTP: allowHTTP,
                                 allowInsecureHTTPAlternate: a != nil && allowHTTPAlternate)
        try acct.validate()
        return acct
    }

    func check() async {
        busy = true; problem = nil
        defer { busy = false }
        do {
            summary = try await model.inspect(try account())
            AppModel.log.notice("server check: ok") // so a later sign-in and domain read in order (P1)
            if username.isEmpty { usernameFocused = true } else { passwordFocused = true }
        } catch {
            summary = nil
            AppModel.log.error("server check: \(Redact.code(error), privacy: .public)")
            if !allowHTTP && OnboardingText.offerPlainHTTP(typed: server, error: error) { offerPlainHTTP = true }
            // a host on the local network may be refused by macOS Local Network privacy (270): say where to allow it
            let host = serverHost
            let local = await Task.detached { LocalNetwork.mayBeLocal(host) }.value
            var shown: any Error = error
            // a name that doesn't resolve is never about the Local Network setting (P1); a connection that
            // failed to a local address is checked: only a localNetworkDenied path says it is (TN3179)
            let cause = SignInProblem.cause(error)
            if local, cause == .unreachable || cause == .refused, let url = try? account().primaryURL, await LocalNetworkCheck.denied(url) {
                shown = SeafileError.localNetworkDenied(host)
            }
            AppModel.log.notice("server check: \(SignInProblem.cause(shown).rawValue, privacy: .public)\(local ? " (the host may be on the local network)" : "", privacy: .public)")
            problem = Problem(place: .server, message: SignInProblem.message(shown, host: host, mayBeLocal: local))
        }
    }

    func connectInsecurely() {
        allowHTTP = true
        if !server.contains("://") { server = "http://" + server }
        else if server.lowercased().hasPrefix("https://") { server = "http://" + server.dropFirst("https://".count) }
        run { await check() }
    }

    func signIn(sso: Bool) async {
        busy = true; problem = nil
        defer { busy = false }
        do {
            let a = try account()
            let saved = try await model.finishSignIn(
                a,
                password: sso ? nil : password,
                otpCode: needsOTP ? otpCode : nil,
                trustDevice: needsOTP && trustDevice,
                again: again
            )
            password = ""
            otpCode = ""
            needsOTP = false
            added = saved // stay open: the domain starts off until it is turned on in System Settings (finding 73)
        } catch SeafileError.twoFactorRequired {
            needsOTP = true
            problem = Problem(place: .signIn, message: "Enter the 6-digit verification code from your authenticator app.")
        } catch let p as AddAccount.Problem {
            // nothing was signed in or saved (findings 99, 93b); the form stays open
            problem = Problem(place: .signIn, message: p.description)
            if case .alreadyAdded(_, let id, true) = p { offerSignInAgain = id }
        } catch {
            AppModel.log.error("sign in: \(Redact.code(error), privacy: .public)")
            problem = Problem(place: .signIn, message: SignInProblem.message(error, host: serverHost))
        }
    }
}

#if os(macOS) || os(Linux)
/// A local key monitor for the setup window only. VERIFY-ON-MAC (handoff VERIFY 76).
@MainActor final class DoneKeyMonitor {
    private var token: Any?

    init(done: @escaping @MainActor () -> Void) {
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard OnboardingKeys.meansDone(keyCode: event.keyCode), let w = event.window,
                  OnboardingKeys.isOnboardingWindow(identifier: w.identifier?.rawValue, title: w.title, sceneID: WindowID.onboarding)
            else { return event }
            done()
            return nil
        }
    }

    func stop() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }
}
#endif

#if DEBUG && canImport(SwiftUI)
#Preview("Set up – new account") { OnboardingView(model: PreviewData.empty()) }
#Preview("Set up – server checked (password and SSO)") {
    var seed = OnboardingView.Seed()
    seed.server = "files.example.org"
    seed.summary = .init(version: "11.0.5", method: .both, reachable: [URL(string: "https://files.example.org")!])
    return OnboardingView(model: PreviewData.empty(), seed: seed)
}
#Preview("Set up – server problem") {
    var seed = OnboardingView.Seed()
    seed.server = "files.exmaple.org"
    // the text the server check shows (OnboardingView.check): SignInProblem.message
    seed.problem = .init(place: .server, message: SignInProblem.message(URLError(.cannotFindHost), host: "files.exmaple.org", mayBeLocal: false))
    return OnboardingView(model: PreviewData.empty(), seed: seed)
}
#Preview("Set up – signing in") {
    var seed = OnboardingView.Seed()
    seed.server = "files.example.org"
    seed.summary = .init(version: "11.0.5", method: .both, reachable: [URL(string: "https://files.example.org")!])
    seed.busy = true
    return OnboardingView(model: PreviewData.empty(), seed: seed)
}
#Preview("Set up – done") {
    var seed = OnboardingView.Seed()
    seed.server = "files.example.org"
    seed.summary = .init(version: "11.0.5", method: .both, reachable: [URL(string: "https://files.example.org")!])
    seed.added = PreviewData.home
    return OnboardingView(model: PreviewData.needsSetup(), seed: seed)
}
#Preview("Set up – sign in again") {
    let model = PreviewData.trouble()
    model.signInAccount = PreviewData.lapsed
    return OnboardingView(model: model)
}
#endif
