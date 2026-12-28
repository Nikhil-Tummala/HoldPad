import Foundation
import Testing
@testable import PoCCore

/// Replays the EVENT ORDER observed in the user's first real `padtest` run (2026-12-24) through the pure model and the
/// revised step checks. Coordinates are NOT the recorded ones (the first run's log printed zones, not x/y): they are
/// chosen only to land in the zone the log reports. Purpose: show the revised checks accept the behaviour that was really
/// observed, and that the zone check still rejects the real zone data. This is regression evidence, not hardware evidence.
private enum Item {
    case mods(Set<ModifierKey>)
    case down(Int32, Float, Float), move(Int32, Float, Float), up(Int32, Float, Float)
}

private func replay(_ items: [Item], startingArmed: Bool = false) -> PadStepStats {
    var m = PadModel()
    var s = PadStepStats(startingArmed: startingArmed)
    func feed(_ evs: [PadEvent]) { for e in evs { s.ingest(e, touching: m.touchingCount) } }
    func t(_ kind: TouchEvent.Kind, _ id: Int32, _ x: Float, _ y: Float) -> TouchEvent {
        TouchEvent(kind: kind, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0)
    }
    for it in items {
        switch it {
        case .mods(let keys): feed(m.modifiers(ModifierState(keys)))
        case .down(let id, let x, let y): feed(m.touch(t(.down, id, x, y)))
        case .move(let id, let x, let y): feed(m.touch(t(.move, id, x, y)))
        case .up(let id, let x, let y): feed(m.touch(t(.up(.stateLeftTouching), id, x, y)))
        }
    }
    return s
}

private func step(_ id: String, bottom: Bool = false) -> PadGuidedStep { PadGuidedScript.steps(includeBottom: bottom).first { $0.id == id }! }
private let R: Set<ModifierKey> = [.rightCommand]
private let none: Set<ModifierKey> = []

@Suite struct PadReplayTests {
    @Test func releaseDuringMove_firstRun() {
        let s = replay([.mods(R), .down(8, 0.03, 0.5), .move(8, 0.03, 0.95), .move(8, 0.03, 0.5), .mods(none), .up(8, 0.03, 0.5),
                        .down(2, 0.03, 0.5), .move(2, 0.03, 0.95), .move(2, 0.03, 0.5), .up(2, 0.03, 0.5)])   // extra touch after release
        let r = step("release-during-move").evaluate(s, nil)
        #expect(r.allSatisfy { $0.passed != false }, "\(r)")
    }

    @Test func fingerBeforeActivation_firstRun() {
        let s = replay([.down(1, 0.5, 0.5), .mods(R), .mods(none), .up(1, 0.5, 0.5),
                        .down(3, 0.4, 0.5), .down(7, 0.6, 0.5), .up(3, 0.4, 0.5), .up(7, 0.6, 0.5),   // stray two-finger touch while disarmed
                        .mods(R), .down(1, 0.5, 0.5), .mods(none), .up(1, 0.5, 0.5)])
        let r = step("finger-before-activation").evaluate(s, nil)
        #expect(r.allSatisfy { $0.passed != false }, "\(r)")
    }

    @Test func crossing_firstRun() {
        let s = replay([.mods(R), .down(7, 0.5, 0.5), .move(7, 0.05, 0.5), .move(7, 0.5, 0.5), .move(7, 0.95, 0.5), .move(7, 0.5, 0.5), .up(7, 0.5, 0.5),
                        .down(1, 0.5, 0.5), .mods(none), .up(1, 0.5, 0.5)])                            // returned to centre; extra touch
        let r = step("crossing").evaluate(s, nil)
        #expect(r.allSatisfy { $0.passed != false }, "\(r)")
    }

    @Test func multiFinger_firstRun() {
        let s = replay([.mods(R), .down(6, 0.03, 0.5), .up(6, 0.03, 0.5),                               // extra single touch first
                        .down(8, 0.03, 0.5), .down(2, 0.5, 0.5), .move(2, 0.5, 0.95), .down(4, 0.5, 0.5),
                        .up(4, 0.5, 0.5), .up(2, 0.5, 0.95), .up(8, 0.03, 0.5), .mods(none)])
        let r = step("multi-finger").evaluate(s, nil)
        #expect(r.allSatisfy { $0.passed != false }, "\(r)")
        #expect(s.resurrectedClaims == 0 && s.claimsWhileDisarmed == 0)
    }

    @Test func zones_firstRunStillFails_becauseNoRightOrCenterTouchWasMade() {
        // zones the first run reported as touch-down zones: left, left, left, top, top, top
        let s = replay([.mods(R), .down(6, 0.03, 0.5), .up(6, 0.03, 0.95), .down(8, 0.03, 0.5), .up(8, 0.03, 0.5), .down(8, 0.03, 0.5), .up(8, 0.03, 0.5),
                        .down(2, 0.5, 0.95), .up(2, 0.5, 0.95), .down(4, 0.5, 0.95), .up(4, 0.5, 0.95), .down(5, 0.5, 0.95), .up(5, 0.5, 0.5)])
        let r = step("zones").evaluate(s, nil)
        #expect(r.contains { $0.passed == false && $0.name.contains("four target zones") && $0.detail.contains("missing: [\"center\", \"right\"]") }, "\(r)")
    }

    @Test func zones_passesWhenAllFourAreTouched() {
        let s = replay([.mods(R), .down(1, 0.03, 0.5), .up(1, 0.03, 0.5), .down(2, 0.97, 0.5), .up(2, 0.97, 0.5), .down(3, 0.5, 0.95), .up(3, 0.5, 0.95), .down(4, 0.5, 0.5), .up(4, 0.5, 0.5)])
        #expect(step("zones").evaluate(s, nil).allSatisfy { $0.passed != false })
    }

    @Test func otherModifiers_rightControlIsOptionalOnMacBook() {
        var s = PadStepStats()
        let keys: [ModifierKey] = [.leftOption, .rightOption, .leftControl, .leftShift, .rightShift, .fn]
        for k in keys { s.ingestModifier(old: .init(), new: .init([k]), consistent: true, sourcesAgree: true) }
        let r = step("other-modifiers").evaluate(s, nil)
        #expect(r.allSatisfy { $0.passed != false }, "\(r)")
        #expect(r.contains { $0.passed == nil && $0.name == "right ⌃" && $0.detail.lowercased().contains("not hardware-verified") })
    }

    @Test func invariantCounterCatchesAClaimWhileDisarmed() {
        var s = PadStepStats()
        s.ingest(.candidateStarted(Candidate(key: ContactKey(device: 0, id: 1), zone: .left)), touching: 1)
        #expect(s.claimsWhileDisarmed == 1)
    }

    @Test func startingArmedStepDoesNotFalselyFlag() {
        var s = PadStepStats(startingArmed: true)
        s.ingest(.candidateStarted(Candidate(key: ContactKey(device: 0, id: 1), zone: .left)), touching: 1)
        #expect(s.claimsWhileDisarmed == 0)
    }
}
