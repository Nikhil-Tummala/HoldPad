import Foundation
import Testing
@testable import PoCCore

// Phase 4C-1: concurrent emergency revocation and tap failure. AUTOMATED (real threads, the REAL lock-free state and the REAL C
// tap-callback function) but SIMULATED with respect to the system: no event tap of any kind exists here.
//
// Method (no timing assumptions): a "reader" thread plays the tap callback in a tight loop. Each call takes a sequence number from a
// short lock BEFORE the call. A "killer" performs a safety action; once it has RETURNED it reads the sequence counter (K). Any call
// numbered > K took its number after the killer returned, so it started after the action completed and MUST NOT drop. Calls numbered
// <= K may legitimately have been in flight.

private func uptimeNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

private func token() -> LiveAuthorization {
    var p = PermissionState(); p.preflight(inputMonitoring: true, accessibilityTrusted: true); p.activeTapCreated(success: true)
    return LiveAuthorization.make(permission: p, monitorHealthy: true, simulatedAccessibility: false, tapReady: true)!
}

private final class Sequencer: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0, lastDrop = 0, dropCount = 0, callCount = 0
    private var stopFlag = false
    func next() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; callCount += 1; return n }
    func mark() -> Int { lock.lock(); defer { lock.unlock() }; return n }
    func recordDrop(_ seq: Int) { lock.lock(); lastDrop = max(lastDrop, seq); dropCount += 1; lock.unlock() }
    var snapshot: (lastDrop: Int, drops: Int, calls: Int) { lock.lock(); defer { lock.unlock() }; return (lastDrop, dropCount, callCount) }
    var stopped: Bool { lock.lock(); defer { lock.unlock() }; return stopFlag }
    func stop() { lock.lock(); stopFlag = true; lock.unlock() }
}

private func spawn(_ body: @escaping @Sendable () -> Void) -> DispatchSemaphore {
    let done = DispatchSemaphore(value: 0)
    let t = Thread { body(); done.signal() }
    t.stackSize = 1 << 20
    t.start()
    return done
}

private enum Kill: CaseIterable {
    case emergency, monitorLost, deauthorize, revoke, tapTimeout, tapUserInput, emergencyAndTapFailureConcurrently, everythingConcurrently
}

private func perform(_ k: Kill, _ s: SuppressionState, _ ctx: TapContextHandle) {
    switch k {
    case .emergency: s.latchEmergency()
    case .monitorLost: s.setMonitorHealthy(false)
    case .deauthorize: s.deauthorizeLive()
    case .revoke: s.revoke()
    case .tapTimeout: _ = ctx.shouldDrop(typeRaw: TapContextHandle.disabledByTimeoutType, nowNs: uptimeNs())
    case .tapUserInput: _ = ctx.shouldDrop(typeRaw: TapContextHandle.disabledByUserInputType, nowNs: uptimeNs())
    case .emergencyAndTapFailureConcurrently:
        let a = spawn { s.latchEmergency() }
        let b = spawn { _ = ctx.shouldDrop(typeRaw: TapContextHandle.disabledByTimeoutType, nowNs: uptimeNs()) }
        a.wait(); b.wait()
    case .everythingConcurrently:
        let a = spawn { s.latchEmergency() }
        let b = spawn { _ = ctx.shouldDrop(typeRaw: TapContextHandle.disabledByUserInputType, nowNs: uptimeNs()) }
        let c = spawn { s.setMonitorHealthy(false) }
        let d = spawn { s.deauthorizeLive() }
        a.wait(); b.wait(); c.wait(); d.wait()
    }
}

@Suite struct LiveTapConcurrencyTests {
    @Test func noDropStartsAfterAnyRevocationHasReturned_forEveryKindOfKillerAndTheirConcurrentCombinations() {
        for round in 0..<(Kill.allCases.count * 60) {
            let kind = Kill.allCases[round % Kill.allCases.count]
            let s = SuppressionState(monitorHealthy: true)
            s.authorizeLive(token())
            let ctx = s.makeTapContext()
            let g = s.begin(expectedEpoch: s.epoch(), startNs: uptimeNs())
            #expect(g != 0)
            let seq = Sequencer()
            let reader = spawn { while !seq.stopped { let n = seq.next(); if ctx.shouldDrop(typeRaw: 5, nowNs: uptimeNs()) { seq.recordDrop(n) } } }
            while seq.snapshot.calls < 50 { sched_yield() }                    // the callback is demonstrably dropping before the kill
            perform(kind, s, ctx)
            let k = seq.mark()
            while seq.snapshot.calls < k + 300 { sched_yield() }               // and keeps being exercised well after it
            seq.stop(); reader.wait()
            let r = seq.snapshot
            #expect(r.drops > 0, "round \(round) \(kind): the callback never dropped before the kill, the test proved nothing")
            #expect(r.lastDrop <= k, "round \(round) \(kind): a drop STARTED after the kill returned (last drop #\(r.lastDrop), kill returned at #\(k))")
            #expect(!s.decide(nowNs: uptimeNs()).drops)
        }
    }

    @Test func theTapFailureFlagIsSetWhateverElseHappensAndNeverClearedByTheCallback() {
        for kind in [Kill.tapTimeout, .tapUserInput, .emergencyAndTapFailureConcurrently, .everythingConcurrently] {
            let s = SuppressionState(monitorHealthy: true); s.authorizeLive(token())
            let ctx = s.makeTapContext()
            _ = s.begin(expectedEpoch: s.epoch(), startNs: uptimeNs())
            perform(kind, s, ctx)
            #expect(ctx.failureFlags != 0, "\(kind)")
            for _ in 0..<100 { _ = ctx.shouldDrop(typeRaw: 5, nowNs: uptimeNs()) }
            #expect(ctx.failureFlags != 0, "\(kind): events must not clear the failure")
            #expect(!s.liveAuthorized, "\(kind): the tap must stay deauthorised after its own failure")
            ctx.clearFailure()
            #expect(ctx.failureFlags == 0 && !s.liveAuthorized, "\(kind): clearing the flag is bookkeeping only; it never re-authorises")
        }
    }

    @Test func noClaimBeginsAfterTheEmergencyLatchOrMonitorLossReturned_andAFreshEpochAfterRecoveryBeginsAgain() {
        for lose in [true, false] {
            for _ in 0..<80 {
                let s = SuppressionState(monitorHealthy: true)
                let seq = Sequencer()
                let engine = spawn {
                    while !seq.stopped {
                        let n = seq.next()
                        let e = s.epoch()
                        if s.begin(expectedEpoch: e, startNs: uptimeNs()) != 0 { seq.recordDrop(n); s.revoke() }   // "drop" = a claim began
                    }
                }
                while seq.snapshot.drops < 10 { sched_yield() }
                if lose { s.setMonitorHealthy(false) } else { s.latchEmergency() }
                let k = seq.mark()
                while seq.snapshot.calls < k + 300 { sched_yield() }
                seq.stop(); engine.wait()
                let r = seq.snapshot
                #expect(r.lastDrop <= k, "a claim began after the \(lose ? "monitor loss" : "emergency latch") had returned")
                #expect(s.begin(expectedEpoch: s.epoch(), startNs: uptimeNs()) == 0)
                if lose { s.setMonitorHealthy(true) } else { s.clearEmergency() }
                #expect(s.begin(expectedEpoch: s.epoch(), startNs: uptimeNs()) != 0, "recovery must allow a NEW claim from a fresh epoch")
            }
        }
    }

    @Test func aBeginRacingAnEmergencyOrMonitorLossNeverLeavesALiveClaimBehind() {
        for lose in [true, false] {
            for _ in 0..<400 {
                let s = SuppressionState(monitorHealthy: true); s.authorizeLive(token())
                let e = s.epoch()
                let go = DispatchSemaphore(value: 0)
                let beginner = spawn { go.wait(); _ = s.begin(expectedEpoch: e, startNs: uptimeNs()) }
                let killer = spawn { go.wait(); if lose { s.setMonitorHealthy(false) } else { s.latchEmergency() } }
                go.signal(); go.signal()
                beginner.wait(); killer.wait()
                #expect(!s.decide(nowNs: uptimeNs()).drops, "a claim survived the kill")
                #expect(s.currentGeneration == 0)
            }
        }
    }

    @Test func callbackCountersStayExactUnderConcurrentCallers() {
        let s = SuppressionState(monitorHealthy: true); s.authorizeLive(token())
        let ctx = s.makeTapContext()
        _ = s.begin(expectedEpoch: s.epoch(), startNs: uptimeNs())
        let seqs = (0..<3).map { _ in Sequencer() }
        let done = seqs.map { q in spawn { for i in 0..<20_000 { let n = q.next(); if ctx.shouldDrop(typeRaw: i % 2 == 0 ? 5 : 10, nowNs: uptimeNs()) { q.recordDrop(n) } } } }
        done.forEach { $0.wait() }
        let total = seqs.reduce(0) { $0 + $1.snapshot.calls }, drops = seqs.reduce(0) { $0 + $1.snapshot.drops }
        #expect(ctx.eventsSeen == UInt64(total) && ctx.eventsDropped == UInt64(drops))
        #expect(drops <= total / 2, "only pointer-motion calls (half of them) may ever drop")
    }
}
