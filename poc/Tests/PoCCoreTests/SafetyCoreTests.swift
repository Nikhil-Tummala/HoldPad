import Foundation
import Testing
@testable import PoCCore

// SafetyCore driving the REAL lock-free state. Deterministic: time is passed in. Review findings 1, 2 and 4.

private let ms: UInt64 = 1_000_000
private let T0: UInt64 = 100_000 * ms
private let key1 = ContactKey(device: 0, id: 1)
private let key2 = ContactKey(device: 0, id: 2)
private func allowed(_ k: ContactKey = key1) -> SuppressionPermit { .allowed(Candidate(key: k, zone: .left)) }
private func began(_ evs: [SafetyEvent]) -> Bool { evs.contains { if case .began = $0 { true } else { false } } }
private func released(_ evs: [SafetyEvent], _ r: ReleaseReason) -> Bool { evs.contains { if case .released(let x, _) = $0, x == r { true } else { false } } }

private struct Rig {
    let s = SuppressionState(monitorHealthy: true)
    var core = SafetyCore()
    @discardableResult
    mutating func step(_ p: SuppressionPermit, at t: UInt64, ok: Bool = true, epoch: UInt64? = nil) -> [SafetyEvent] {
        core.step(permit: p, permissionOK: ok, nowNs: t, epochAtDecision: epoch ?? s.epoch(), sink: s)
    }
}

@Suite struct SafetyCoreTests {
    @Test func aClaimStartsOnlyFromAnAllowedPermitWithEverythingElseOK() {
        var r = Rig()
        #expect(r.step(.denied(.noCandidate), at: T0).isEmpty && r.s.decide(nowNs: T0) == .passNoClaim)
        #expect(r.step(allowed(), at: T0, ok: false).isEmpty)                                  // permission not OK
        _ = r.core.tapFailed(nowNs: T0, sink: r.s)
        #expect(r.step(allowed(), at: T0).isEmpty)                                             // tap unhealthy
        r.core.tapRecovered()
        #expect(began(r.step(allowed(), at: T0 + ms)) && r.s.decide(nowNs: T0 + 2 * ms).drops)
    }

    @Test func heartbeatsRenewWhileAllowedAndTheClaimEndsTheMomentThePermitIsDenied() {
        var r = Rig(); r.step(allowed(), at: T0)
        for i in 1...20 { #expect(r.step(allowed(), at: T0 + UInt64(i) * 8 * ms).isEmpty) }
        #expect(r.s.decide(nowNs: T0 + 161 * ms).drops)
        let ev = r.step(.denied(.modifierStale), at: T0 + 168 * ms)
        // a LIVENESS denial leaves the same finger eligible and down: it is blocked until it lifts (was `.idle` — the hardware-found bug)
        #expect(released(ev, .permitDenied(.modifierStale)) && r.s.decide(nowNs: T0 + 169 * ms) == .passNoClaim && r.core.phase == .capBlocked(key1))
        #expect(r.step(allowed(), at: T0 + 176 * ms).isEmpty)
        r.core.contactEnded(key1)
        #expect(r.core.phase == .idle)
    }

    @Test func denialsThatMakeTheFingerIneligibleReturnToIdleWithoutBlocking() {
        for d: SuppressionDenial in [.noCandidate, .notArmed, .emergencyDisabled] {
            var r = Rig(); r.step(allowed(), at: T0)
            let ev = r.step(.denied(d), at: T0 + 8 * ms)
            #expect(released(ev, .permitDenied(d)) && r.core.phase == .idle, "\(d)")
        }
        for d: SuppressionDenial in [.modifierStale, .inputStale, .modifierUnverified(.tapDisabled)] {
            var r = Rig(); r.step(allowed(), at: T0)
            _ = r.step(.denied(d), at: T0 + 8 * ms)
            #expect(r.core.phase == .capBlocked(key1), "\(d)")
        }
    }

    @Test func aDifferentCandidateEndsTheClaim() {
        var r = Rig(); r.step(allowed(key1), at: T0)
        #expect(released(r.step(allowed(key2), at: T0 + 8 * ms), .differentCandidate))
    }

    @Test func theHardCapReleasesEvenWhileHeartbeatsAndPermitsContinue_andTheSameFingerStaysBlocked() {
        var r = Rig(); r.step(allowed(), at: T0)
        var t = T0
        var capEvents: [SafetyEvent] = []
        while t < T0 + 5_000 * ms { t += 8 * ms; let ev = r.step(allowed(), at: t); if !ev.isEmpty { capEvents = ev; break } }
        #expect(released(capEvents, .hardCap) && t >= T0 + 5_000 * ms && t < T0 + 5_010 * ms)
        #expect(r.s.decide(nowNs: t) == .passNoClaim)
        #expect(r.core.phase == .capBlocked(key1) && r.core.hardCapReleases == 1)
        for i in 1...50 { #expect(r.step(allowed(), at: t + UInt64(i) * 8 * ms).isEmpty) }     // permit keeps saying "allowed": no new claim
        r.core.contactEnded(key2)                                                               // some other finger lifting does not help
        #expect(r.step(allowed(), at: t + 500 * ms).isEmpty && r.core.phase == .capBlocked(key1))
        r.core.contactEnded(key1)                                                               // the SAME finger lifting does
        #expect(r.core.phase == .idle)
        #expect(began(r.step(allowed(key2), at: t + 600 * ms)))
    }

    @Test func aDelayedHeartbeatOrAStalledEngineNeverRevivesAClaimAndBlocksTheFinger() {
        var r = Rig(); r.step(allowed(), at: T0)
        let ev = r.step(allowed(), at: T0 + 400 * ms)                                           // the engine was stalled for 400 ms
        #expect(released(ev, .revokedExternally) && r.s.decide(nowNs: T0 + 401 * ms) == .passNoClaim)
        #expect(r.core.phase == .capBlocked(key1))
        #expect(r.step(allowed(), at: T0 + 410 * ms).isEmpty)
    }

    @Test func aDecisionMadeBeforeAnExternalRevokeCannotStartAClaimAfterIt() {
        var r = Rig()
        let epochAtDecision = r.s.epoch()
        r.s.revoke()                                                                            // watchdog / tap failure / emergency in between
        let ev = r.step(allowed(), at: T0, epoch: epochAtDecision)
        #expect(ev == [.beginRefused] && r.s.decide(nowNs: T0 + ms) == .passNoClaim)
        #expect(began(r.step(allowed(), at: T0 + 2 * ms)))                                      // a FRESH decision is fine
    }

    @Test func emergencyIsLatchedUntilReenabledAndAStaleBeginAfterReenableIsRefused() {
        var r = Rig(); r.step(allowed(), at: T0)
        let staleEpoch = r.s.epoch()
        let ev = r.core.emergency(nowNs: T0 + 10 * ms, sink: r.s)
        #expect(released(ev, .emergency) && r.core.phase == .disabled && r.core.emergencyLatched)
        for i in 1...20 { #expect(r.step(allowed(), at: T0 + UInt64(i) * 20 * ms).isEmpty) }
        #expect(r.s.decide(nowNs: T0 + 500 * ms) != .drop)
        r.core.reenable(sink: r.s)
        #expect(r.core.phase == .idle && !r.core.emergencyLatched)
        #expect(r.step(allowed(), at: T0 + 600 * ms, epoch: staleEpoch) == [.beginRefused])     // decision older than the emergency
        #expect(began(r.step(allowed(), at: T0 + 610 * ms)))
    }

    @Test func anEmergencyLatchedByAnotherThreadBeforeTheEngineKnowsStillEndsTheClaim() {
        var r = Rig(); r.step(allowed(), at: T0)
        r.s.latchEmergency()                                                                    // emergency monitor thread, directly
        #expect(r.s.decide(nowNs: T0 + ms) == .passEmergency)
        let ev = r.step(allowed(), at: T0 + 8 * ms)                                             // engine has not been told yet
        #expect(released(ev, .revokedExternally))
        _ = r.core.emergency(nowNs: T0 + 9 * ms, sink: r.s)
        #expect(r.core.phase == .disabled && r.step(allowed(), at: T0 + 20 * ms).isEmpty)
    }

    @Test func tapFailureAlwaysTerminatesTheClaimAndBlocksUntilRecoveredAndTheFingerLifted() {
        var r = Rig(); r.step(allowed(), at: T0)
        let ev = r.core.tapFailed(nowNs: T0 + 50 * ms, sink: r.s)
        #expect(released(ev, .tapFailure) && r.s.decide(nowNs: T0 + 51 * ms) == .passNoClaim && r.s.currentGeneration == 0)
        #expect(r.core.phase == .capBlocked(key1))
        #expect(r.step(allowed(), at: T0 + 60 * ms).isEmpty)
        r.core.tapRecovered(); r.core.contactEnded(key1)
        #expect(began(r.step(allowed(key2), at: T0 + 70 * ms)))
    }

    @Test func tapFailureWhileIdleOnlyBlocksNewClaims() {
        var r = Rig()
        #expect(r.core.tapFailed(nowNs: T0, sink: r.s).isEmpty && r.core.phase == .idle)
        #expect(r.step(allowed(), at: T0 + ms).isEmpty)
    }

    @Test func permissionLossAndInvalidInputEndTheClaim() {
        var a = Rig(); a.step(allowed(), at: T0)
        #expect(released(a.core.permissionLost(nowNs: T0 + 10 * ms, sink: a.s), .permissionLost) && a.s.decide(nowNs: T0 + 11 * ms) == .passNoClaim)
        var b = Rig(); b.step(allowed(), at: T0)
        #expect(released(b.core.invalidInput(nowNs: T0 + 10 * ms, sink: b.s), .invalidInput) && b.s.decide(nowNs: T0 + 11 * ms) == .passNoClaim && b.core.phase == .idle)
        var c = Rig(); c.step(allowed(), at: T0)
        #expect(released(c.step(allowed(), at: T0 + 8 * ms, ok: false), .permissionLost))        // permission flag dropped between steps
    }

    @Test func resetForgetsCapBlocksButKeepsAnEmergencyLatch() {
        var r = Rig(); r.step(allowed(), at: T0); _ = r.step(allowed(), at: T0 + 5_000 * ms)
        #expect(r.core.phase == .capBlocked(key1))
        _ = r.core.reset(nowNs: T0 + 5_100 * ms, sink: r.s)
        #expect(r.core.phase == .idle)
        _ = r.core.emergency(nowNs: T0 + 5_200 * ms, sink: r.s)
        _ = r.core.reset(nowNs: T0 + 5_300 * ms, sink: r.s)
        #expect(r.core.phase == .disabled)
    }

    @Test func everyStepBeatsTheEngineHeartbeatSoTheWatchdogLeavesAHealthyEngineAlone() {
        var r = Rig(); r.step(allowed(), at: T0)
        r.step(allowed(), at: T0 + 100 * ms)
        #expect(!r.s.watchdogCheck(nowNs: T0 + 250 * ms, maxSilenceNs: 200 * ms))
        #expect(r.s.watchdogCheck(nowNs: T0 + 400 * ms, maxSilenceNs: 200 * ms))
    }
}

// MARK: - coordinator + core + real state, the way the engine wires them

private func simToken() -> LiveAuthorization {
    var p = PermissionState(); p.preflight(inputMonitoring: true, accessibilityTrusted: true); p.activeTapCreated(success: true)
    return LiveAuthorization.make(permission: p, monitorHealthy: true, simulatedAccessibility: false, tapReady: true)!
}

private struct Stack {
    var c = PadCoordinator()
    var core = SafetyCore()
    let s = SuppressionState(monitorHealthy: true)
    var log: [SafetyEvent] = []
    var permissionOK = true
    let ctx: TapContextHandle
    init() { c.limits.activationGuardNs = 0; ctx = s.makeTapContext(); s.authorizeLive(simToken()) }

    mutating func evaluate(_ t: UInt64) {
        let e = s.epoch()
        let p = c.permit(nowNs: t)
        log += core.step(permit: p, permissionOK: permissionOK, nowNs: t, epochAtDecision: e, emergencyMonitorHealthy: s.monitorHealthy, sink: s)
    }
    mutating func input(_ i: PadCoordinator.Input, at t: UInt64) {
        for ev in c.handle(i) { if case .touchUp(let k, _, _, _) = ev { core.contactEnded(k) } }
        evaluate(t)
    }
    mutating func invalid(device: Int = 0, at t: UInt64) {
        input(.touchFrameInvalid(device: device, atNs: t), at: t)
        log += core.invalidInput(nowNs: t, sink: s)
    }
    mutating func frame(_ evs: [TouchEvent] = [], device: Int = 0, at t: UInt64) {
        input(.touchFrame(device: device, events: evs, frameNs: t, receivedNs: t), at: t)
    }
    mutating func snap(_ raw: UInt64, at t: UInt64) { input(.modifierSnapshot(raw: raw, atNs: t), at: t) }
    var phase: SafetyPhase { core.phase }

    /// Simulates the engine while the pad is armed: an (event-less) valid frame every 8 ms and a verification snapshot every 48 ms.
    mutating func run(_ t: inout UInt64, until end: UInt64, held: UInt64 = 0x100000 | 0x10 | 0x100) {
        var n = 0
        while t < end { t += 8 * ms; n += 1; frame(at: t); if n % 6 == 0 { snap(held, at: t) } }
    }
}
private let rawNone: UInt64 = 0x100, rawRCmd: UInt64 = 0x100000 | 0x10 | 0x100
private func down(_ id: Int32, _ x: Float = 0.03, _ y: Float = 0.5, device: Int = 0) -> TouchEvent { TouchEvent(kind: .down, deviceIndex: device, identifier: id, x: x, y: y, timestamp: 0) }
private func up(_ id: Int32, device: Int = 0) -> TouchEvent { TouchEvent(kind: .up(.stateLeftTouching), deviceIndex: device, identifier: id, x: 0.03, y: 0.5, timestamp: 0) }

@Suite struct SafetyIntegrationTests {
    @Test func capModifierTogglingAndHeartbeatsCannotBypassItAndOnlyALiftedFingerCanClaimAgain() {
        var k = Stack()
        k.snap(rawRCmd, at: T0)
        k.frame([down(1)], at: T0 + 50 * ms)
        guard case .claiming(let gen, _, let start) = k.phase else { Issue.record("expected a claim, got \(k.phase)"); return }
        #expect(gen != 0 && k.s.decide(nowNs: start + ms).drops)
        var t = start
        k.run(&t, until: start + 4_990 * ms)                                                    // frames every 8 ms + the engine's 48 ms verification ticks
        #expect(k.s.decide(nowNs: t).drops)
        k.run(&t, until: start + 5_100 * ms)
        #expect(k.s.decide(nowNs: t) != .drop && k.log.contains { if case .released(.hardCap, _) = $0 { true } else { false } })
        // modifier toggling with the finger still down cannot re-claim it
        t += 10 * ms; k.snap(rawNone, at: t); t += 30 * ms; k.snap(rawRCmd, at: t)
        k.run(&t, until: t + 300 * ms)
        #expect(k.s.decide(nowNs: t) != .drop && k.core.claimsBegun == 1)
        // lift, then a NEW finger can claim (it must land strictly after the re-arm, which it does)
        t += 8 * ms; k.frame([up(1)], at: t)
        k.run(&t, until: t + 100 * ms)
        t += 8 * ms; k.frame([down(2)], at: t)
        #expect(k.core.claimsBegun == 2 && k.s.decide(nowNs: t + ms).drops)
    }

    @Test func invalidFramesNeverRenewHeartbeatsAndRevokeTheClaimImmediately() {
        var k = Stack(); k.snap(rawRCmd, at: T0); k.frame([down(1)], at: T0 + 10 * ms)
        #expect(k.s.decide(nowNs: T0 + 11 * ms).drops)
        k.invalid(at: T0 + 20 * ms)
        #expect(k.s.decide(nowNs: T0 + 21 * ms) == .passNoClaim && k.phase == .idle)
        #expect(k.c.lastValidFrameNs(device: 0) == nil && k.c.invalidFrames == 1)
        for i in 1...40 { k.invalid(at: T0 + 20 * ms + UInt64(i) * 8 * ms) }                   // a long run of garbage cannot start or sustain anything
        #expect(k.s.decide(nowNs: T0 + 400 * ms) == .passNoClaim && k.core.claimsBegun == 1)
    }

    @Test func invalidContactDataCannotSustainAnExistingClaimEvenAlongsideOneValidFrame() {
        var k = Stack(); k.snap(rawRCmd, at: T0); k.frame([down(1)], at: T0 + 10 * ms)
        k.invalid(at: T0 + 20 * ms)
        k.frame([], at: T0 + 28 * ms)                                                           // a valid, event-less frame afterwards
        #expect(k.s.decide(nowNs: T0 + 29 * ms) == .passNoClaim)                                // the finger was forgotten: nothing to claim
        #expect(k.core.claimsBegun == 1)
    }

    @Test func anotherDevicesFramesCannotKeepTheClaimingDevicesHeartbeatAlive() {
        var k = Stack(); k.snap(rawRCmd, at: T0); k.frame([down(1)], at: T0 + 10 * ms)
        var t = T0 + 10 * ms
        while t < T0 + 400 * ms { t += 8 * ms; k.frame(device: 1, at: t); if t % (50 * ms) < 8 * ms { k.snap(rawRCmd, at: t) } }
        #expect(k.s.decide(nowNs: t) == .passNoClaim)
        #expect(k.log.contains { if case .released(let r, _) = $0, r == .permitDenied(.inputStale) { true } else { false } })
        // and the state itself failed open within the soft window of the last valid frame of the claiming device
        #expect(k.s.decide(nowNs: T0 + 10 * ms + 151 * ms) != .drop)
    }

    /// REGRESSION for a bug found on real hardware (guided dry run, step H, 2026-12-25): after an engine stall the watchdog revoked the
    /// claim, the engine resumed, its FIRST evaluation saw a stale permit (modifierStale) and went back to `idle`, and the very next
    /// evaluation started a NEW claim for the SAME still-down finger.
    @Test func afterAnEngineStallTheSameFingerIsNeverClaimedAgainUntilItLifts() {
        var k = Stack(); k.snap(rawRCmd, at: T0); k.frame([down(1)], at: T0 + 10 * ms)
        var t = T0 + 10 * ms
        k.run(&t, until: T0 + 300 * ms)
        #expect(k.s.decide(nowNs: t).drops)
        #expect(k.s.watchdogCheck(nowNs: t + 250 * ms, maxSilenceNs: 200 * ms))               // engine silent: cancelled by the watchdog thread
        #expect(k.s.decide(nowNs: t + 250 * ms) == .passNoClaim)
        t += 700 * ms                                                                           // the engine resumes after a 700 ms stall
        k.frame(at: t)                                                                          // first evaluation: verification is 700 ms old
        k.snap(rawRCmd, at: t + ms)                                                             // the queued verification tick catches up
        k.run(&t, until: t + 400 * ms)
        #expect(k.core.claimsBegun == 1, "a second claim began for the same finger after the stall")
        #expect(k.s.decide(nowNs: t) != .drop)
        // the finger lifts; a NEW finger (touching after re-arming) can claim again
        t += 8 * ms; k.frame([up(1)], at: t)
        k.run(&t, until: t + 100 * ms)
        t += 8 * ms; k.frame([down(2)], at: t)
        #expect(k.core.claimsBegun == 2 && k.s.decide(nowNs: t + ms).drops)
    }

    @Test func staleTouchDataAloneAlsoBlocksTheSameFingerFromRestartingUntilItLifts() {
        var k = Stack(); k.snap(rawRCmd, at: T0); k.frame([down(1)], at: T0 + 10 * ms)
        var t = T0 + 10 * ms
        k.run(&t, until: T0 + 200 * ms)
        // the device stops delivering frames for 300 ms (verification ticks continue), then resumes
        var u = t
        while u < t + 300 * ms { u += 48 * ms; k.snap(rawRCmd, at: u) }
        k.frame(at: u + 8 * ms)
        k.run(&u, until: u + 300 * ms)
        #expect(k.core.claimsBegun == 1, "restarted for the same finger after an input gap")
    }

    @Test func permissionOrTapRecoveryNeverRestartsAClaimForTheSameFinger() {
        var r = Rig(); r.step(allowed(), at: T0)
        _ = r.step(allowed(), at: T0 + 8 * ms, ok: false)                                       // permission dropped between steps
        _ = r.step(allowed(), at: T0 + 16 * ms)                                                 // …and came back
        #expect(r.core.claimsBegun == 1 && r.s.decide(nowNs: T0 + 17 * ms) != .drop)
        var q = Rig(); q.step(allowed(), at: T0); q.core.tapFailed(nowNs: T0 + ms, sink: q.s).forEach { _ in }
        q.core.tapRecovered()
        _ = q.step(allowed(), at: T0 + 8 * ms)
        #expect(q.core.claimsBegun == 1)
        var w = Rig(); w.step(allowed(), at: T0)
        w.core.tapFailed(nowNs: T0 + ms, sink: w.s).forEach { _ in }                            // …already blocked in the tapFailed path
        #expect(w.core.phase == .capBlocked(key1))
    }

    @Test func aBlockedFingerThatTheModelForgotAndANewFingerDoNotLeaveThePadDeadForever() {
        // After the cap the finger is blocked; an invalid frame makes the model forget it WITHOUT a touchUp event, so `contactEnded` never fires.
        var k = Stack(); k.snap(rawRCmd, at: T0); k.frame([down(1)], at: T0 + 10 * ms)
        var t = T0 + 10 * ms
        k.run(&t, until: T0 + 5_100 * ms)
        #expect(k.core.phase == .capBlocked(key1))
        k.invalid(at: t + 8 * ms)
        t += 16 * ms
        k.run(&t, until: t + 100 * ms)
        t += 8 * ms; k.frame([down(2)], at: t)                                                  // a genuinely different finger (new identifier)
        #expect(k.core.claimsBegun == 2 && k.s.decide(nowNs: t + ms).drops)
    }

    @Test func aClaimEndsByItselfWhenFramesStopAltogether() {
        var k = Stack(); k.snap(rawRCmd, at: T0); k.frame([down(1)], at: T0 + 10 * ms)
        #expect(k.s.decide(nowNs: T0 + 100 * ms).drops)
        #expect(k.s.decide(nowNs: T0 + 10 * ms + 151 * ms) == .passSoftExpired)                // nobody is running any more: the state expires alone
        k.evaluate(T0 + 400 * ms)                                                               // and the engine's next tick records it
        #expect(k.phase == .idle || k.phase == .capBlocked(key1))
    }
}

// MARK: - randomised model-based invariants

@Suite struct SafetyInvariantTests {
    @Test func randomisedSimulationNeverBreaksTheSafetyInvariants() {
        var g = SystemRandomNumberGenerator()
        let raws: [UInt64] = [rawNone, rawRCmd, 0x100000 | 0x08 | 0x100, 0x100000 | 0x100]
        for _ in 0..<600 {
            var k = Stack(); var t = T0
            var down_ = Set<Int32>()
            var lastHeartbeat: UInt64 = 0, claimStart: UInt64 = 0, dropRunStart: UInt64 = 0, wasDropping = false
            // At most ONE claim per finger-touch: after any release the same still-down finger must never be claimed again.
            var touchSerial: [Int32: Int] = [:], claimedTouches = Set<String>(), seenLog = 0
            func probe(_ k: Stack, _ t: UInt64) {
                let drops = k.s.decide(nowNs: t).drops
                if drops {
                    if !wasDropping { dropRunStart = t }
                    #expect(!k.s.emergencyLatched, "dropping while the emergency latch is set")
                    if case .claiming(_, _, let st) = k.core.phase { claimStart = st } else { Issue.record("dropping while the safety core is not claiming: \(k.core.phase)") }
                    #expect(t - claimStart < SuppressionState.hardCapNs, "dropping past the hard cap")
                    #expect(t - lastHeartbeat <= SuppressionState.softWindowNs, "dropping > 150 ms after the engine's last heartbeat")
                    #expect(t - dropRunStart <= SuppressionState.hardCapNs, "one uninterrupted run of dropping longer than the hard cap")
                }
                wasDropping = drops
                // The tap callback agrees with the decision and adds nothing of its own: it drops a pointer-motion event only when the
                // claim is live AND the monitor is healthy AND the lock-free decision says drop; nothing else is ever dropped.
                let tapDrops = k.ctx.shouldDrop(typeRaw: 5, nowNs: t)
                #expect(tapDrops == (drops && k.s.liveAuthorized && k.s.monitorHealthy), "tap/decision disagree: tap=\(tapDrops) decide=\(drops) live=\(k.s.liveAuthorized) monitor=\(k.s.monitorHealthy)")
                if !k.s.monitorHealthy { #expect(!drops, "decision drops while the emergency monitor is unhealthy") }
                for other: UInt32 in [1, 2, 3, 4, 10, 11, 12, 22, 25, 26, 29] { #expect(!k.ctx.shouldDrop(typeRaw: other, nowNs: t), "type \(other) dropped") }
            }
            for _ in 0..<150 {
                // time advances; sometimes the ENGINE STALLS (no steps) while the tap keeps being probed
                let stall = Int.random(in: 0..<12, using: &g) == 0
                let dt = stall ? UInt64.random(in: 200...2_000, using: &g) * ms : UInt64.random(in: 1...120, using: &g) * ms
                if stall { var p = t; while p < t + dt { p += 25 * ms; probe(k, p) } }
                t += dt
                probe(k, t)
                if stall {                                      // a real engine's first work after a stall: a queued frame, then the queued verification tick
                    k.frame(at: t); k.snap(raws.randomElement(using: &g)!, at: t + ms); t += ms
                    if case .claiming(_, _, let st) = k.core.phase { lastHeartbeat = t; claimStart = st }   // a NEW claim may legitimately begin here
                    probe(k, t)
                }
                switch Int.random(in: 0..<20, using: &g) {
                case 0, 1: k.snap(raws.randomElement(using: &g)!, at: t)
                case 2: k.input(.modifierEvent(raw: raws.randomElement(using: &g)!, keycode: [54, 55, 56].randomElement(using: &g)!, atNs: t), at: t)
                case 3: k.input(.modifierSourceLost([.tapDisabled, .wake, .sleep].randomElement(using: &g)!, atNs: t), at: t)
                case 4:
                    k.input(.reset(.wake, atNs: t), at: t); down_ = []; _ = k.core.reset(nowNs: t, sink: k.s)
                case 5, 6, 7:
                    let id = Int32.random(in: 0..<4, using: &g); let dev = Int.random(in: 0..<2, using: &g)
                    if !down_.contains(id) && dev == 0 {
                        down_.insert(id); touchSerial[id, default: 0] += 1
                        k.input(.touchFrame(device: 0, events: [down(id, Float.random(in: 0...1, using: &g), Float.random(in: 0...1, using: &g))], frameNs: t, receivedNs: t + (Bool.random(using: &g) ? 0 : 250 * ms)), at: t)
                    } else { k.frame(device: dev, at: t) }
                case 8: if let id = down_.randomElement(using: &g) { down_.remove(id); k.frame([up(id)], at: t) }
                case 9: k.frame(at: t)
                case 10: k.invalid(at: t)
                case 11: k.s.latchEmergency()                                                     // other thread latched; engine not told yet
                case 12:
                    if Bool.random(using: &g) { _ = k.core.emergency(nowNs: t, sink: k.s); k.input(.emergencyDisable(atNs: t), at: t); down_ = [] }
                    else { k.core.reenable(sink: k.s); k.input(.emergencyReenable(atNs: t), at: t); k.snap(rawRCmd, at: t) }
                case 13: if Bool.random(using: &g) { _ = k.core.tapFailed(nowNs: t, sink: k.s) } else { k.core.tapRecovered() }
                case 14: _ = k.s.watchdogCheck(nowNs: t, maxSilenceNs: 200 * ms)
                case 15: k.s.setMonitorHealthy(Bool.random(using: &g))                              // emergency monitor lost / re-established
                case 16: k.s.authorizeLive(simToken())
                case 17: k.s.deauthorizeLive()
                default: k.permissionOK = Bool.random(using: &g)
                }
                if case .claiming = k.core.phase { lastHeartbeat = t }
                for e in k.log[seenLog...] {
                    if case .began(_, let key) = e {
                        let tag = "\(key.id)#\(touchSerial[key.id] ?? 0)"
                        #expect(claimedTouches.insert(tag).inserted, "a second claim began for the same finger-touch \(tag)")
                    }
                }
                seenLog = k.log.count
                probe(k, t)
            }
        }
    }
}
