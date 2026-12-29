import Foundation
import Testing
@testable import HoldPadCore

// Review finding 2: cross-thread ordering. Timestamps are OBSERVATION times (callback entry on one monotonic clock), not physical
// times; ambiguity is resolved by DENYING. Deterministic: inputs are delivered to the coordinator in explicit (often "wrong") orders.

private let ms: UInt64 = 1_000_000
private let t0: UInt64 = 50_000 * ms
private let rawNone: UInt64 = 0x100
private let rawRCmd: UInt64 = 0x100000 | 0x10 | 0x100

private func down(_ id: Int32, _ x: Float = 0.03, _ y: Float = 0.5) -> TouchEvent { TouchEvent(kind: .down, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0) }
private func hasStart(_ evs: [PadEvent]) -> Bool { evs.contains { if case .candidateStarted = $0 { true } else { false } } }
private func hasActivation(_ evs: [PadEvent]) -> Bool { evs.contains { if case .activated = $0 { true } else { false } } }

private extension PadCoordinator {
    static func verifiedIdle(guardNs: UInt64? = nil) -> PadCoordinator {
        var c = PadCoordinator()
        if let g = guardNs { c.limits.activationGuardNs = g }
        c.handle(.modifierSnapshot(raw: rawNone, atNs: t0))
        return c
    }
    @discardableResult mutating func press(at t: UInt64) -> [PadEvent] { handle(.modifierEvent(raw: rawRCmd, keycode: 54, atNs: t)) }
    @discardableResult mutating func release(at t: UInt64) -> [PadEvent] { handle(.modifierEvent(raw: rawNone, keycode: 54, atNs: t)) }
    @discardableResult mutating func snap(_ raw: UInt64, at t: UInt64) -> [PadEvent] { handle(.modifierSnapshot(raw: raw, atNs: t)) }
    /// A frame OBSERVED at `observed`, PROCESSED at `processed` (default: promptly).
    @discardableResult mutating func touch(_ evs: [TouchEvent], observed: UInt64, processed: UInt64? = nil) -> [PadEvent] {
        handle(.touchFrame(device: 0, events: evs, frameNs: observed, receivedNs: processed ?? observed))
    }
}

@Suite struct ActivationTimestampTests {
    @Test func aTouchObservedBeforeActivationButProcessedAfterItIsNeverEligible() {
        var c = PadCoordinator.verifiedIdle()
        c.press(at: t0 + 100 * ms)                                                   // activation processed FIRST
        let ev = c.touch([down(1)], observed: t0 + 90 * ms, processed: t0 + 110 * ms)  // but the finger was observed 10 ms earlier
        #expect(!hasStart(ev) && c.model.candidate == nil)
        #expect(ev.contains(.touchDown(ContactKey(device: 0, id: 1), zone: .left, eligible: false)))
    }

    @Test func aTouchObservedWellAfterActivationIsEligible() {
        var c = PadCoordinator.verifiedIdle()
        c.press(at: t0 + 100 * ms)
        #expect(hasStart(c.touch([down(1)], observed: t0 + 151 * ms)))      // 51 ms after the press: beyond the 50 ms guard
    }

    @Test func theGuardWindowIsAmbiguousAndDeniedIncludingTheExactBoundaryAndTheSameInstant() {
        for dt: UInt64 in [0, 1, 10, 19, 20, 21, 35, 49, 50] {                          // default guard = 50 ms (was 20 ms until 2026-12-28); must be STRICTLY more
            var c = PadCoordinator.verifiedIdle(); c.press(at: t0 + 100 * ms)
            #expect(!hasStart(c.touch([down(1)], observed: t0 + 100 * ms + dt * ms)), "dt=\(dt) ms must be denied")
        }
        var ok = PadCoordinator.verifiedIdle(); ok.press(at: t0 + 100 * ms)
        #expect(hasStart(ok.touch([down(1)], observed: t0 + 100 * ms + 50 * ms + 1)))
        var zero = PadCoordinator.verifiedIdle(guardNs: 0); zero.press(at: t0 + 100 * ms)
        #expect(!hasStart(zero.touch([down(1)], observed: t0 + 100 * ms)))               // even with no guard, a tie is denied
    }

    @Test func activationByASnapshotUsesTheSnapshotsStampSoEarlierTouchesAreDenied() {
        var c = PadCoordinator.verifiedIdle()
        c.snap(rawRCmd, at: t0 + 200 * ms)                                             // key was held for ages; the pad arms at the snapshot's stamp
        #expect(!hasStart(c.touch([down(1)], observed: t0 + 150 * ms, processed: t0 + 210 * ms)))
        var d = PadCoordinator.verifiedIdle(); d.snap(rawRCmd, at: t0 + 200 * ms)
        #expect(hasStart(d.touch([down(1)], observed: t0 + 260 * ms)))
    }

    @Test func theActivationStampIsDroppedOnDisarmAndRefreshedOnReArm() {
        var c = PadCoordinator.verifiedIdle()
        c.press(at: t0 + 100 * ms); c.release(at: t0 + 200 * ms); c.press(at: t0 + 400 * ms)
        #expect(c.model.armedAtNs == t0 + 400 * ms)
        #expect(!hasStart(c.touch([down(1)], observed: t0 + 300 * ms, processed: t0 + 410 * ms)))   // observed during the earlier arming window
    }
}

@Suite struct DelayedModifierEventTests {
    @Test func delayedPressAndReleaseBehindANewerSnapshotAreDroppedWithNoTransientActivation() {
        var c = PadCoordinator.verifiedIdle()
        let a = c.snap(rawNone, at: t0 + 500 * ms)                                     // read AFTER both events happened (shows: released)
        let p = c.press(at: t0 + 300 * ms)                                             // delayed: stamped earlier than the snapshot
        let r = c.release(at: t0 + 400 * ms)
        #expect(!hasActivation(a + p + r) && !c.model.armed)
        #expect(c.sync.staleObservationsDropped == 2 && c.sync.isVerified && c.sync.state.down.isEmpty)
    }

    @Test func aDelayedPressCannotRestoreOutdatedStateAfterASnapshotShowedItReleased() {
        var c = PadCoordinator.verifiedIdle()
        c.press(at: t0 + 100 * ms); #expect(c.model.armed)
        c.snap(rawNone, at: t0 + 300 * ms); #expect(!c.model.armed)
        let ev = c.press(at: t0 + 200 * ms)                                            // an older press arrives late
        #expect(ev.isEmpty && !c.model.armed && c.sync.staleObservationsDropped == 1)
    }

    @Test func anEventNewerThanTheSnapshotStillApplies() {
        var c = PadCoordinator.verifiedIdle()
        c.snap(rawNone, at: t0 + 500 * ms)
        #expect(hasActivation(c.press(at: t0 + 510 * ms)) && c.model.armed)
    }

    @Test func stampThenReadMakesDroppingSafe_aSnapshotStampedBeforeAnEventNeverHidesIt() {
        // snapshot stamped at 500 (read just after); an event stamped 500 or later is applied, never dropped
        var c = PadCoordinator.verifiedIdle()
        c.snap(rawNone, at: t0 + 500 * ms)
        #expect(hasActivation(c.press(at: t0 + 500 * ms)))                              // equal stamp: applied
    }

    @Test func everyProcessingOrderOfPressReleaseAndANewerSnapshotEndsReleasedAndVerified() {
        let orders: [[Int]] = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]   // 0 = press@300, 1 = release@400, 2 = snapshot(none)@500
        for order in orders {
            var c = PadCoordinator.verifiedIdle()
            var evs: [PadEvent] = []
            for step in order {
                switch step {
                case 0: evs += c.press(at: t0 + 300 * ms)
                case 1: evs += c.release(at: t0 + 400 * ms)
                default: evs += c.snap(rawNone, at: t0 + 500 * ms)
                }
            }
            #expect(!c.model.armed && c.sync.isVerified && c.sync.state.down.isEmpty, "order \(order)")
            // if the snapshot is processed first, the older events are outdated and must cause no activation at all
            if order.first == 2 { #expect(!hasActivation(evs), "order \(order) activated transiently") }
        }
    }

    @Test func everyProcessingOrderOfAPressAndALaterTouchOnlyClaimsWhenThePressIsProcessedFirst() {
        // press observed @100, a finger observed @160 (more than the 50 ms guard later).
        for pressFirst in [true, false] {
            var c = PadCoordinator.verifiedIdle()
            var claimed = false
            if pressFirst { c.press(at: t0 + 100 * ms); claimed = hasStart(c.touch([down(1)], observed: t0 + 160 * ms)) }
            else { claimed = hasStart(c.touch([down(1)], observed: t0 + 160 * ms)); c.press(at: t0 + 100 * ms) }   // finger processed while disarmed
            #expect(claimed == pressFirst, "pressFirst=\(pressFirst)")
        }
    }

    @Test func everyProcessingOrderOfAnEarlierTouchAndAPressNeverClaims() {
        // finger observed @90 (before the press @100): never a claim, whatever order the queue delivered them in
        for pressFirst in [true, false] {
            var c = PadCoordinator.verifiedIdle()
            var claimed = false
            if pressFirst { c.press(at: t0 + 100 * ms); claimed = hasStart(c.touch([down(1)], observed: t0 + 90 * ms)) }
            else { claimed = hasStart(c.touch([down(1)], observed: t0 + 90 * ms)); claimed = claimed || hasStart(c.press(at: t0 + 100 * ms)) }
            #expect(!claimed && c.model.candidate == nil, "pressFirst=\(pressFirst)")
        }
    }
}

@Suite struct InvalidFrameAndHeartbeatTests {
    @Test func anInvalidFrameRevokesTheClaimForgetsContactsAndNeverRenewsAHeartbeat() {
        var c = PadCoordinator.verifiedIdle(guardNs: 0)
        c.press(at: t0 + 10 * ms)
        c.touch([down(1)], observed: t0 + 20 * ms)
        #expect(c.model.candidate != nil && c.lastValidFrameNs(device: 0) == t0 + 20 * ms)
        let ev = c.handle(.touchFrameInvalid(device: 0, atNs: t0 + 30 * ms))
        #expect(ev.contains { if case .candidateEnded(_, .invalidInput) = $0 { true } else { false } })
        #expect(c.model.candidate == nil && c.model.touchingCount == 0 && c.model.armed)      // pad stays armed, contacts forgotten
        #expect(c.lastValidFrameNs(device: 0) == nil && c.invalidFrames == 1)
        #expect(c.permit(nowNs: t0 + 31 * ms) == .denied(.noCandidate))
    }

    @Test func aFingerStillOnThePadAfterAnInvalidFrameReappearsAsMidTouchAndNeverClaims() {
        var c = PadCoordinator.verifiedIdle(guardNs: 0)
        c.press(at: t0 + 10 * ms); c.touch([down(1)], observed: t0 + 20 * ms)
        c.handle(.touchFrameInvalid(device: 0, atNs: t0 + 30 * ms))
        let rejoin = TouchEvent(kind: .down, deviceIndex: 0, identifier: 1, x: 0.03, y: 0.5, timestamp: 0, joinedMidTouch: true)   // tracker was reset
        #expect(!hasStart(c.touch([rejoin], observed: t0 + 40 * ms)))
    }

    @Test func onlyTheClaimingDevicesValidFramesCountAsItsHeartbeat() {
        var c = PadCoordinator.verifiedIdle(guardNs: 0)
        c.press(at: t0 + 10 * ms); c.touch([down(1)], observed: t0 + 20 * ms)
        var t = t0 + 20 * ms
        while t < t0 + 300 * ms {
            t += 8 * ms
            c.handle(.touchFrame(device: 1, events: [], frameNs: t, receivedNs: t))               // the OTHER device keeps delivering
            if t % (48 * ms) < 8 * ms { c.snap(rawRCmd, at: t) }                                  // verification stays fresh
        }
        #expect(c.permit(nowNs: t) == .denied(.inputStale))
        #expect(c.lastValidFrameNs(device: 0) == t0 + 20 * ms && c.lastValidFrameNs(device: 1) == t)
    }

    @Test func aValidFrameAfterAnInvalidOneRestoresTheHeartbeatButNotTheLostClaim() {
        var c = PadCoordinator.verifiedIdle(guardNs: 0)
        c.press(at: t0 + 10 * ms); c.touch([down(1)], observed: t0 + 20 * ms)
        c.handle(.touchFrameInvalid(device: 0, atNs: t0 + 30 * ms))
        c.touch([], observed: t0 + 40 * ms)
        #expect(c.lastValidFrameNs(device: 0) == t0 + 40 * ms && c.model.candidate == nil)
    }

    @Test func forgetTouchesOnTheBareModelIsIdempotentAndKeepsThePadArmed() {
        var m = PadModel(); _ = m.modifiers(ModifierState([.rightCommand]), atNs: 1)
        _ = m.frame([down(1)], context: FrameContext(frameNs: 5))
        #expect(m.candidate != nil)
        #expect(m.forgetTouches().count == 1 && m.candidate == nil && m.touchingCount == 0 && m.armed)
        #expect(m.forgetTouches().isEmpty)
    }
}

/// The activation guard was raised from 20 ms to 50 ms (user-approved 2026-12-28). It is a PROVISIONAL floor, not a measured bound on skew.
@Suite struct ActivationGuardRegressionTests {
    private func claimGap(_ gapNs: UInt64, guardNs: UInt64? = nil, viaSnapshot: Bool = false) -> Bool {
        var c = PadCoordinator.verifiedIdle(guardNs: guardNs)
        if viaSnapshot { c.snap(rawRCmd, at: t0 + 100 * ms) } else { c.press(at: t0 + 100 * ms) }
        return hasStart(c.touch([down(1)], observed: t0 + 100 * ms + gapNs))
    }

    @Test func theDefaultGuardIsAtLeast50msAndIsDocumentedAsTheProvisionalConstant() {
        #expect(CoordinatorLimits().activationGuardNs == 50 * ms)
        #expect(CoordinatorLimits().activationGuardNs >= 50 * ms)
        #expect(CoordinatorLimits.provisionalActivationGuardNs == 50 * ms)
        #expect(PadCoordinator().limits.activationGuardNs == 50 * ms)
    }

    @Test func gapsThatUsedToBeAcceptedWith20msAreNowDenied_andOnlyStrictlyMoreThan50msIsEligible() {
        for gap in [0, 1, 20, 21, 25, 35, 49] as [UInt64] { #expect(!claimGap(gap * ms), "\(gap) ms must be denied") }
        #expect(!claimGap(50 * ms) && !claimGap(50 * ms, viaSnapshot: true), "exactly 50 ms is the boundary and is denied")
        #expect(!claimGap(50 * ms - 1) && claimGap(50 * ms + 1) && claimGap(50 * ms + 1, viaSnapshot: true))
        #expect(claimGap(51 * ms) && claimGap(120 * ms))
    }

    @Test func intendedUseAtNaturalSpeedIsUnaffected_theObservedHumanGapsWereAboutThreeTimesTheFloorOrMore() {
        for gap in [309, 488, 644] as [UInt64] { #expect(claimGap(gap * ms), "observed natural-speed gap \(gap) ms") }
    }

    @Test func anExplicitSmallerGuardStillWorksForTestsButATieIsAlwaysDenied() {
        #expect(claimGap(21 * ms, guardNs: 20 * ms))
        #expect(!claimGap(0, guardNs: 0))
    }

    @Test func theGuardRunsOnObservationStampsNotOnProcessingTime() {
        var c = PadCoordinator.verifiedIdle(); c.press(at: t0 + 100 * ms)
        // observed 60 ms after the press, processed 40 ms later (within the frame-lag limit): eligible
        #expect(hasStart(c.touch([down(1)], observed: t0 + 160 * ms, processed: t0 + 200 * ms)))
        // observed 30 ms after the press: denied, however promptly or late it is processed
        for processed in [130, 150, 200] as [UInt64] {
            var d = PadCoordinator.verifiedIdle(); d.press(at: t0 + 100 * ms)
            #expect(!hasStart(d.touch([down(1)], observed: t0 + 130 * ms, processed: t0 + processed * ms)), "processed at +\(processed) ms")
        }
    }

    @Test func randomisedGapsClaimIffStrictlyBeyondTheGuard() {
        var g = SystemRandomNumberGenerator()
        for _ in 0..<2_000 {
            let gap = UInt64.random(in: 0...200_000_000, using: &g)
            #expect(claimGap(gap, viaSnapshot: Bool.random(using: &g)) == (gap > 50 * ms), "gap \(gap) ns")
        }
    }
}
