import Foundation

/// A thread running a CFRunLoop with a tested start/stop lifecycle — the home of every event-tap thread.
///
/// * `setup` runs ON the worker thread (create the tap / source, add it to the run loop). If it returns false the worker is dead
///   and `teardown` is NOT called (setup cleans up after itself).
/// * `teardown` runs ON the worker thread, EXACTLY ONCE, after the run loop has stopped and only if `setup` succeeded. That is
///   where every resource the callbacks touch is released, so it can never be freed under a running callback.
/// * Callbacks must run inside `gate.run { … }`. `stop` closes the gate and waits for an in-flight callback.
/// * `stop` is idempotent and safe against a concurrent `start`, from several threads, and from inside a callback.
public final class RunLoopWorker: @unchecked Sendable {
    private enum State { case idle, starting, running, stopped }

    public let gate = CallbackGate()
    private let name: String
    private let setup: @Sendable (CFRunLoop) -> Bool
    private let teardown: @Sendable () -> Void
    private let lock = NSLock()
    private var state: State = .idle
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private let fin = NSCondition()
    private var finished = false

    public init(name: String, setup: @escaping @Sendable (CFRunLoop) -> Bool, teardown: @escaping @Sendable () -> Void) {
        self.name = name; self.setup = setup; self.teardown = teardown
    }

    private func markFinished() { fin.lock(); finished = true; fin.broadcast(); fin.unlock() }
    private func waitFinished(_ timeout: TimeInterval) -> Bool {
        fin.lock(); defer { fin.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !finished { if !fin.wait(until: deadline) { return finished } }
        return true
    }

    /// True if the worker is running afterwards. Single-use: after `stop`, `start` returns false.
    public func start(timeout: TimeInterval = 2) -> Bool {
        lock.lock()
        guard state == .idle else { let ok = state == .running; lock.unlock(); return ok }
        state = .starting
        lock.unlock()

        let ready = DispatchSemaphore(value: 0)
        let ok = BoolBox()
        let t = Thread { [self] in
            let rl: CFRunLoop = CFRunLoopGetCurrent()
            // A run loop with no sources returns at once; a timer far in the future keeps it alive until it is stopped.
            let keepAlive = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 1e9, 0, 0, 0) { _ in }
            CFRunLoopAddTimer(rl, keepAlive, .commonModes)
            let good = setup(rl)
            lock.lock()
            if !good {
                state = .stopped; lock.unlock()
                CFRunLoopRemoveTimer(rl, keepAlive, .commonModes)
                markFinished(); ok.set(false); ready.signal(); return
            }
            if state != .starting {                         // stop() won the race against start()
                lock.unlock()
                teardown()
                CFRunLoopRemoveTimer(rl, keepAlive, .commonModes)
                markFinished(); ok.set(false); ready.signal(); return
            }
            runLoop = rl; state = .running
            lock.unlock()
            ok.set(true); ready.signal()
            CFRunLoopRun()                                   // returns when stop() queues CFRunLoopStop
            teardown()
            CFRunLoopRemoveTimer(rl, keepAlive, .commonModes)
            markFinished()
        }
        t.name = name; t.qualityOfService = .userInteractive
        lock.lock(); thread = t; lock.unlock()
        t.start()
        if ready.wait(timeout: .now() + timeout) == .timedOut { return false }
        return ok.get()
    }

    @discardableResult
    public func stop(timeout: TimeInterval = 2) -> StopResult {
        lock.lock()
        let previous = state
        state = .stopped
        let rl = runLoop, t = thread
        lock.unlock()

        if previous == .idle { markFinished(); _ = gate.closeAndWait(timeout: 0); return .clean }   // never started: no callback can exist
        let drained = gate.closeAndWait(timeout: timeout)
        if previous == .running, let rl {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
            CFRunLoopWakeUp(rl)
        }
        if Thread.current === t { return .cleanupDeferred }          // nested: the thread cannot join itself
        let joined = waitFinished(timeout)
        return (drained && joined) ? .clean : .timedOut
    }
}

private final class BoolBox: @unchecked Sendable {
    private let l = NSLock(); private var v = false
    func set(_ x: Bool) { l.lock(); v = x; l.unlock() }
    func get() -> Bool { l.lock(); defer { l.unlock() }; return v }
}
