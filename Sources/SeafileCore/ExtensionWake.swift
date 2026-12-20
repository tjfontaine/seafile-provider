import Foundation

/// When the app wakes an account's extension. Writes are journalled and the system is told they're done
/// before the upload finishes, so the system doesn't know a write is still waiting: if the extension
/// exits mid-upload (seen on the Mac: the app's launch restarted it, its recovery was cancelled 3 s later
/// and it exited), nothing starts it again. The upload waited on the Mac until something else signalled
/// the domain, and the update gate stayed shut. A running extension writes its status at least every
/// 15 s, so waiting writes with an older status mean no extension is working on them. Signalling the
/// working set starts it, and its start recovers the journal.
public enum ExtensionWake {
    /// A status older than this, with writes waiting, means no extension is running (it writes every 15 s).
    public static let staleAfter: TimeInterval = 60
    /// At most one wake per account in this time: a wake that didn't help isn't repeated in a loop.
    public static let retryAfter: TimeInterval = 120

    public static func shouldWake(_ s: StatusSnapshot?, now: Date, lastWake: Date?) -> Bool {
        guard let s, s.pendingUploads > 0, s.state != .signedOut else { return false }
        guard now.timeIntervalSince(s.updated) > staleAfter else { return false }
        if let lastWake, now.timeIntervalSince(lastWake) < retryAfter { return false }
        return true
    }
}
