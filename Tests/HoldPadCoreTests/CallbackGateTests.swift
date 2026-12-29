import Foundation
import Testing
@testable import HoldPadCore

// Regression tests for Phase 4C preparation, item 5: callback shutdown / in-flight handling (the primitive used by
// ModifierMonitor and TouchCapture).

private final class Flag: @unchecked Sendable {
    private let l = NSLock(); private var v = false
    func set() { l.lock(); v = true; l.unlock() }
    func get() -> Bool { l.lock(); defer { l.unlock() }; return v }
}
private final class Counter: @unchecked Sendable {
    private let l = NSLock(); private var n = 0, running = 0
    func enter() { l.lock(); n += 1; running += 1; l.unlock() }
    func leave() { l.lock(); running -= 1; l.unlock() }
    var total: Int { l.lock(); defer { l.unlock() }; return n }
    var inBody: Int { l.lock(); defer { l.unlock() }; return running }
}

@Suite struct CallbackGateTests {
    @Test func runsWhileOpenAndNeverAfterClose() {
        let g = CallbackGate(); let c = Counter()
        #expect(g.run { c.enter(); c.leave() } && c.total == 1)
        #expect(g.closeAndWait() && !g.isOpen)
        #expect(!g.run { c.enter(); c.leave() } && c.total == 1)
        #expect(g.closeAndWait())                                          // idempotent
    }

    @Test func closeWaitsForAnInFlightCallbackToFinish() {
        let g = CallbackGate()
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), closed = DispatchSemaphore(value: 0)
        let bodyDone = Flag(), closeReturned = Flag()
        Thread { g.run { started.signal(); release.wait(); bodyDone.set() } }.start()
        started.wait()
        Thread { g.closeAndWait(); closeReturned.set(); closed.signal() }.start()
        Thread.sleep(forTimeInterval: 0.15)
        #expect(!closeReturned.get(), "closeAndWait returned while a callback was still running")
        release.signal()
        closed.wait()
        #expect(bodyDone.get() && closeReturned.get())
    }

    @Test func noCallbackStartsOrRunsAfterCloseReturns() {
        let g = CallbackGate(); let c = Counter(); let stop = Flag()
        for _ in 0..<4 {
            Thread { while !stop.get() { g.run { c.enter(); Thread.sleep(forTimeInterval: 0.0002); c.leave() } } }.start()
        }
        Thread.sleep(forTimeInterval: 0.05)
        #expect(g.closeAndWait())
        #expect(c.inBody == 0, "a callback body was still running after closeAndWait returned")
        let atClose = c.total
        Thread.sleep(forTimeInterval: 0.08)
        #expect(c.total == atClose, "a callback started after closeAndWait returned")
        stop.set()
    }

    @Test func closingFromInsideACallbackDoesNotDeadlock() {
        let g = CallbackGate(); let result = Flag()
        g.run { if g.closeAndWait(timeout: 0.5) { result.set() } }
        #expect(result.get() && !g.isOpen)
        #expect(!g.run {})
    }

    @Test func aStuckCallbackMakesCloseTimeOutInsteadOfHangingForever() {
        let g = CallbackGate()
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        Thread { g.run { started.signal(); release.wait() } }.start()
        started.wait()
        #expect(!g.closeAndWait(timeout: 0.1))
        release.signal()
        #expect(g.closeAndWait(timeout: 1))
    }
}
