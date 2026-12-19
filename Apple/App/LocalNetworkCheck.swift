#if !os(Linux)
import Network
#endif
import Foundation
import Synchronization

/// Whether macOS Local Network privacy is what refused a connection (P1 2026-12-19: a name that didn't
/// resolve showed the Local Network hint). URLSession has no error of its own for it. Apple, TN3179:
/// "There's no general API that returns whether the current process has local network access", but "If
/// your program doesn't have local network access, the connection enters the waiting state and the
/// current path lists an unsatisfied reason of localNetworkDenied." So: one NWConnection to the server's
/// address, a few seconds at most, and only that answer counts. Anything else (ready, failed, no answer
/// in time) is not a denial.
enum LocalNetworkCheck {
    nonisolated static func denied(_ url: URL, within seconds: Double = 3) async -> Bool {
        let c = NWConnection(to: .url(url), using: .tcp)
        let answered = Mutex(false)
        let result: Bool = await withCheckedContinuation { (k: CheckedContinuation<Bool, Never>) in
            @Sendable func finish(_ v: Bool) {
                guard answered.withLock({ let was = $0; $0 = true; return !was }) else { return }
                k.resume(returning: v)
            }
            c.stateUpdateHandler = { @Sendable state in
                switch state {
                case .waiting: finish(c.currentPath?.unsatisfiedReason == .localNetworkDenied)
                case .ready, .failed, .cancelled: finish(false)
                default: break
                }
            }
            c.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { @Sendable in finish(false) }
        }
        c.cancel()
        return result
    }
}
