import Foundation
import Synchronization

/// Waits for `task` at most `limit`, and really returns then (finding 208). A task group can't do that:
/// it waits for every child at the end, and a child awaiting `task.value` is not interrupted by
/// cancelAll, so the group lasted as long as the task. nil: not finished in time, or the caller was
/// cancelled; `task` keeps running either way.
public func waitAtMost<T: Sendable>(_ limit: Duration, for task: Task<T, Never>) async -> T? {
    let once = OnceContinuation<T?>()
    return await withTaskCancellationHandler {
        await withCheckedContinuation { (c: CheckedContinuation<T?, Never>) in
            once.attach(c)
            let timer = Task { try? await Task.sleep(for: limit); once.resume(nil) }
            Task { let v = await task.value; timer.cancel(); once.resume(v) }
        }
    } onCancel: { once.resume(nil) }
}

/// A continuation resumed exactly once, whichever comes first; a resume before the continuation is
/// attached is kept and delivered when it is.
final class OnceContinuation<T: Sendable>: Sendable {
    private struct State { var c: CheckedContinuation<T, Never>?; var result: T?; var done = false }
    private let state = Mutex(State())

    func attach(_ c: CheckedContinuation<T, Never>) {
        let early: T? = state.withLock { s in
            if s.done { return s.result }
            s.c = c
            return nil
        }
        if let early { c.resume(returning: early) }
    }

    func resume(_ value: T) {
        let c: CheckedContinuation<T, Never>? = state.withLock { s in
            if s.done { return nil }
            s.done = true
            if let c = s.c { s.c = nil; return c }
            s.result = value
            return nil
        }
        c?.resume(returning: value)
    }
}

/// One shared value per key in a process, counted by its users (finding 213). The system can make a new
/// extension instance for a domain while the last one is still being torn down (our teardown runs after
/// invalidate returns), and two engines on one state database and one staging folder deleted each
/// other's staged files. Users of a key share one value; the last to leave closes it, and a value made
/// for the key while that runs gets the close task to wait for first.
public final class SharedByKey<Value: Sendable>: Sendable {
    private struct Slot { var value: Value; var users: Int }
    private struct State { var slots: [String: Slot] = [:]; var closing: [String: Task<Void, Never>] = [:] }
    private let state = Mutex(State())

    public init() {}

    /// The value for `key`, made by `make` if none is in use. `make` gets the close of the previous value
    /// for this key, still running, or nil.
    public func acquire(_ key: String, make: (_ previousClose: Task<Void, Never>?) -> Value) -> Value {
        state.withLock { s in
            if var slot = s.slots[key] {
                slot.users += 1
                s.slots[key] = slot
                return slot.value
            }
            let v = make(s.closing[key])
            s.slots[key] = Slot(value: v, users: 1)
            return v
        }
    }

    /// One user is done. The last one closes the value; a later acquire of the key waits for that close.
    public func release(_ key: String, close: @escaping @Sendable (Value) async -> Void) {
        state.withLock { s in
            guard var slot = s.slots[key] else { return }
            slot.users -= 1
            if slot.users > 0 { s.slots[key] = slot; return }
            s.slots[key] = nil
            let before = s.closing[key]
            let v = slot.value
            s.closing[key] = Task { await before?.value; await close(v) }
        }
    }

    /// Users of `key` now (tests, diagnostics).
    public func users(_ key: String) -> Int { state.withLock { $0.slots[key]?.users ?? 0 } }
}
