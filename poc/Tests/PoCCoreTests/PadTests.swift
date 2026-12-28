import Foundation
import Testing
@testable import PoCCore

// Synthetic logic tests only; real keyboard/trackpad behaviour is verified by the guided hardware run.

@Suite struct ModifierDecoderTests {
    // Realistic raw flag values: generic mask | device bit (| other housekeeping bits)
    static let rCmd: UInt64 = 0x100000 | 0x10 | 0x100        // 0x100 = nonCoalesced bit seen in practice
    static let lCmd: UInt64 = 0x100000 | 0x08 | 0x100
    static let bothCmd: UInt64 = 0x100000 | 0x18

    @Test func distinguishesLeftAndRightCommand() {
        #expect(ModifierDecoder.state(fromFlags: Self.rCmd).down == [.rightCommand])
        #expect(ModifierDecoder.state(fromFlags: Self.lCmd).down == [.leftCommand])
        #expect(ModifierDecoder.state(fromFlags: Self.bothCmd).down == [.leftCommand, .rightCommand])
        #expect(ModifierDecoder.state(fromFlags: 0).down.isEmpty)
    }

    @Test func decodesAllEightSidedKeysAndFn() {
        let cases: [(ModifierKey, UInt64)] = [(.leftControl, 0x40001), (.rightControl, 0x42000), (.leftShift, 0x20002), (.rightShift, 0x20004),
                                              (.leftCommand, 0x100008), (.rightCommand, 0x100010), (.leftOption, 0x80020), (.rightOption, 0x80040)]
        for (k, raw) in cases { #expect(ModifierDecoder.state(fromFlags: raw).down == [k], "\(k)") }
        #expect(ModifierDecoder.state(fromFlags: ModifierDecoder.fnMask).down == [.fn])
    }

    @Test func detectsUndeliveredDeviceBits() {
        let genericOnly: UInt64 = 0x100000                       // ⌘ generic mask but no side bit
        #expect(!ModifierDecoder.isConsistent(genericOnly))
        #expect(ModifierDecoder.anyGenericMask(genericOnly) && !ModifierDecoder.anyDeviceBit(genericOnly))
        #expect(ModifierDecoder.isConsistent(Self.rCmd) && ModifierDecoder.isConsistent(0))
    }

    @Test func keycodeTrackerAgreesWithBitsAcrossASequence() {
        var t = KeycodeModifierTracker()
        #expect(t.apply(keycode: 54, rawFlags: Self.rCmd).down == [.rightCommand])
        #expect(t.apply(keycode: 55, rawFlags: Self.bothCmd).down == [.leftCommand, .rightCommand])
        #expect(t.apply(keycode: 54, rawFlags: Self.lCmd).down == [.leftCommand])
        #expect(t.apply(keycode: 55, rawFlags: 0).down.isEmpty)
    }

    @Test func keycodeTrackerResyncsWhenAnEventWasMissed() {
        var t = KeycodeModifierTracker()
        t.apply(keycode: 54, rawFlags: Self.rCmd)
        // release event lost; next unrelated event shows no command mask → state must clear
        #expect(t.apply(keycode: 56, rawFlags: 0x20002).down == [.leftShift])
    }

    @Test func keyCodeMapCoversAllModifiers() {
        let codes = [54, 55, 56, 58, 59, 60, 61, 62, 63]
        #expect(Set(codes.compactMap(ModifierDecoder.key(forKeycode:))).count == 9)
        #expect(ModifierDecoder.key(forKeycode: 8) == nil)   // 'c' is not a modifier
    }

    @Test func triggerIsExactByDefault() {
        let t = Trigger.rightCommand
        #expect(t.isActive(ModifierState([.rightCommand])))
        #expect(!t.isActive(ModifierState([.leftCommand])))
        #expect(!t.isActive(ModifierState([.rightCommand, .leftCommand])))
        #expect(!t.isActive(ModifierState([.rightCommand, .rightShift])))
        #expect(Trigger(keys: [.rightCommand], allowExtraModifiers: true).isActive(ModifierState([.rightCommand, .rightShift])))
        #expect(!Trigger(keys: []).isActive(ModifierState()))
    }
}

@Suite struct ZoneTests {
    let g = ZoneGeometry()
    @Test func classifiesDefaultZones() {
        #expect(g.zone(x: 0.5, y: 0.5) == .center)
        #expect(g.zone(x: 0.02, y: 0.5) == .left)
        #expect(g.zone(x: 0.98, y: 0.5) == .right)
        #expect(g.zone(x: 0.5, y: 0.97) == .top)
        #expect(g.zone(x: 0.5, y: 0.03) == .center)      // bottom disabled by default
    }
    @Test func cornersFollowPrecedenceTopOverSides() {
        #expect(g.zone(x: 0.01, y: 0.99) == .top)
        #expect(ZoneGeometry(bottomBand: 0.15).zone(x: 0.01, y: 0.01) == .bottom)
    }
    @Test func boundariesAreInclusiveOnTheEdgeSide() {
        #expect(g.zone(x: 0.12, y: 0.5) == .left)
        #expect(g.zone(x: 0.1201, y: 0.5) == .center)
        #expect(g.zone(x: 0.5, y: 0.85) == .top)
        #expect(g.zone(x: 0.5, y: 0.8499) == .center)
    }
    @Test func nonFiniteIsNilAndOutOfRangeClamps() {
        #expect(g.zone(x: .nan, y: 0.5) == nil && g.zone(x: 0.5, y: .infinity) == nil)
        #expect(g.zone(x: -0.3, y: 0.5) == .left && g.zone(x: 1.4, y: 0.5) == .right && g.zone(x: 0.5, y: 2) == .top)
    }
    @Test func validation() {
        #expect(g.isValid)
        #expect(!ZoneGeometry(leftBand: 0.6, rightBand: 0.5).isValid)
        #expect(!ZoneGeometry(topBand: 0.6, bottomBand: 0.5).isValid)
        #expect(!ZoneGeometry(leftBand: 0).isValid)
    }
}

@Suite struct PadModelTests {
    typealias K = ContactKey
    func down(_ id: Int32, _ x: Float, _ y: Float) -> TouchEvent { TouchEvent(kind: .down, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0) }
    func move(_ id: Int32, _ x: Float, _ y: Float) -> TouchEvent { TouchEvent(kind: .move, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0) }
    func up(_ id: Int32, _ x: Float, _ y: Float) -> TouchEvent { TouchEvent(kind: .up(.stateLeftTouching), deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0) }
    let R = ModifierState([.rightCommand]), none = ModifierState(), L = ModifierState([.leftCommand])

    @Test func activationAndDeactivationFollowTrigger() {
        var m = PadModel()
        #expect(m.modifiers(R) == [.activated(fingersAlreadyDown: 0)] && m.armed)
        #expect(m.modifiers(R).isEmpty)                                   // no change → no event
        #expect(m.modifiers(none) == [.deactivated(hadCandidate: false)] && !m.armed)
        #expect(m.modifiers(L).isEmpty && !m.armed)                       // left ⌘ never arms
    }

    @Test func eligibleSingleFingerBecomesCandidateInItsStartZone() {
        var m = PadModel(); _ = m.modifiers(R)
        let ev = m.touch(down(1, 0.03, 0.5))
        #expect(ev.contains(.candidateStarted(Candidate(key: K(device: 0, id: 1), zone: .left))))
        #expect(m.candidate?.zone == .left)
    }

    @Test func fingerAlreadyDownAtActivationIsIneligibleUntilItLifts() {
        var m = PadModel()
        _ = m.touch(down(1, 0.5, 0.5))
        #expect(m.modifiers(R) == [.activated(fingersAlreadyDown: 1)])
        #expect(m.candidate == nil)
        _ = m.touch(move(1, 0.03, 0.5))
        #expect(m.candidate == nil)                                       // still ineligible even when moved into an edge
        _ = m.touch(up(1, 0.03, 0.5))
        let ev = m.touch(down(2, 0.5, 0.5))
        #expect(ev.contains(.candidateStarted(Candidate(key: K(device: 0, id: 2), zone: .center))))
    }

    @Test func zoneIsLockedAtTouchDownAndCrossingsAreReported() {
        var m = PadModel(); _ = m.modifiers(R)
        _ = m.touch(down(1, 0.5, 0.5))
        let ev = m.touch(move(1, 0.05, 0.5))
        #expect(ev == [.zoneCrossed(K(device: 0, id: 1), from: .center, to: .left, eligible: true)])
        #expect(m.candidate?.zone == .center)                              // not re-routed
        let end = m.touch(up(1, 0.05, 0.5))
        #expect(end.contains(.touchUp(K(device: 0, id: 1), startZone: .center, endZone: .left, eligible: true)))
        #expect(end.contains(.candidateEnded(Candidate(key: K(device: 0, id: 1), zone: .center), .lifted)))
    }

    @Test func modifierReleaseEndsCandidateImmediately() {
        var m = PadModel(); _ = m.modifiers(R)
        _ = m.touch(down(1, 0.02, 0.4))
        let ev = m.modifiers(none)
        #expect(ev == [.candidateEnded(Candidate(key: K(device: 0, id: 1), zone: .left), .modifierReleased), .deactivated(hadCandidate: true)])
        _ = m.touch(move(1, 0.02, 0.6))
        #expect(m.candidate == nil)
        _ = m.modifiers(R)                                                 // re-arm with finger still down → ineligible
        #expect(m.candidate == nil)
    }

    @Test func secondFingerEndsCandidateAndDisqualifiesBothForever() {
        var m = PadModel(); _ = m.modifiers(R)
        _ = m.touch(down(1, 0.02, 0.5))
        let ev = m.touch(down(2, 0.5, 0.5))
        #expect(ev.contains(.candidateEnded(Candidate(key: K(device: 0, id: 1), zone: .left), .secondFinger)))
        _ = m.touch(up(2, 0.5, 0.5))
        #expect(m.candidate == nil)                                        // finger 1 alone must NOT resurrect a claim
        _ = m.touch(up(1, 0.02, 0.5))
        let ev2 = m.touch(down(3, 0.02, 0.5))
        #expect(ev2.contains(.candidateStarted(Candidate(key: K(device: 0, id: 3), zone: .left))))
    }

    @Test func touchesWhileIdleAreTrackedButNeverCandidates() {
        var m = PadModel()
        let ev = m.touch(down(1, 0.02, 0.5))
        #expect(ev == [.touchDown(K(device: 0, id: 1), zone: .left, eligible: false)])
        #expect(m.touchingCount == 1 && m.candidate == nil)
    }

    @Test func fingersOnTwoDevicesCountAsMultiFinger() {
        var m = PadModel(); _ = m.modifiers(R)
        _ = m.touch(down(1, 0.02, 0.5))
        let other = TouchEvent(kind: .down, deviceIndex: 1, identifier: 1, x: 0.5, y: 0.5, timestamp: 0)
        let ev = m.touch(other)
        #expect(ev.contains { if case .candidateEnded(_, .secondFinger) = $0 { true } else { false } })
    }

    @Test func rapidToggleLeavesNoStuckState() {
        var m = PadModel()
        for _ in 0..<1000 { _ = m.modifiers(R); _ = m.modifiers(none) }
        #expect(!m.armed && m.candidate == nil)
        var a = 0, d = 0
        for _ in 0..<50 { for e in m.modifiers(R) { if case .activated = e { a += 1 } }; for e in m.modifiers(none) { if case .deactivated = e { d += 1 } } }
        #expect(a == 50 && d == 50)
    }

    @Test func extraModifierDisablesPadAndEndsCandidate() {
        var m = PadModel(); _ = m.modifiers(R)
        _ = m.touch(down(1, 0.5, 0.5))
        let ev = m.modifiers(ModifierState([.rightCommand, .rightShift]))   // e.g. ⌘⇧4 style shortcut
        #expect(!m.armed && ev.contains { if case .candidateEnded(_, .modifierReleased) = $0 { true } else { false } })
    }

    @Test func resetEndsCandidateAndForgetsContacts() {
        var m = PadModel(); _ = m.modifiers(R)
        _ = m.touch(down(1, 0.5, 0.5))
        let ev = m.reset()
        #expect(ev.contains { if case .candidateEnded = $0 { true } else { false } } && m.touchingCount == 0)
    }

    @Test func randomisedSequencesKeepInvariants() {
        // Invariants: a candidate exists only when armed, exactly one finger is down and that finger is eligible.
        var g = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var m = PadModel()
            var down = Set<Int32>()
            for _ in 0..<60 {
                switch Int.random(in: 0..<5, using: &g) {
                case 0: _ = m.modifiers(Bool.random(using: &g) ? R : [none, L, ModifierState([.rightCommand, .leftShift])].randomElement(using: &g)!)
                case 1, 2:
                    let id = Int32.random(in: 0..<4, using: &g)
                    if !down.contains(id) { down.insert(id); _ = m.touch(down_(id, &g)) }
                case 3:
                    if let id = down.randomElement(using: &g) { _ = m.touch(move(id, Float.random(in: 0...1, using: &g), Float.random(in: 0...1, using: &g))) }
                default:
                    if let id = down.randomElement(using: &g) { down.remove(id); _ = m.touch(up(id, 0.5, 0.5)) }
                }
                if m.candidate != nil { #expect(m.armed && m.touchingCount == 1) }
                if !m.armed { #expect(m.candidate == nil) }
            }
        }
    }
    private func down_(_ id: Int32, _ g: inout SystemRandomNumberGenerator) -> TouchEvent { down(id, Float.random(in: 0...1, using: &g), Float.random(in: 0...1, using: &g)) }
}

@Suite struct PadGuidedScriptTests {
    @Test func rightCmdStepPassesOnPerfectData() {
        var s = PadStepStats()
        for _ in 0..<3 {
            s.ingest(.activated(fingersAlreadyDown: 0), touching: 0); s.ingest(.deactivated(hadCandidate: false), touching: 0)
            s.ingestModifier(old: .init(), new: .init([.rightCommand]), consistent: true, sourcesAgree: true)
            s.ingestModifier(old: .init([.rightCommand]), new: .init(), consistent: true, sourcesAgree: true)
        }
        let r = PadGuidedScript.steps(includeBottom: false).first { $0.id == "right-cmd" }!.evaluate(s, nil)
        #expect(r.allSatisfy { $0.passed != false }, "\(r)")
    }

    @Test func leftCmdStepFailsIfPadActivates() {
        var s = PadStepStats()
        s.ingest(.activated(fingersAlreadyDown: 0), touching: 0)
        let r = PadGuidedScript.steps(includeBottom: false).first { $0.id == "left-cmd" }!.evaluate(s, nil)
        #expect(r.contains { $0.passed == false })
    }

    @Test func qualityChecksCatchUndeliveredBits() {
        var s = PadStepStats()
        s.ingestModifier(old: .init(), new: .init(), consistent: false, sourcesAgree: false)
        let r = PadGuidedScript.steps(includeBottom: false).first { $0.id == "right-cmd" }!.evaluate(s, nil)
        #expect(r.filter { $0.passed == false }.count >= 2)
    }

    @Test func bottomStepOnlyWhenEnabled() {
        #expect(!PadGuidedScript.steps(includeBottom: false).contains { $0.id == "zone-bottom" })
        #expect(PadGuidedScript.steps(includeBottom: true).contains { $0.id == "zone-bottom" })
    }
}
