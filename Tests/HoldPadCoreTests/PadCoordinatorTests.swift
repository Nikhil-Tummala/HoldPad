import Foundation
import Testing
@testable import HoldPadCore

// Regression tests for Phase 4C preparation, items 2, 3 and 6: modifier resync, trust gating, event ordering.
// Synthetic logic tests only — they prove the policy, not what macOS actually delivers (hardware dry-run does that).

private let ms: UInt64 = 1_000_000
private let rawNone: UInt64 = 0x100                    // idle flags observed on the dev Mac
private let rawRCmd: UInt64 = 0x100000 | 0x10 | 0x100  // right ⌘ (observed 0x00100110)
private let rawLCmd: UInt64 = 0x100000 | 0x08 | 0x100  // left ⌘  (observed 0x00100108)
private let rawGenericOnly: UInt64 = 0x100000 | 0x100  // ⌘ mask without a side bit: device bits NOT delivered
private let t0: UInt64 = 10_000 * ms

private func down(_ id: Int32, _ x: Float, _ y: Float, mid: Bool = false) -> TouchEvent {
    TouchEvent(kind: .down, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0, joinedMidTouch: mid)
}
private func move(_ id: Int32, _ x: Float, _ y: Float) -> TouchEvent { TouchEvent(kind: .move, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0) }
private func up(_ id: Int32, _ x: Float, _ y: Float) -> TouchEvent { TouchEvent(kind: .up(.stateLeftTouching), deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0) }

private extension PadCoordinator {
    @discardableResult mutating func snap(_ raw: UInt64, at t: UInt64) -> [PadEvent] { handle(.modifierSnapshot(raw: raw, atNs: t)) }
    @discardableResult mutating func key(_ raw: UInt64, code: Int, at t: UInt64) -> [PadEvent] { handle(.modifierEvent(raw: raw, keycode: code, atNs: t)) }
    @discardableResult mutating func frame(_ evs: [TouchEvent], at t: UInt64, lag: UInt64 = 0) -> [PadEvent] {
        handle(.touchFrame(device: 0, events: evs, frameNs: t, receivedNs: t + lag))
    }
    /// Verified, right ⌘ held, one fresh single finger on the left edge: a claim exists at `t`.
    static func withClaim(at t: UInt64 = t0) -> PadCoordinator {
        var c = PadCoordinator()
        c.limits.activationGuardNs = 0                      // general tests: guard off (EventOrdering/guard tests use the default)
        c.snap(rawRCmd, at: t)
        c.frame([down(1, 0.03, 0.5)], at: t + ms)          // observed strictly AFTER the arming observation (rule 8)
        return c
    }
}
private func hasEnd(_ evs: [PadEvent], _ r: CandidateEndReason) -> Bool { evs.contains { if case .candidateEnded(_, let x) = $0, x == r { true } else { false } } }
private func hasStart(_ evs: [PadEvent]) -> Bool { evs.contains { if case .candidateStarted = $0 { true } else { false } } }

@Suite struct ModifierSyncTests {
    @Test func startsUnverifiedAndEventsNeverVerify() {
        var s = ModifierSync()
        #expect(s.trust == .unverified(.startup))
        s.observeEvent(rawFlags: rawRCmd, keycode: 54, atNs: t0)
        #expect(s.trust == .unverified(.startup) && s.state.down == [.rightCommand])
    }

    @Test func onlyAConsistentSnapshotRestoresTrust() {
        var s = ModifierSync()
        s.observeSnapshot(rawFlags: rawGenericOnly, atNs: t0)
        #expect(s.trust == .unverified(.inconsistentFlags))
        s.observeEvent(rawFlags: rawNone, keycode: 54, atNs: t0 + ms)
        #expect(!s.isVerified)
        s.observeSnapshot(rawFlags: rawNone, atNs: t0 + 2 * ms)
        #expect(s.isVerified && s.state.down.isEmpty)
    }

    @Test func everyLossOfSourceRemovesTrust() {
        for r: UnverifiedReason in [.sleep, .wake, .tapDisabled, .monitorStopped, .deviceChange, .emergency, .reenabled] {
            var s = ModifierSync(); s.observeSnapshot(rawFlags: rawNone, atNs: t0)
            #expect(s.isVerified)
            s.sourceLost(r)
            #expect(s.trust == .unverified(r))
        }
    }

    @Test func inconsistentFlagsInAnEventRemoveTrust() {
        var s = ModifierSync(); s.observeSnapshot(rawFlags: rawNone, atNs: t0)
        s.observeEvent(rawFlags: rawGenericOnly, keycode: 54, atNs: t0 + ms)
        #expect(s.trust == .unverified(.inconsistentFlags))
    }

    @Test func disagreementBetweenFlagDecodingAndKeycodeTrackingRemovesTrust() {
        var s = ModifierSync(); s.observeSnapshot(rawFlags: rawNone, atNs: t0)
        // keycode says LEFT ⌘ changed, but the flags show RIGHT ⌘ down → one of the two sources is wrong
        s.observeEvent(rawFlags: rawRCmd, keycode: 55, atNs: t0 + ms)
        #expect(s.trust == .unverified(.sourcesDisagree))
        s.observeSnapshot(rawFlags: rawRCmd, atNs: t0 + 2 * ms)
        #expect(s.isVerified && s.state.down == [.rightCommand])
    }

    @Test func aMissedEventIsCorrectedByTheNextSnapshot() {
        var s = ModifierSync()
        s.observeSnapshot(rawFlags: rawRCmd, atNs: t0)
        s.observeSnapshot(rawFlags: rawNone, atNs: t0 + 50 * ms)         // the release event never arrived
        #expect(s.state.down.isEmpty && s.isVerified && s.snapshotCorrections == 1)
        s.observeSnapshot(rawFlags: rawNone, atNs: t0 + 100 * ms)
        #expect(s.snapshotCorrections == 1)                              // an agreeing snapshot is not a correction
    }

    @Test func verificationAgeIsMeasuredAndNeverMovesBackwards() {
        var s = ModifierSync(); s.observeSnapshot(rawFlags: rawNone, atNs: t0 + 100 * ms)
        #expect(s.verificationAge(nowNs: t0 + 150 * ms) == 50 * ms)
        s.observeEvent(rawFlags: rawRCmd, keycode: 54, atNs: t0)         // late-stamped event
        #expect(s.verifiedAtNs == t0 + 100 * ms)
        #expect(s.verificationAge(nowNs: t0) == 0)                       // clock skew never yields a huge unsigned age
    }
}

@Suite struct PadCoordinatorResyncTests {
    @Test func guidedChordCanOnlyBeConfiguredFromVerifiedIdleAndRequiresExactlyItsKeys() {
        let chord = Trigger(keys: [.leftControl, .leftOption, .rightCommand])
        let rawChord: UInt64 = rawRCmd | 0x40000 | 0x80000 | 0x01 | 0x20
        var c = PadCoordinator()
        let unverified = c.setTriggerWhileIdle(chord)
        #expect(!unverified)
        c.snap(rawRCmd, at: t0)
        let keyHeld = c.setTriggerWhileIdle(chord)
        #expect(!keyHeld)
        c.snap(rawNone, at: t0 + ms)
        c.frame([down(1, 0.03, 0.5)], at: t0 + 2 * ms)
        let fingerHeld = c.setTriggerWhileIdle(chord)
        #expect(!fingerHeld)
        c.frame([up(1, 0.03, 0.5)], at: t0 + 3 * ms)
        let changed = c.setTriggerWhileIdle(chord)
        #expect(changed)

        c.snap(rawRCmd, at: t0 + 4 * ms)
        #expect(!c.model.armed)
        c.snap(rawChord | 0x20000 | 0x02, at: t0 + 5 * ms) // an added Shift is not accepted
        #expect(!c.model.armed)
        c.snap(rawChord, at: t0 + 6 * ms)
        let fingerDown = t0 + 80 * ms
        c.frame([down(2, 0.03, 0.5)], at: fingerDown)
        guard case .allowed = c.permit(nowNs: fingerDown) else {
            Issue.record("the exact guided emergency chord should allow a fresh single contact")
            return
        }
        c.snap(rawNone, at: t0 + 90 * ms)
        c.frame([up(2, 0.03, 0.5)], at: t0 + 91 * ms)
        let restored = c.setTriggerWhileIdle(.rightCommand)
        #expect(restored)
        c.snap(rawChord, at: t0 + 92 * ms)
        #expect(!c.model.armed)
    }

    @Test func theStartupStateCannotArmUntilASnapshotVerifiesIt() {
        var c = PadCoordinator()
        #expect(c.key(rawRCmd, code: 54, at: t0).isEmpty && !c.model.armed)        // event alone is not enough
        #expect(c.verificationTickIntervalNs == c.limits.verifyRetryNs)            // and a retry is scheduled
        let ev = c.snap(rawRCmd, at: t0 + ms)
        #expect(ev == [.activated(fingersAlreadyDown: 0)] && c.model.armed)
    }

    @Test func startupWithTheTriggerAlreadyHeldAndAFingerAlreadyDownNeverClaimsThatFinger() {
        var c = PadCoordinator()
        c.frame([down(1, 0.5, 0.5, mid: true)], at: t0)                            // finger on the pad when tracking began
        c.snap(rawRCmd, at: t0 + ms)
        #expect(c.model.armed && c.model.candidate == nil)
        c.frame([move(1, 0.5, 0.6)], at: t0 + 8 * ms)
        #expect(c.permit(nowNs: t0 + 9 * ms) == .denied(.noCandidate))
    }

    @Test func sleepDisarmsEndsTheClaimAndRequiresResyncOnWake() {
        var c = PadCoordinator.withClaim()
        #expect(c.permit(nowNs: t0 + 5 * ms) != .denied(.notArmed))
        let ev = c.handle(.reset(.sleep, atNs: t0 + 10 * ms))
        #expect(hasEnd(ev, .reset) && !c.model.armed && c.model.candidate == nil && c.model.touchingCount == 0)
        #expect(c.sync.trust == .unverified(.sleep))
        c.key(rawRCmd, code: 54, at: t0 + 20 * ms)
        #expect(!c.model.armed)                                                    // events alone cannot re-arm
        c.handle(.reset(.wake, atNs: t0 + 30 * ms))
        let ev2 = c.snap(rawRCmd, at: t0 + 31 * ms)                                // key is still held → arms, with no fingers
        #expect(ev2 == [.activated(fingersAlreadyDown: 0)])
    }

    @Test func aKeyReleasedWhileAsleepLeavesThePadDisarmedAfterWake() {
        var c = PadCoordinator.withClaim()
        c.handle(.reset(.sleep, atNs: t0 + 10 * ms))
        c.handle(.reset(.wake, atNs: t0 + 30 * ms))
        c.snap(rawNone, at: t0 + 31 * ms)
        #expect(c.sync.isVerified && !c.model.armed)
    }

    @Test func aFingerStillOnThePadAfterWakeReappearsAsMidTouchAndNeverClaims() {
        var c = PadCoordinator.withClaim()
        c.handle(.reset(.sleep, atNs: t0 + 10 * ms)); c.handle(.reset(.wake, atNs: t0 + 30 * ms)); c.snap(rawRCmd, at: t0 + 31 * ms)
        let ev = c.frame([down(1, 0.03, 0.5, mid: true)], at: t0 + 40 * ms)        // tracker restarted: first sight is state "touching"
        #expect(!hasStart(ev) && c.model.candidate == nil)
        let fresh = c.frame([up(1, 0.03, 0.5)], at: t0 + 60 * ms) + c.frame([down(2, 0.03, 0.5)], at: t0 + 70 * ms)
        #expect(hasStart(fresh))                                                   // a genuinely new touch can claim again
    }

    @Test func tapDisablementEndsTheClaimAndNothingResurrectsItAfterResync() {
        var c = PadCoordinator.withClaim()
        let ev = c.handle(.modifierSourceLost(.tapDisabled, atNs: t0 + 10 * ms))
        #expect(hasEnd(ev, .modifierUnverified) && !c.model.armed)
        c.key(rawRCmd, code: 54, at: t0 + 11 * ms)                                 // events during the unverified window are ignored for trust
        #expect(!c.model.armed)
        let ev2 = c.snap(rawRCmd, at: t0 + 12 * ms)                                // resynced: key still held
        #expect(ev2 == [.activated(fingersAlreadyDown: 1)])
        #expect(c.model.candidate == nil)                                          // the finger that was claiming is not re-claimed
        #expect(c.permit(nowNs: t0 + 13 * ms) == .denied(.noCandidate))
    }

    @Test func aMissedReleaseEventIsCaughtByTheNextSnapshotAndEndsTheClaim() {
        var c = PadCoordinator.withClaim()
        let ev = c.snap(rawNone, at: t0 + 50 * ms)
        #expect(hasEnd(ev, .modifierReleased) && !c.model.armed && c.sync.snapshotCorrections == 1)
    }

    @Test func inconsistentFlagsInAnEventDisarmAndWaitForASnapshot() {
        var c = PadCoordinator.withClaim()
        let ev = c.key(rawGenericOnly, code: 54, at: t0 + 5 * ms)
        #expect(hasEnd(ev, .modifierUnverified) && !c.model.armed)
        c.snap(rawRCmd, at: t0 + 6 * ms)
        #expect(c.model.armed && c.sync.isVerified)
    }

    @Test func tickCadenceIsBoundedAndIdleVerifiedStateHasNoTimer() {
        var c = PadCoordinator()
        #expect(c.verificationTickIntervalNs == c.limits.verifyRetryNs)            // unverified: retry
        c.snap(rawNone, at: t0)
        #expect(c.verificationTickIntervalNs == nil)                               // verified + idle: no polling
        c.snap(rawRCmd, at: t0 + ms)
        #expect(c.verificationTickIntervalNs == c.limits.verifyIntervalArmedNs)    // armed: fast verification
        c.handle(.emergencyDisable(atNs: t0 + 2 * ms))
        #expect(c.verificationTickIntervalNs == nil)
    }
}

@Suite struct SuppressionPermitTests {
    @Test func allowedOnlyWhenEveryConditionHolds() {
        let c = PadCoordinator.withClaim()
        #expect(c.permit(nowNs: t0 + 10 * ms) == .allowed(Candidate(key: ContactKey(device: 0, id: 1), zone: .left)))
    }

    @Test func notArmedOrNoCandidateIsDenied() {
        var c = PadCoordinator()
        #expect(c.permit(nowNs: t0) == .denied(.notArmed))
        c.snap(rawRCmd, at: t0)
        #expect(c.permit(nowNs: t0 + ms) == .denied(.noCandidate))
    }

    @Test func staleModifierVerificationIsDenied() {
        var c = PadCoordinator.withClaim()
        c.frame([], at: t0 + 290 * ms)                                             // touch data fresh, verification 300 ms old
        #expect(c.permit(nowNs: t0 + 300 * ms) == .denied(.modifierStale))
        c.snap(rawRCmd, at: t0 + 301 * ms)                                         // a verification tick restores permission
        #expect(c.permit(nowNs: t0 + 302 * ms) != .denied(.modifierStale))
    }

    @Test func staleTouchInputIsDenied() {
        var c = PadCoordinator.withClaim()
        c.snap(rawRCmd, at: t0 + 290 * ms)                                         // verification fresh, no frame for 290 ms
        #expect(c.permit(nowNs: t0 + 300 * ms) == .denied(.inputStale))
        c.frame([], at: t0 + 301 * ms)                                             // heartbeat frame (no events) restores it
        #expect(c.permit(nowNs: t0 + 302 * ms) != .denied(.inputStale))
    }

    @Test func aFrameThatWaitedTooLongInTheQueueCannotStartAClaim() {
        var c = PadCoordinator(); c.snap(rawRCmd, at: t0)
        let ev = c.frame([down(1, 0.03, 0.5)], at: t0 + ms, lag: 250 * ms)         // processed 250 ms after its callback
        #expect(!hasStart(ev) && c.model.candidate == nil)
    }

    @Test func reenableWithoutAPriorDisableIsANoOpAndNeverLeavesAnArmedPadUnverified() {
        // Found by the randomised invariant test: this used to drop modifier trust while leaving the pad armed.
        var c = PadCoordinator.withClaim()
        #expect(c.handle(.emergencyReenable(atNs: t0 + ms)).isEmpty)
        #expect(c.sync.isVerified && c.model.armed && c.model.candidate != nil)
    }

    @Test func emergencyDisableDeniesEverythingUntilExplicitlyReenabledAndReverified() {
        var c = PadCoordinator.withClaim()
        let ev = c.handle(.emergencyDisable(atNs: t0 + ms))
        #expect(hasEnd(ev, .reset) && !c.model.armed)
        c.snap(rawRCmd, at: t0 + 2 * ms); c.frame([down(2, 0.03, 0.5)], at: t0 + 3 * ms)
        #expect(!c.model.armed && c.permit(nowNs: t0 + 4 * ms) == .denied(.emergencyDisabled))
        c.handle(.emergencyReenable(atNs: t0 + 10 * ms))
        #expect(!c.model.armed && !c.sync.isVerified)                              // still needs a verified snapshot
        c.snap(rawRCmd, at: t0 + 11 * ms)
        #expect(c.model.armed)
    }
}

@Suite struct EventOrderingTests {
    @Test func aTouchProcessedBeforeTheModifierPressIsNeverClaimed() {
        var c = PadCoordinator(); c.snap(rawNone, at: t0)
        c.frame([down(1, 0.03, 0.5)], at: t0 + ms)                                 // arrives first although the user pressed ⌘ first
        let ev = c.key(rawRCmd, code: 54, at: t0 + 2 * ms)
        #expect(ev == [.activated(fingersAlreadyDown: 1)] && c.model.candidate == nil)
    }

    @Test func aLateModifierReleaseIsCaughtByTheVerificationSnapshot() {
        var c = PadCoordinator.withClaim()
        c.frame([move(1, 0.03, 0.6)], at: t0 + 8 * ms)                             // frames keep flowing; release event is delayed
        c.frame([move(1, 0.03, 0.7)], at: t0 + 16 * ms)
        #expect(c.model.candidate != nil)
        let ev = c.snap(rawNone, at: t0 + 50 * ms)                                 // 50 ms tick reads the real state
        #expect(hasEnd(ev, .modifierReleased))
    }

    @Test func ifNeitherTheReleaseEventNorTheTickArrivesPermissionExpiresOnItsOwn() {
        var c = PadCoordinator.withClaim()
        for i in 1...40 { c.frame([move(1, 0.03, 0.5 + Float(i) * 0.001)], at: t0 + UInt64(i) * 8 * ms) }   // frames, but no verification
        #expect(c.permit(nowNs: t0 + 150 * ms) != .denied(.modifierStale))
        #expect(c.permit(nowNs: t0 + 320 * ms) == .denied(.modifierStale))         // 320 ms since the last verification
    }

    @Test func releaseBeforeLiftAndLiftBeforeReleaseBothEndTheClaimExactlyOnce() {
        var a = PadCoordinator.withClaim()
        let a1 = a.key(rawNone, code: 54, at: t0 + 10 * ms), a2 = a.frame([up(1, 0.03, 0.5)], at: t0 + 11 * ms)
        var b = PadCoordinator.withClaim()
        let b1 = b.frame([up(1, 0.03, 0.5)], at: t0 + 10 * ms), b2 = b.key(rawNone, code: 54, at: t0 + 11 * ms)
        #expect(hasEnd(a1, .modifierReleased) && !hasEnd(a2, .lifted) && a.model.candidate == nil)
        #expect(hasEnd(b1, .lifted) && !hasEnd(b2, .modifierReleased) && b.model.candidate == nil)
    }

    @Test func olderStampedInputsAreProcessedInArrivalOrderAndOnlyEverFailClosed() {
        var c = PadCoordinator.withClaim(at: t0 + 100 * ms)
        c.key(rawRCmd, code: 54, at: t0)                                           // stamped before the snapshot, arrives after
        #expect(c.sync.verifiedAtNs == t0 + 100 * ms)
        #expect(c.permit(nowNs: t0 + 110 * ms) != .denied(.modifierStale))
    }

    @Test func randomInterleavingsNeverBreakTheSafetyInvariants() {
        var g = SystemRandomNumberGenerator()
        let raws = [rawNone, rawRCmd, rawLCmd, rawGenericOnly]
        for _ in 0..<400 {
            var c = PadCoordinator(); var t = t0
            var down_ = Set<Int32>()
            for _ in 0..<120 {
                t += UInt64.random(in: 1...120, using: &g) * ms
                switch Int.random(in: 0..<12, using: &g) {
                case 0, 1: c.snap(raws.randomElement(using: &g)!, at: t)
                case 2: c.key(raws.randomElement(using: &g)!, code: [54, 55, 56].randomElement(using: &g)!, at: t)
                case 3: c.handle(.modifierSourceLost([.tapDisabled, .wake, .sleep].randomElement(using: &g)!, atNs: t))
                case 4:
                    c.handle(.reset(.wake, atNs: t)); down_ = []
                    #expect(!c.model.armed && c.model.candidate == nil && c.model.touchingCount == 0)
                case 5, 6:
                    let id = Int32.random(in: 0..<4, using: &g)
                    if !down_.contains(id) {
                        down_.insert(id)
                        c.frame([down(id, Float.random(in: 0...1, using: &g), Float.random(in: 0...1, using: &g), mid: Bool.random(using: &g))],
                                at: t, lag: Bool.random(using: &g) ? 0 : 250 * ms)
                    }
                case 7:
                    if let id = down_.randomElement(using: &g) { c.frame([move(id, Float.random(in: 0...1, using: &g), 0.5)], at: t) }
                case 8:
                    if let id = down_.randomElement(using: &g) { down_.remove(id); c.frame([up(id, 0.5, 0.5)], at: t) }
                case 9: c.frame([], at: t)
                case 10: if Int.random(in: 0..<10, using: &g) == 0 { c.handle(.emergencyDisable(atNs: t)); down_ = [] }
                default: if Int.random(in: 0..<4, using: &g) == 0 { c.handle(.emergencyReenable(atNs: t)) }
                }
                if !c.sync.isVerified { #expect(!c.model.armed) }
                if c.emergencyDisabled { #expect(!c.model.armed && c.permit(nowNs: t) == .denied(.emergencyDisabled)) }
                if case .allowed(let cand) = c.permit(nowNs: t) {
                    #expect(c.model.armed && c.model.candidate == cand && c.sync.isVerified && !c.emergencyDisabled)
                    #expect(c.model.touchingCount == 1)
                    #expect(c.sync.verificationAge(nowNs: t) <= c.limits.maxVerificationAgeNs)
                    #expect(t - (c.lastValidFrameNs(device: cand.key.device) ?? 0) <= c.limits.maxInputSilenceNs)
                }
            }
        }
    }
}
