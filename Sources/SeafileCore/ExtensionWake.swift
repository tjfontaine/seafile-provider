import Foundation

/// When the app wakes an account's extension. Some journalled writes are ones the system no longer waits
/// for: a large file's create or edit is answered before its upload finishes (UploadPolicy; before it,
/// every createItem stayed open until the upload ended), and a write whose call died with the extension
/// is still in the journal when the next start's recovery runs it. The system doesn't know
/// such a write is still waiting: if the extension exits mid-upload (seen on the Mac: the app's launch
/// restarted it, its recovery was cancelled 3 s later and it exited), nothing starts it again. The upload waited on the Mac until something else signalled
/// the domain, and the update gate stayed shut. A running extension writes its status at least every
/// 15 s, so waiting writes with an older status mean no extension is working on them. Signalling the
/// working set starts it, and its start recovers the journal.
public enum ExtensionWake {
    /// A status older than this, with writes waiting, means no extension is running (it writes every 15 s).
    public static let staleAfter: TimeInterval = 60
    /// At most one wake per account in this time: a wake that didn't help isn't repeated in a loop.
    public static let retryAfter: TimeInterval = 120

    /// While a detached chunk is waiting or in flight (ChunkFiles.inFlight): the extension was ended with
    /// an upload under way, and each launch moves it one chunk on, so it is woken sooner (a status older than
    /// 20 s, at most every 30 s). The extension exits again when idle; a wake costs one launch.
    public static let staleAfterInFlight: TimeInterval = 20
    public static let retryAfterInFlight: TimeInterval = 30

    public static func shouldWake(_ s: StatusSnapshot?, now: Date, lastWake: Date?, chunksInFlight: Bool = false) -> Bool {
        guard let s, s.pendingUploads > 0, s.state != .signedOut else { return false }
        guard now.timeIntervalSince(s.updated) > (chunksInFlight ? staleAfterInFlight : staleAfter) else { return false }
        if let lastWake, now.timeIntervalSince(lastWake) < (chunksInFlight ? retryAfterInFlight : retryAfter) { return false }
        return true
    }
}

/// Whether the system was told the server is unreachable and hasn't yet been told it's back. After
/// `serverUnreachable` the system pauses the domain's work until the extension calls
/// `signalErrorResolved` (Apple: NSFileProviderManager). We never did, so a first listing that failed
/// one second after sign-in (before Local Network access was allowed) left a 100 GB copy waiting, with
/// the extension idle and the menu saying Up to date (a trial Mac, 2026-12-20).
public struct UnreachableLatch: Sendable, Equatable {
    public private(set) var reported = false
    public init() {}
    /// An error of this kind went to the system.
    public mutating func reportedUnreachable() { reported = true }
    /// The server answered. True once per outage: then signal the error resolved.
    public mutating func serverAnswered() -> Bool {
        defer { reported = false }
        return reported
    }
}
