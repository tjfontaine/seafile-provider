import Foundation

/// Names for "keep both" copies that a person understands (ARCHITECTURE.md, D2):
/// `Budget (Sam's MacBook, 17 Dec 3.04 pm).numbers`. The server's version keeps the original name.
public struct ConflictNamer: Sendable {
    public var deviceName: String
    public var timeZone: TimeZone
    public var locale: Locale

    public init(deviceName: String, timeZone: TimeZone = .current, locale: Locale = Locale(identifier: "en_GB")) {
        self.deviceName = deviceName; self.timeZone = timeZone; self.locale = locale
    }

    /// Splits "a.tar.gz" -> ("a.tar", "gz"), ".profile" -> (".profile", nil), "Notes" -> ("Notes", nil).
    static func split(_ name: String) -> (String, String?) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex else { return (name, nil) }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }

    func stamp(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.day, .month, .hour, .minute], from: date)
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let h12 = (c.hour! + 11) % 12 + 1
        return "\(c.day!) \(months[c.month! - 1]) \(h12).\(String(format: "%02d", c.minute!)) \(c.hour! < 12 ? "am" : "pm")"
    }

    /// The copy's name; `taken` says whether a name already exists in the folder (adds " 2", " 3", ...).
    public func copyName(for name: String, at date: Date = Date(), taken: (String) -> Bool = { _ in false }) -> String {
        let (base, ext) = Self.split(name)
        let device = deviceName.replacingOccurrences(of: "/", with: "-")
        for n in 1...999 {
            let suffix = n == 1 ? "" : " \(n)"
            let candidate = "\(base) (\(device), \(stamp(date))\(suffix))" + (ext.map { "." + $0 } ?? "")
            if !taken(candidate) { return Self.fit(candidate, ext: ext) }
        }
        return Self.fit("\(base) (\(device), \(UUID().uuidString.prefix(8)))" + (ext.map { "." + $0 } ?? ""), ext: ext)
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
