/// Shows Seafile's SSO page in a system browser sheet. Seafile's client SSO doesn't redirect to an app
/// scheme: the app polls the server (SignInFlow) and closes this session when the token arrives.
///
/// `ASWebAuthenticationSession(url:callback:completionHandler:)` with `.customScheme` (macOS 14.4+, per Apple docs).
/// The scheme is never called back, so the session ends by `cancel()` from the poller or by the person.
/// VERIFY-ON-MAC: that `cancel()` closes the sheet cleanly and the IdP session is reused.
@MainActor
final class SSOSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func open(_ url: URL) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let s = ASWebAuthenticationSession(url: url, callback: .customScheme("seafile-provider")) { @Sendable _, _ in c.resume() } // AuthenticationServices calls this off the main queue
            s.presentationContextProvider = self
            s.prefersEphemeralWebBrowserSession = false // reuse the browser's identity-provider session
            session = s
            if !s.start() { c.resume() }
        }
    }

    func close() { session?.cancel(); session = nil }

    // The protocol is @MainActor (Apple docs), like this class.
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(macOS) || os(Linux)
        return NSApplication.shared.keyWindow ?? NSWindow()
        #elseif os(iOS)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let window = active?.windows.first(where: \.isKeyWindow) ?? active?.windows.first { return window }
        guard let active else { preconditionFailure("No UIWindowScene available for SSO presentation") }
        return UIWindow(windowScene: active)
        #endif
    }
}
