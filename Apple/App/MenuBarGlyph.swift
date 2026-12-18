/// The menu bar item's glyph (findings 102, 103): our own composition, never Apple's iCloud symbols. The
/// base is a drive connected to a line (a server you sync with); each state but "up to date" adds a small
/// badge in the lower right, cut out of the base so it reads at 16 pt. The result is a template image, so
/// the system tints it for light, dark, tinted and Increase Contrast menu bars.
///
/// Placeholder until final art is supplied (a custom symbol exported from the SF Symbols app would
/// replace `base` and keep the badges). VERIFY-ON-MAC (handoff VERIFY 57): legibility of every state.
@MainActor
enum MenuBarGlyph {
    static let base = "externaldrive.connected.to.line.below"
    private static var cache: [MenuBarState: NSImage] = [:]

    static func image(_ state: MenuBarState) -> NSImage {
        if let i = cache[state] { return i }
        let i = draw(state)
        cache[state] = i
        return i
    }

    private static func draw(_ state: MenuBarState) -> NSImage {
        let size = NSSize(width: 18, height: 16)
        let baseImage = NSImage(systemSymbolName: base, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
        let badgeImage = state.badgeSymbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold))
        let image = NSImage(size: size, flipped: false) { rect in
            baseImage?.draw(in: NSRect(x: 0, y: 1, width: 15, height: 14))
            if let badgeImage {
                let badge = NSRect(x: rect.width - 9, y: 0, width: 9, height: 9)
                // a clear ring around the badge, so it doesn't merge with the base glyph
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: badge.insetBy(dx: -1.5, dy: -1.5)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                badgeImage.draw(in: badge)
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
