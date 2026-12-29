import Foundation
import Testing
@testable import HoldPadCore

// Regression tests for Phase 4C preparation, items 1 and 4 (reset disarms; frames are atomic).
// Synthetic logic tests only.

private typealias K = ContactKey
private let rightCmd = ModifierState([.rightCommand])
private let noMods = ModifierState()

private func down(_ id: Int32, _ x: Float, _ y: Float, mid: Bool = false, device: Int = 0) -> TouchEvent {
    TouchEvent(kind: .down, deviceIndex: device, identifier: id, x: x, y: y, timestamp: 0, joinedMidTouch: mid)
}
private func move(_ id: Int32, _ x: Float, _ y: Float) -> TouchEvent { TouchEvent(kind: .move, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0) }
private func up(_ id: Int32, _ x: Float, _ y: Float) -> TouchEvent { TouchEvent(kind: .up(.stateLeftTouching), deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0) }
private func startedClaim(_ evs: [PadEvent]) -> Bool { evs.contains { if case .candidateStarted = $0 { true } else { false } } }

@Suite struct PadFrameAtomicityTests {
    @Test func twoFingersInTheSameFrameNeverProduceEvenAMomentaryClaim() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        let ev = m.frame([down(1, 0.03, 0.5), down(2, 0.5, 0.5)])
        #expect(!startedClaim(ev))
        #expect(m.candidate == nil)
        #expect(ev.contains(.touchDown(K(device: 0, id: 1), zone: .left, eligible: false)))
        #expect(ev.contains(.touchDown(K(device: 0, id: 2), zone: .center, eligible: false)))
    }

    @Test func threeFingersInTheSameFrameAndTheLeftoverFingerNeverClaims() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        #expect(!startedClaim(m.frame([down(1, 0.03, 0.5), down(2, 0.5, 0.5), down(3, 0.6, 0.5)])))
        _ = m.frame([up(2, 0.5, 0.5), up(3, 0.6, 0.5)])
        #expect(m.touchingCount == 1 && m.candidate == nil)          // finger 1 stays disqualified
    }

    @Test func fingersOnTwoDevicesInOneFrameCallNeverClaim() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        #expect(!startedClaim(m.frame([down(1, 0.03, 0.5, device: 0), down(1, 0.5, 0.5, device: 1)])))
    }

    @Test func fingersLandingInSeparateFramesStillClaimThenReleaseImmediately() {
        // Documented residual: two fingers can land one frame (≈7.5 ms) apart. The first is a candidate for that one frame and the claim
        // ends the moment the second is seen. Only pointer-motion events are ever suppressed, so the cost is a few ms of frozen pointer.
        var m = PadModel(); _ = m.modifiers(rightCmd)
        #expect(startedClaim(m.frame([down(1, 0.03, 0.5)])))
        let ev = m.frame([down(2, 0.5, 0.5)])
        #expect(ev.contains(.candidateEnded(Candidate(key: K(device: 0, id: 1), zone: .left), .secondFinger)))
        #expect(m.candidate == nil)
    }

    @Test func liftAndLandInTheSameFrameIsTreatedAsMultiFinger() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        _ = m.frame([down(1, 0.03, 0.5)])
        let ev = m.frame([up(1, 0.03, 0.5), down(2, 0.5, 0.5)])         // lifts do not lower the in-frame peak
        #expect(!startedClaim(ev))
        #expect(ev.contains(.touchDown(K(device: 0, id: 2), zone: .center, eligible: false)))
        #expect(m.candidate == nil)
    }

    @Test func aFrameWithoutEventsChangesNothing() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        _ = m.frame([down(1, 0.03, 0.5)])
        #expect(m.frame([]).isEmpty && m.candidate != nil)
    }

    @Test func aFingerThatJoinedMidTouchIsNeverEligible() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        let ev = m.frame([down(1, 0.5, 0.5, mid: true)])
        #expect(!startedClaim(ev) && m.candidate == nil)
        #expect(ev == [.touchDown(K(device: 0, id: 1), zone: .center, eligible: false)])
    }

    @Test func aStaleFrameCanNeverStartAClaim() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        let ev = m.frame([down(1, 0.03, 0.5)], context: FrameContext(forceIneligible: true))
        #expect(!startedClaim(ev) && m.candidate == nil)
    }
}

@Suite struct PadResetTests {
    @Test func resetDisarmsEndsTheClaimAndForgetsContacts() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        _ = m.frame([down(1, 0.03, 0.5)])
        #expect(m.armed && m.candidate != nil)
        let ev = m.reset()
        #expect(ev == [.candidateEnded(Candidate(key: K(device: 0, id: 1), zone: .left), .reset), .deactivated(hadCandidate: true)])
        #expect(!m.armed && m.candidate == nil && m.touchingCount == 0)
    }

    @Test func resetWhileArmedWithoutAFingerStillDisarms() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        #expect(m.reset() == [.deactivated(hadCandidate: false)])
        #expect(!m.armed)
    }

    @Test func resetIsIdempotentAndQuietWhenAlreadyIdle() {
        var m = PadModel()
        #expect(m.reset().isEmpty && m.reset().isEmpty && !m.armed)
    }

    @Test func staleCallbacksForForgottenContactsAreIgnoredAndNewFingersAreNotEligible() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        _ = m.frame([down(1, 0.03, 0.5)])
        _ = m.reset()
        #expect(m.frame([move(1, 0.03, 0.9)]).isEmpty && m.frame([up(1, 0.03, 0.9)]).isEmpty)
        let ev = m.frame([down(2, 0.03, 0.5)])                            // pad is disarmed: nothing to claim
        #expect(!startedClaim(ev) && m.candidate == nil)
    }

    @Test func disarmKeepsContactsButMakesThemIneligibleForever() {
        var m = PadModel(); _ = m.modifiers(rightCmd)
        _ = m.frame([down(1, 0.03, 0.5)])
        let ev = m.disarm(.modifierUnverified)
        #expect(ev == [.candidateEnded(Candidate(key: K(device: 0, id: 1), zone: .left), .modifierUnverified), .deactivated(hadCandidate: true)])
        #expect(m.touchingCount == 1 && !m.armed)
        #expect(m.modifiers(rightCmd) == [.activated(fingersAlreadyDown: 1)] && m.candidate == nil)   // re-armed, finger stays ineligible
        #expect(m.disarm(.reset) == [.deactivated(hadCandidate: false)])   // no claim exists (finger ineligible): only deactivation
    }
}
