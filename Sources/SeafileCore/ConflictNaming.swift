import Foundation

/// Names for "keep both" copies that a person understands (ARCHITECTURE.md, D2):
/// `Budget (Sam's MacBook, 17 Dec 15.04).numbers`. The server's version keeps the original name. The date
/// and time follow the person's region and 12/24-hour setting, with the year when it isn't this year
/// (finding 135); ":" becomes "." (Finder shows ":" as "/").
public struct ConflictNamer: Sendable {
    public var deviceName: String
    public var timeZone: TimeZone
    public var locale: Locale

    public init(deviceName: String, timeZone: TimeZone = .current, locale: Locale = .current) {
        self.deviceName = deviceName; self.timeZone = timeZone; self.locale = locale
    }

    /// Splits "a.tar.gz" -> ("a.tar", "gz"), ".profile" -> (".profile", nil), "Notes" -> ("Notes", nil).
    static func split(_ name: String) -> (String, String?) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex else { return (name, nil) }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }

    func stamp(_ date: Date, now: Date = Date()) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let sameYear = cal.component(.year, from: date) == cal.component(.year, from: now)
        func format(_ template: String) -> String {
            let f = DateFormatter()
            f.locale = locale; f.timeZone = timeZone; f.calendar = cal
            f.dateFormat = DateFormatter.dateFormat(fromTemplate: template, options: 0, locale: locale) ?? template
            return f.string(from: date)
        }
        let s = format(sameYear ? "dMMM" : "dMMMy") + " " + format("jmm")
        // no ":" (Finder shows it as "/"), no "/" (a path separator), plain spaces only
        return s.replacingOccurrences(of: ":", with: ".").replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: ",", with: "")
    }

    /// The copy's name; `taken` says whether a name already exists in the folder (adds " 2", " 3", ...).
    public func copyName(for name: String, at date: Date = Date(), now: Date = Date(), taken: (String) -> Bool = { _ in false }) -> String {
        let (base, ext) = Self.split(name)
        let device = deviceName.replacingOccurrences(of: "/", with: "-")
        for n in 1...999 {
            let suffix = n == 1 ? "" : " \(n)"
            let candidate = "\(base) (\(device), \(stamp(date, now: now))\(suffix))" + (ext.map { "." + $0 } ?? "")
            if !taken(candidate) { return Self.fit(candidate, ext: ext) }
        }
        return Self.fit("\(base) (\(device), \(UUID().uuidString.prefix(8)))" + (ext.map { "." + $0 } ?? ""), ext: ext)
    }

    /// Whether `candidate` is a keep-both name of `name`: the server's "base (n).ext" (n a number), or,
    /// with `device`, ours: "base (device, …).ext". Compared in NFC (finding 193).
    public static func isKeepBoth(_ candidate: String, of name: String, device: String?) -> Bool {
        let (base, ext) = split(nfc(name))
        let c = nfc(candidate), tail = ext.map { "." + $0 } ?? ""
        guard c.hasPrefix(base + " ("), c.hasSuffix(")" + tail) else { return false }
        let inner = c.dropFirst(base.count + 2).dropLast(tail.count + 1)
        if !inner.isEmpty, inner.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        if let device {
            let d = nfc(device.replacingOccurrences(of: "/", with: "-"))
            return inner.hasPrefix(d + ", ") && inner.count > d.count + 2
        }
        return false
    }

    /// Seafile limits names to 255 bytes; shorten the base, never the extension.
    static func fit(_ name: String, ext: String?) -> String {
        guard name.utf8.count > 255 else { return name }
        let tail = ext.map { "." + $0 } ?? ""
        var base = String(name.dropLast(tail.count))
        while (base + tail).utf8.count > 255 { base.removeFirst() }
        return base + tail
    }
}
