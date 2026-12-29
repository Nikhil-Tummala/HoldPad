import Foundation
import Testing
@testable import HoldPadCore

// Lifecycle tests for RunLoopWorker (the home of every event-tap thread) using a plain CFRunLoopSource as the "tap".
// Review finding 3: concurrent start/stop, repeated stop, nested stop, timeouts, resources freed only after callbacks.

private final class Counter: @unchecked Sendable {
    private let l = NSLock(); private var v = 0
    func inc() { l.lock(); v += 1; l.unlock() }
    var value: Int { l.lock(); defer { l.unlock() }; return v }
}
private final class Flag: @unchecked Sendable {
    private let l = NSLock(); private var v = false
    func set() { l.lock(); v = true; l.unlock() }
    func get() -> Bool { l.lock(); defer { l.unlock() }; return v }
}
private func waitUntil(_ timeout: TimeInterval = 2, _ cond: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: timeout)
    while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.002) }
    return cond()
}

/// A worker whose run loop contains one signalable source. `onFire` is the "callback body" and runs inside the worker's gate.
private final class Fixture: @unchecked Sendable {
    let setups = Counter(), teardowns = Counter(), fired = Counter()
    private let lock = NSLock()
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var _resourceAlive = true
    var onFire: @Sendable () -> Void = {}
    var worker: RunLoopWorker!
    private let setupOK: Bool

    init(setupOK: Bool = true, name: String = "test.worker") {
        self.setupOK = setupOK
        worker = RunLoopWorker(name: name,
                               setup: { [unowned self] rl in self.setup(rl) },
                               teardown: { [unowned self] in self.teardown() })
    }
    var resourceAlive: Bool { lock.lock(); defer { lock.unlock() }; return _resourceAlive }

    private func setup(_ rl: CFRunLoop) -> Bool {
        setups.inc()
        guard setupOK else { return false }
        var ctx = CFRunLoopSourceContext()
        ctx.info = Unmanaged.passUnretained(self).toOpaque()
        ctx.perform = { info in
            guard let info else { return }
            let f = Unmanaged<Fixture>.fromOpaque(info).takeUnretainedValue()
            f.worker.gate.run { f.fired.inc(); f.onFire() }
        }
        let src = CFRunLoopSourceCreate(nil, 0, &ctx)!
        CFRunLoopAddSource(rl, src, .commonModes)
        lock.lock(); source = src; runLoop = rl; lock.unlock()
        return true
    }
    private func teardown() {
        teardowns.inc()
        lock.lock(); _resourceAlive = false; if let s = source { CFRunLoopSourceInvalidate(s) }; lock.unlock()
    }
    func fire() {
        lock.lock(); let s = source, rl = runLoop; lock.unlock()
        if let s, let rl { CFRunLoopSourceSignal(s); CFRunLoopWakeUp(rl) }
    }
}

@Suite struct RunLoopWorkerTests {
    @Test func startRunsACallbackAndStopIsCleanAndTearsDownExactlyOnce() {
        let f = Fixture()
        #expect(f.worker.start())
        f.fire()
        #expect(waitUntil { f.fired.value == 1 })
        #expect(f.worker.stop() == .clean)
        #expect(f.setups.value == 1 && f.teardowns.value == 1)
        #expect(f.worker.stop() == .clean && f.teardowns.value == 1)                    // repeated stop: idempotent
    }

    @Test func stopBeforeStartIsCleanAndAStartAfterStopFailsWithoutSettingUp() {
        let f = Fixture()
        #expect(f.worker.stop() == .clean)
        #expect(!f.worker.start())
        #expect(f.setups.value == 0 && f.teardowns.value == 0)
    }

    @Test func aFailedSetupMeansNoTeardownAndAStillCleanStop() {
        let f = Fixture(setupOK: false)
        #expect(!f.worker.start())
        #expect(f.setups.value == 1 && f.teardowns.value == 0)
        #expect(f.worker.stop() == .clean && f.teardowns.value == 0)
    }

    @Test func startingTwiceDoesNotSetUpTwice() {
        let f = Fixture()
        #expect(f.worker.start() && f.worker.start())
        #expect(f.setups.value == 1)
        #expect(f.worker.stop() == .clean)
    }

    @Test func stoppingImmediatelyAfterStartNeverLeaksOrDoubleTearsDown() {
        for _ in 0..<150 {
            let f = Fixture()
            let started = f.worker.start()
            #expect(f.worker.stop() == .clean)
            #expect(f.teardowns.value == (started || f.setups.value == 1 ? f.setups.value : 0))
            #expect(f.teardowns.value <= 1)
        }
    }

    @Test func startRacingStopFromAnotherThreadAlwaysEndsCleanWithMatchingSetupAndTeardown() {
        for _ in 0..<100 {
            let f = Fixture()
            let done = DispatchSemaphore(value: 0)
            Thread { _ = f.worker.start(); done.signal() }.start()
            Thread { _ = f.worker.stop(); done.signal() }.start()
            done.wait(); done.wait()
            #expect(f.worker.stop() == .clean)
            #expect(f.teardowns.value == f.setups.value)                                 // whatever was set up was torn down, once
        }
    }

    @Test func concurrentStopsAllReturnCleanAndTearDownOnce() {
        let f = Fixture(); #expect(f.worker.start())
        let results = Counter(); let group = DispatchGroup()
        for _ in 0..<6 { DispatchQueue.global().async(group: group) { if f.worker.stop() == .clean { results.inc() } } }
        group.wait()
        #expect(results.value == 6 && f.teardowns.value == 1)
    }

    @Test func stopWaitsForAnInFlightCallbackAndNothingItUsesIsReleasedEarly() {
        let f = Fixture()
        let entered = DispatchSemaphore(value: 0)
        let sawResourceAliveAtEnd = Flag()
        f.onFire = { [unowned f] in entered.signal(); Thread.sleep(forTimeInterval: 0.2); if f.resourceAlive { sawResourceAliveAtEnd.set() } }
        #expect(f.worker.start()); f.fire(); entered.wait()
        let r = f.worker.stop()                                                         // callback is mid-flight for ~200 ms
        #expect(r == .clean)
        #expect(sawResourceAliveAtEnd.get(), "the callback saw its resource torn down while it was still running")
        #expect(f.teardowns.value == 1 && !f.resourceAlive)
    }

    @Test func noCallbackRunsOrStartsAfterStopReturns() {
        let f = Fixture(); #expect(f.worker.start())
        let stop = Flag()
        let firer = Thread { while !stop.get() { f.fire(); Thread.sleep(forTimeInterval: 0.0002) } }; firer.start()
        #expect(waitUntil { f.fired.value > 5 })
        #expect(f.worker.stop() == .clean)
        let atStop = f.fired.value
        Thread.sleep(forTimeInterval: 0.1)
        stop.set()
        #expect(f.fired.value == atStop)
    }

    @Test func stoppingFromInsideACallbackDoesNotDeadlockAndCleansUpAfterItReturns() {
        let f = Fixture()
        let nested = Box<StopResult?>(nil)
        f.onFire = { [unowned f] in nested.set(f.worker.stop(timeout: 0.5)) }
        #expect(f.worker.start()); f.fire()
        #expect(waitUntil { nested.get() != nil })
        #expect(nested.get() == .cleanupDeferred)
        #expect(waitUntil { f.teardowns.value == 1 })                                  // the worker thread finished its own cleanup
        #expect(f.worker.stop() == .clean && f.teardowns.value == 1)
    }

    @Test func aStuckCallbackMakesStopReportTimedOutWithoutReleasingAnything_thenCleansUpOnceItReturns() {
        let f = Fixture()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        f.onFire = { entered.signal(); release.wait() }
        #expect(f.worker.start()); f.fire(); entered.wait()
        let r = f.worker.stop(timeout: 0.15)
        #expect(r == .timedOut)
        #expect(f.teardowns.value == 0 && f.resourceAlive, "resources were released while a callback was still running")
        release.signal()
        #expect(waitUntil { f.teardowns.value == 1 })                                  // deferred cleanup ran after the callback returned
        #expect(f.worker.stop() == .clean && f.teardowns.value == 1)
    }

    @Test func closedGateMakesLateCallbacksNoOps() {
        let f = Fixture(); #expect(f.worker.start())
        #expect(f.worker.stop() == .clean)
        #expect(!f.worker.gate.run { f.fired.inc() })
        #expect(f.fired.value == 0)
    }
}

private final class Box<T>: @unchecked Sendable {
    private let l = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    func set(_ x: T) { l.lock(); v = x; l.unlock() }
    func get() -> T { l.lock(); defer { l.unlock() }; return v }
}
