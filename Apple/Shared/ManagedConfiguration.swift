import Foundation

/// Reads MDM Managed App Configuration from `UserDefaults`.
///
/// On iOS/iPadOS (and macOS apps deployed with Managed App Configuration), MDM delivers
/// settings under the `com.apple.configuration.managed` dictionary (`ServerURL`).
/// On macOS, MDM configuration profiles can also set a top-level `ManagedServerURL`
/// preference key in the app's domain.
public enum ManagedConfiguration {
    public static let managedDictionaryKey = "com.apple.configuration.managed"
    public static let managedServerURLKey = "ManagedServerURL"
    public static let serverURLKey = "ServerURL"

    /// Returns the MDM-configured default server URL, trimmed of surrounding whitespace,
    /// or `nil` if none is configured or the value is blank.
    ///
    /// Checks `com.apple.configuration.managed["ServerURL"]` first, then falls back to
    /// the top-level `ManagedServerURL` preference key.
    public static func serverURL(defaults: UserDefaults = .standard) -> String? {
        if let managed = defaults.dictionary(forKey: managedDictionaryKey),
           let raw = managed[serverURLKey] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let raw = defaults.string(forKey: managedServerURLKey) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }
}
