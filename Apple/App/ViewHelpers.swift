/// Shared SwiftUI helpers compiled on both macOS and iOS targets.

/// Opens an external URL using the host platform's workspace/application API.
@MainActor
enum PlatformOpen {
    @discardableResult
    static func url(_ url: URL) -> Bool {
        #if os(macOS) || os(Linux)
        return NSWorkspace.shared.open(url)
        #elseif os(iOS)
        UIApplication.shared.open(url)
        return true
        #endif
    }

    static func reveal(_ url: URL) {
        #if os(macOS) || os(Linux)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #elseif os(iOS)
        UIApplication.shared.open(url)
        #endif
    }

    static func filesApp() {
        #if os(iOS)
        if let u = URL(string: "shareddocuments://") { UIApplication.shared.open(u) }
        #endif
    }
}

/// Shared window/tab identifiers used across macOS WindowRouter, iOS navigation, and Notifier.
enum WindowID {
    static let onboarding = "onboarding"
    static let needsALook = "needs-a-look"
    static let importFolder = "import"
    static let diagnostics = "diagnostics"
    static let settings = "settings"
}

/// Secondary text that turns primary under Increase Contrast (finding 149), read live from the
/// environment so a change in System Settings applies at once.
struct SecondaryText: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        content.foregroundStyle(contrast == .increased ? HierarchicalShapeStyle.primary : HierarchicalShapeStyle.secondary)
    }
}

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
    func secondaryText() -> some View { modifier(SecondaryText()) }
    func tinted(_ tint: StatusTint) -> some View { modifier(Tinted(tint: tint)) }

    @ViewBuilder
    func checkboxStyleIfMac() -> some View {
        #if os(macOS) || os(Linux)
        self.toggleStyle(.checkbox)
        #else
        self
        #endif
    }

    @ViewBuilder
    func urlInputIfIOS() -> some View {
        #if os(iOS)
        self.keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        self
        #endif
    }

    @ViewBuilder
    func usernameInputIfIOS() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        #else
        self
        #endif
    }
}
