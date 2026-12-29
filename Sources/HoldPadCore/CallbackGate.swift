import Foundation

/// Lets a callback run only while the gate is open, and lets the owner close it and WAIT until no callback is executing.
/// After `closeAndWait()` returns `true`, no callback body is running and none will ever start again.
///
/// Typical use: a system callback (event tap, touch consumer) wraps its body in `run`; shutdown calls `closeAndWait()`
/// before releasing anything the body touches.
public final class CallbackGate: @unchecked Sendable {
    private let cond = NSCondition()
    private var open = true
    private var inFlight = 0
    private static let key = "holdpad.callbackgate.depth"
    public init() {}

    public var isOpen: Bool { cond.lock(); defer { cond.unlock() }; return open }

    /// Runs `body` if the gate is open. Returns false (and does not run `body`) once closed.
    @discardableResult
    public func run(_ body: () -> Void) -> Bool {
        cond.lock()
        guard open else { cond.unlock(); return false }
        inFlight += 1
        cond.unlock()
        let dict = Thread.current.threadDictionary
        let depth = (dict[Self.key] as? Int) ?? 0
        dict[Self.key] = depth + 1
        body()
        dict[Self.key] = depth
        cond.lock()
        inFlight -= 1
        if inFlight == 0 { cond.broadcast() }
        cond.unlock()
        return true
    }

    /// Closes the gate, then waits (up to `timeout`) for callbacks in flight on *other* threads. If called from inside a
    /// callback body on this gate, it does not wait for itself. Returns false only if the wait timed out.
    @discardableResult
    public func closeAndWait(timeout: TimeInterval = 2) -> Bool {
        cond.lock(); defer { cond.unlock() }
        open = false
        let own = (Thread.current.threadDictionary[Self.key] as? Int) ?? 0
        let deadline = Date(timeIntervalSinceNow: timeout)
        while inFlight > own {
            if !cond.wait(until: deadline) { return inFlight <= own }
        }
        return true
    }
}
