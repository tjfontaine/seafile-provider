/// First run, "Add account…" (finding 89) and "Sign in…" for an account (finding 90, pre-filled from
/// `model.signInAccount`): server address, optional alternate address, then password or SSO.
struct OnboardingView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var server = ""
    @State private var alternate = ""
    @State private var name = "" // empty: DomainNaming picks "Seafile – <host>" (finding 89)
    @State private var username = ""
    @State private var password = ""
    @State private var deviceName = Host.current().localizedName ?? "Mac"
    @State private var allowHTTP = false
    @State private var allowHTTPAlternate = false
    @State private var summary: SignInFlow.ServerSummary?
    @State private var busy = false
    @State private var problem: String?
    @State private var added: AccountConfig?
    /// The account being signed in again (finding 90); nil for a new account.
    @State private var again: AccountConfig?
    /// Add account found a signed-out account for this server and user (finding 99).
    @State private var offerSignInAgain: String?

    var body: some View {
        Form {
            if let a = again {
                Text("Sign in again to \(a.displayName)").font(.headline)
                    .accessibilityIdentifier(A11yID.Onboarding.signInAgain(a.id))
            }
            Section("Server") {
                TextField("Address", text: $server, prompt: Text("seafile.example.org"))
                    .accessibilityIdentifier(A11yID.Onboarding.server)
                    .disabled(again != nil) // signing in again is for this account only (finding 90)
                TextField("Alternate address (optional)", text: $alternate, prompt: Text("e.g. a name that works over your VPN"))
                    .accessibilityIdentifier(A11yID.Onboarding.alternate)
                Toggle("Allow plain http for the address (not recommended)", isOn: $allowHTTP)
                    .accessibilityIdentifier(A11yID.Onboarding.allowHTTP)
                if !alternate.isEmpty {
                    Toggle("Allow plain http for the alternate address (not recommended)", isOn: $allowHTTPAlternate)
                        .accessibilityIdentifier(A11yID.Onboarding.allowHTTPAlternate)
                }
                Button("Check server") { Task { await check() } }.disabled(server.isEmpty || busy)
                    .accessibilityIdentifier(A11yID.Onboarding.checkServer)
                if let s = summary {
                    Text("Seafile \(s.version) · reachable at \(s.reachable.compactMap(\.host).joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier(A11yID.Onboarding.serverSummary)
                }
            }
            if let s = summary {
                Section("Account") {
                    if again == nil {
                        TextField("Name in Finder", text: $name, prompt: Text("automatic, e.g. Seafile – \(serverHost)"))
                            .accessibilityIdentifier(A11yID.Onboarding.name)
                        TextField("This Mac's name (used for kept copies)", text: $deviceName)
                            .accessibilityIdentifier(A11yID.Onboarding.deviceName)
                    }
                    TextField("Email or username", text: $username)
                        .accessibilityIdentifier(A11yID.Onboarding.username)
                        .disabled(again != nil) // signing in again is for this account only (finding 90)
                    if s.method != .sso {
                        SecureField("Password", text: $password)
                            .accessibilityIdentifier(A11yID.Onboarding.password)
                        Button("Sign in") { Task { await signIn(sso: false) } }.disabled(username.isEmpty || password.isEmpty || busy)
                            .accessibilityIdentifier(A11yID.Onboarding.signIn)
                    }
                    if s.method != .password {
                        Button("Sign in with single sign-on…") { Task { await signIn(sso: true) } }.disabled(busy)
                            .accessibilityIdentifier(A11yID.Onboarding.signInSSO)
                    }
                }
            }
            if let a = added {
                // after sign-in: the steps that are still the person's (findings 72, 73, 76)
                Section("Finish setting up") {
                    Toggle("Open Seafile at login (notices server changes)", isOn: Binding(
                        get: { model.startAtLogin }, set: { model.setStartAtLogin($0) }))
                        .accessibilityIdentifier(A11yID.Onboarding.startAtLogin)
                    ForEach(model.notices[a.id] ?? [], id: \.message) { n in
                        Text(n.message).font(.caption)
                            .accessibilityIdentifier(A11yID.Onboarding.notice(step: n.step.rawValue))
                        if let action = n.action, let title = n.button {
                            Button(title) { model.perform(action, account: a) }
                                .accessibilityIdentifier(A11yID.Onboarding.noticeButton(step: n.step.rawValue))
                        }
                    }
                    if (model.notices[a.id] ?? []).isEmpty {
                        Text("Seafile is ready in Finder.").font(.caption).accessibilityIdentifier(A11yID.Onboarding.ready)
                    }
                    if (model.notices[a.id] ?? []).isEmpty { Text("Seafile is ready in Finder.").font(.caption) }
                    Button("Done") { model.signInAccount = nil; dismissWindow(id: WindowID.onboarding) }
                        .accessibilityIdentifier(A11yID.Onboarding.done)
                }
            }
            if busy { ProgressView().accessibilityIdentifier(A11yID.Onboarding.busy) }
            if let problem {
                Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(A11yID.Onboarding.problem)
            }
            if let id = offerSignInAgain, let a = model.accounts.first(where: { $0.id == id }) {
                Button("Sign In Again") { offerSignInAgain = nil; model.showSignIn(a) }
                    .accessibilityIdentifier(A11yID.Onboarding.signInAgainOffer)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .padding()
        .onAppear { prefill(model.signInAccount) }
        .onChange(of: model.signInAccount) { _, a in prefill(a) }
    }

    var serverHost: String { (try? AccountConfig.normalize(server))?.host ?? "server" }

    /// Fills the form from the account being signed in again (finding 90), or clears it for a new one.
    func prefill(_ a: AccountConfig?) {
        guard a?.id != again?.id || a == nil else { return }
        again = a
        summary = nil; added = nil; problem = nil; password = ""; offerSignInAgain = nil
        guard let a else { server = ""; alternate = ""; username = ""; name = ""; return }
        server = a.primaryURL.absoluteString
        alternate = a.alternateURL?.absoluteString ?? ""
        allowHTTP = a.allowInsecureHTTP
        allowHTTPAlternate = a.allowInsecureHTTPAlternate
        username = a.username
        name = a.displayName
        deviceName = a.deviceName
    }

    func account() throws -> AccountConfig {
        let p = try AccountConfig.normalize(server, allowInsecureHTTP: allowHTTP)
        let a = alternate.isEmpty ? nil : try AccountConfig.normalize(alternate, allowInsecureHTTP: allowHTTPAlternate)
        // signing in again keeps the account's id (its domain and token slot); AccountMatch in finishSignIn
        // finds it by server and user too (finding 90)
        let acct = AccountConfig(id: again?.id ?? UUID().uuidString.lowercased(), displayName: name, primaryURL: p, alternateURL: a, username: username,
                                 deviceName: deviceName, allowInsecureHTTP: allowHTTP,
                                 allowInsecureHTTPAlternate: a != nil && allowHTTPAlternate)
        try acct.validate()
        return acct
    }

    func check() async {
        busy = true; problem = nil
        defer { busy = false }
        do { summary = try await model.inspect(try account()) }
        catch { problem = "Can't reach that server: \(Redact.error(error))"; summary = nil }
    }

    func signIn(sso: Bool) async {
        busy = true; problem = nil
        defer { busy = false }
        do {
            let a = try account()
            let saved = try await model.finishSignIn(a, password: sso ? nil : password, again: again)
            password = ""
            added = saved // stay open: the domain starts off until it is turned on in System Settings (finding 73)
        } catch let p as AddAccount.Problem {
            // nothing was signed in or saved (findings 99, 93b); the form stays open
            problem = p.description
            if case .alreadyAdded(_, let id, true) = p { offerSignInAgain = id }
        } catch let f as OnboardingFailure {
            problem = f.description
        } catch {
            problem = "Can't use these settings: \(Redact.error(error))"
        }
    }
}
