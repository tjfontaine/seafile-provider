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
    static let search = "search"
    static let activity = "activity"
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

/// Ocean Drive brand mark for welcome states and onboarding headers (both macOS and iOS).
struct BrandBadge: View {
    var size: CGFloat = 56

    var body: some View {
        let radius = size * 0.24
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.56, blue: 0.59),
                            Color(red: 0.09, green: 0.27, blue: 0.59),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color.white.mix(with: .clear, by: 0.76), lineWidth: 1)
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .shadow(color: Color(red: 0.09, green: 0.27, blue: 0.59).mix(with: .clear, by: 0.72), radius: size * 0.14, x: 0, y: size * 0.08)
        .accessibilityHidden(true)
    }
}

/// Soft-tinted circular SF Symbol badge that respects Increase Contrast and Reduce Motion.
struct StatusIconBadge: View {
    let symbol: String
    let tint: StatusTint
    var size: CGFloat = 34
    var rotating: Bool = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color = tint.color(contrast)
        ZStack {
            Circle()
                .fill(color.mix(with: .clear, by: contrast == .increased ? 0.78 : 0.86))
            if contrast == .increased {
                Circle().strokeBorder(color.mix(with: .clear, by: 0.55), lineWidth: 1)
            }
            Image(systemName: symbol)
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(color)
                .symbolEffect(.rotate, isActive: rotating && !reduceMotion)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Deterministic monogram avatar for an account with a live status indicator dot.
struct AccountAvatar: View {
    let name: String
    let symbol: String
    let tint: StatusTint
    var size: CGFloat = 36
    var selected: Bool = false
    @Environment(\.colorSchemeContrast) private var contrast

    private static let palette: [Color] = [
        Color(red: 0.08, green: 0.56, blue: 0.59), // ocean teal
        Color(red: 0.15, green: 0.44, blue: 0.85), // cobalt
        Color(red: 0.35, green: 0.34, blue: 0.84), // indigo
        Color(red: 0.09, green: 0.63, blue: 0.52), // mint teal
        Color(red: 0.20, green: 0.52, blue: 0.72), // slate blue
        Color(red: 0.50, green: 0.32, blue: 0.78), // plum
    ]

    private var accentColor: Color {
        var hash: UInt64 = 5381
        for b in name.utf8 {
            hash = ((hash &<< 5) &+ hash) &+ UInt64(b)
        }
        return Self.palette[Int(hash % UInt64(Self.palette.count))]
    }

    private var initial: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "S" }
        return String(first).uppercased()
    }

    private var ringColor: Color {
        if selected { return .accentColor }
        #if os(iOS)
        return Color(.secondarySystemGroupedBackground)
        #else
        return Color(nsColor: .windowBackgroundColor)
        #endif
    }

    var body: some View {
        let dotSize = max(13, round(size * 0.40))
        let statusColor = tint.color(contrast)
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Circle()
                    .fill(selected
                          ? Color.white.mix(with: .clear, by: 0.76)
                          : accentColor.mix(with: .clear, by: contrast == .increased ? 0.74 : 0.84))
                if contrast == .increased || selected {
                    Circle().strokeBorder(
                        selected ? Color.white.mix(with: .clear, by: 0.55) : accentColor.mix(with: .clear, by: 0.45),
                        lineWidth: 1
                    )
                }
                Text(initial)
                    .font(.system(size: size * 0.44, weight: .bold, design: .rounded))
                    .foregroundStyle(selected ? .white : accentColor)
            }
            .frame(width: size, height: size)

            ZStack {
                Circle().fill(ringColor)
                Image(systemName: symbol)
                    .font(.system(size: dotSize * 0.72, weight: .bold))
                    .foregroundStyle(selected ? .white : statusColor)
            }
            .frame(width: dotSize, height: dotSize)
            .offset(x: 2, y: 2)
        }
        .accessibilityHidden(true)
    }
}
