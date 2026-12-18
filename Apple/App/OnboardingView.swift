/// First run (and "add account"): server address, optional alternate address, then password or SSO.
struct OnboardingView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var server = ""
    @State private var alternate = ""
    @State private var name = "Seafile"
    @State private var username = ""
    @State private var password = ""
    @State private var deviceName = Host.current().localizedName ?? "Mac"
    @State private var allowHTTP = false
    @State private var allowHTTPAlternate = false
    @State private var summary: SignInFlow.ServerSummary?
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section("Server") {
                TextField("Address", text: $server, prompt: Text("seafile.example.org"))
                TextField("Alternate address (optional)", text: $alternate, prompt: Text("e.g. a name that works over your VPN"))
                Toggle("Allow plain http for the address (not recommended)", isOn: $allowHTTP)
                if !alternate.isEmpty {
                    Toggle("Allow plain http for the alternate address (not recommended)", isOn: $allowHTTPAlternate)
                }
                Button("Check server") { Task { await check() } }.disabled(server.isEmpty || busy)
                if let s = summary {
                    Text("Seafile \(s.version) · reachable at \(s.reachable.compactMap(\.host).joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let s = summary {
                Section("Account") {
                    TextField("Name in Finder", text: $name)
                    TextField("This Mac's name (used for kept copies)", text: $deviceName)
                    TextField("Email or username", text: $username)
                    if s.method != .sso {
                        SecureField("Password", text: $password)
                        Button("Sign in") { Task { await signIn(sso: false) } }.disabled(username.isEmpty || password.isEmpty || busy)
                    }
                    if s.method != .password {
                        Button("Sign in with single sign-on…") { Task { await signIn(sso: true) } }.disabled(busy)
                    }
                }
            }
            if busy { ProgressView() }
            if let problem { Text(problem).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .padding()
    }

    func account() throws -> AccountConfig {
        let p = try AccountConfig.normalize(server, allowInsecureHTTP: allowHTTP)
        let a = alternate.isEmpty ? nil : try AccountConfig.normalize(alternate, allowInsecureHTTP: allowHTTPAlternate)
        let acct = AccountConfig(displayName: name, primaryURL: p, alternateURL: a, username: username,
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
            try await model.finishSignIn(try account(), password: sso ? nil : password)
            password = ""
            dismissWindow(id: WindowID.onboarding)
        } catch {
            problem = "Sign-in failed: \(Redact.error(error))"
        }
    }
}
