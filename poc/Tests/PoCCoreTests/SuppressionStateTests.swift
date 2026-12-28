import Foundation
import Testing
@testable import PoCCore

// Deterministic tests of the lock-free state (CSuppressionState) the future tap callback reads. Review finding 4.

private let ms: UInt64 = 1_000_000
private let S: UInt64 = 1_000_000 * ms          // an arbitrary monotonic "start"

private final class Flag: @unchecked Sendable {
    private let l = NSLock(); private var v = false
    func set() { l.lock(); v = true; l.unlock() }
    func get() -> Bool { l.lock(); defer { l.unlock() }; return v }
}
private final class Tally: @unchecked Sendable {
    private let l = NSLock(); private var n = 0
    func inc() { l.lock(); n += 1; l.unlock() }
    var value: Int { l.lock(); defer { l.unlock() }; return n }
}

@Suite struct SuppressionStateTests {
    private func claim(_ s: SuppressionState, at t: UInt64 = S) -> UInt64 { s.begin(expectedEpoch: s.epoch(), startNs: t) }

    @Test func constantsAreTheDocumentedOnes() {
        #expect(SuppressionState.hardCapNs == 5_000_000_000)
        #expect(SuppressionState.softWindowNs == 150_000_000)
    }

    @Test func noClaimPassesAndAClaimDropsUntilItsSoftWindowEnds() {
        let s = SuppressionState(monitorHealthy: true)
        #expect(s.decide(nowNs: S) == .passNoClaim)
        let g = claim(s)
        #expect(g != 0 && s.decide(nowNs: S + ms).drops)
        #expect(s.decide(nowNs: S + 150 * ms).drops)                      // exactly at the window: still inside
        #expect(s.decide(nowNs: S + 150 * ms + 1) == .passSoftExpired)
    }

    @Test func theHardDeadlineIsImmutableHeartbeatsCannotExtendIt() {
        let s = SuppressionState(monitorHealthy: true); let g = claim(s)
        var t = S
        while t + 100 * ms < S + 4_950 * ms { t += 100 * ms; #expect(s.heartbeat(gen: g, nowNs: t)) }   // heartbeats right up to 4.9 s
        #expect(s.decide(nowNs: S + 4_999 * ms).drops)
        #expect(s.decide(nowNs: S + 5_000 * ms) == .passHardExpired)       // a fresh heartbeat at 4.9 s does not move the cap
        #expect(!s.heartbeat(gen: g, nowNs: S + 5_000 * ms))               // and the cap revokes the claim
        #expect(s.currentGeneration == 0 && s.decide(nowNs: S + 5_001 * ms) == .passNoClaim)
    }

    @Test func theSoftDeadlineNeverExtendsBeyondTheHardDeadline() {
        let s = SuppressionState(monitorHealthy: true); let g = claim(s)
        var t = S
        while t < S + 4_900 * ms { t += 100 * ms; _ = s.heartbeat(gen: g, nowNs: t) }
        #expect(s.heartbeat(gen: g, nowNs: S + 4_990 * ms))                // soft window would run to 5.14 s…
        #expect(s.decide(nowNs: S + 5_001 * ms) == .passHardExpired)       // …but the reader uses min(soft, hard)
    }

    @Test func aLateHeartbeatRevokesInsteadOfReviving() {
        let s = SuppressionState(monitorHealthy: true); let g = claim(s)
        #expect(s.heartbeat(gen: g, nowNs: S + 100 * ms))
        #expect(!s.heartbeat(gen: g, nowNs: S + 100 * ms + 151 * ms))      // 151 ms after the last heartbeat: lapsed
        #expect(s.currentGeneration == 0 && s.decide(nowNs: S + 260 * ms) == .passNoClaim)
        #expect(!s.heartbeat(gen: g, nowNs: S + 261 * ms))                 // and it stays dead
    }

    @Test func aHeartbeatForAnotherGenerationHasNoEffect() {
        let s = SuppressionState(monitorHealthy: true); let g1 = claim(s)
        s.revoke()
        let g2 = claim(s, at: S + 10 * ms)
        #expect(g2 != g1 && g2 != 0)
        #expect(!s.heartbeat(gen: g1, nowNs: S + 20 * ms))                 // stale generation: refused, and the NEW claim is untouched
        #expect(s.currentGeneration == g2 && s.decide(nowNs: S + 20 * ms).drops)
    }

    @Test func beginIsRefusedForAStaleEpochAnActiveClaimOrAZeroStart() {
        let s = SuppressionState(monitorHealthy: true)
        let e = s.epoch()
        #expect(s.begin(expectedEpoch: e, startNs: 0) == 0)
        let g = s.begin(expectedEpoch: e, startNs: S)
        #expect(g != 0)
        #expect(s.begin(expectedEpoch: s.epoch(), startNs: S + ms) == 0)   // a claim is already current
        s.revoke()
        #expect(s.begin(expectedEpoch: e, startNs: S + 2 * ms) == 0)       // decision made under the old epoch
        #expect(s.begin(expectedEpoch: s.epoch(), startNs: S + 3 * ms) != 0)
    }

    @Test func everyRevokeAdvancesTheEpochEvenWithoutAClaim() {
        let s = SuppressionState(monitorHealthy: true)
        var last = s.epoch()
        for _ in 0..<1000 { s.revoke(); let e = s.epoch(); #expect(e != last); last = e }     // never repeats: no ABA
    }

    @Test func aWatchdogCancellationInvalidatesEveryEarlierDecision() {
        let s = SuppressionState(monitorHealthy: true)
        let decidedUnder = s.epoch()
        s.engineBeat(nowNs: S)
        let g = claim(s)
        #expect(g != 0)
        #expect(s.watchdogCheck(nowNs: S + 300 * ms, maxSilenceNs: 200 * ms))   // engine silent 300 ms: cancelled
        #expect(s.decide(nowNs: S + 300 * ms) == .passNoClaim)
        #expect(!s.heartbeat(gen: g, nowNs: S + 301 * ms))                      // stale engine write: no revival
        #expect(s.begin(expectedEpoch: decidedUnder, startNs: S + 302 * ms) == 0)   // stale decision: no new claim
    }

    @Test func watchdogOnlyActsOnAClaimWithASilentEngine() {
        let s = SuppressionState(monitorHealthy: true)
        #expect(!s.watchdogCheck(nowNs: S, maxSilenceNs: 200 * ms))             // no claim: nothing to do
        s.engineBeat(nowNs: S); _ = claim(s)
        #expect(!s.watchdogCheck(nowNs: S + 100 * ms, maxSilenceNs: 200 * ms))  // engine beat 100 ms ago: fine
        let s2 = SuppressionState(monitorHealthy: true); _ = claim(s2)                              // never beaten at all
        #expect(s2.watchdogCheck(nowNs: S + ms, maxSilenceNs: 200 * ms))
    }

    @Test func emergencyIsLatchedUntilExplicitlyClearedAndOnlyThenUnderANewEpoch() {
        let s = SuppressionState(monitorHealthy: true); let staleEpoch = s.epoch(); let g = claim(s)
        s.latchEmergency()
        #expect(s.decide(nowNs: S + ms) == .passEmergency && s.currentGeneration == 0)
        #expect(!s.heartbeat(gen: g, nowNs: S + 2 * ms))
        #expect(s.begin(expectedEpoch: s.epoch(), startNs: S + 3 * ms) == 0)    // latched
        #expect(s.emergencyLatched)
        s.latchEmergency()                                                      // latching twice changes nothing
        #expect(s.begin(expectedEpoch: s.epoch(), startNs: S + 4 * ms) == 0)
        s.clearEmergency()
        #expect(!s.emergencyLatched)
        #expect(s.begin(expectedEpoch: staleEpoch, startNs: S + 5 * ms) == 0)   // decisions older than the emergency stay dead
        #expect(s.begin(expectedEpoch: s.epoch(), startNs: S + 6 * ms) != 0)
    }

    @Test func clockAnomaliesFailOpen() {
        let s = SuppressionState(monitorHealthy: true); _ = claim(s, at: S)
        #expect(s.decide(nowNs: S - ms) == .passClock)                          // "now" before the claim started
    }

    @Test func readersNeverCombineTheFieldsOfDifferentGenerations() {
        // Writer encodes generation k as start = base + 3k and (after begin) heartbeat = start + 1. A reader that mixed two
        // generations would see a (generation, start, heartbeat) triple that breaks these relations.
        let s = SuppressionState(monitorHealthy: true); let stop = Flag(); let bad = Tally(); let observed = Tally()
        let base: UInt64 = 1_000_000_000
        let writer = Thread {
            var k: UInt64 = 0
            while !stop.get() {
                k += 1
                let start = base + 3 * k
                let g = s.begin(expectedEpoch: s.epoch(), startNs: start)
                if g != 0 { _ = s.heartbeat(gen: g, nowNs: start + 1); s.revoke() }
            }
        }
        var readers: [Thread] = []
        for _ in 0..<3 {
            readers.append(Thread {
                while !stop.get() {
                    let (_, g, st, hb) = s.decideDetailed(nowNs: UInt64.max / 2)
                    if g == 0 { continue }
                    observed.inc()
                    if st != base + 3 * g || !(hb == st || hb == st + 1) { bad.inc() }
                }
            })
        }
        writer.start(); readers.forEach { $0.start() }
        Thread.sleep(forTimeInterval: 0.4)
        stop.set()
        Thread.sleep(forTimeInterval: 0.05)
        #expect(observed.value > 100, "the test observed too few claims to mean anything (\(observed.value))")
        #expect(bad.value == 0, "\(bad.value) reads combined fields of different generations")
    }

    @Test func aStaleDecisionRacingAnEmergencyNeverEndsUpSuppressing() {
        // Hammer: an "engine" repeatedly decides under the current epoch and begins; another thread latches/clears the emergency.
        // Invariant: whenever the latch is set, no claim is current.
        let s = SuppressionState(monitorHealthy: true); let stop = Flag(); let violations = Tally()
        let engine = Thread {
            var k: UInt64 = 0
            while !stop.get() { k += 1; let e = s.epoch(); let g = s.begin(expectedEpoch: e, startNs: 1_000_000_000 + k); if g != 0 { s.revoke() } }
        }
        let emergency = Thread {
            while !stop.get() {
                s.latchEmergency()
                if s.currentGeneration != 0 { violations.inc() }              // latch ⇒ revoked, and begin refuses while latched
                s.clearEmergency()
            }
        }
        engine.start(); emergency.start()
        Thread.sleep(forTimeInterval: 0.3)
        stop.set(); Thread.sleep(forTimeInterval: 0.05)
        #expect(violations.value == 0)
    }
}
