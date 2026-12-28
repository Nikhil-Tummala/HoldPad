import Foundation
import Testing
@testable import PoCCore

private func c(_ id: Int32, _ state: ContactState, _ x: Float, _ y: Float, extras: [Float] = []) -> Contact {
    Contact(identifier: id, stateRaw: state.rawValue, x: x, y: y, frame: 0, timestamp: 0, extras: extras)
}

@Suite struct TrackerTests {
    @Test func fullLifecycleSingleFinger() {
        var t = TouchTracker()
        var ev = t.update(device: 0, timestamp: 1, contacts: [c(1, .hoverInRange, 0.5, 0.5)])
        #expect(ev.isEmpty && t.touchingCount(device: 0) == 0)       // hover is not a finger
        ev = t.update(device: 0, timestamp: 2, contacts: [c(1, .makeTouch, 0.5, 0.5)])
        #expect(ev.map(\.kind) == [.down] && t.touchingCount(device: 0) == 1)
        ev = t.update(device: 0, timestamp: 3, contacts: [c(1, .touching, 0.6, 0.5)])
        #expect(ev.map(\.kind) == [.move])
        ev = t.update(device: 0, timestamp: 4, contacts: [c(1, .touching, 0.6, 0.5)])
        #expect(ev.isEmpty)                                            // no movement → no event
        ev = t.update(device: 0, timestamp: 5, contacts: [c(1, .breakTouch, 0.6, 0.5)])
        #expect(ev.map(\.kind) == [.up(.stateLeftTouching)] && t.touchingCount(device: 0) == 0)
        ev = t.update(device: 0, timestamp: 6, contacts: [c(1, .lingerInRange, 0.6, 0.5)])
        #expect(ev.isEmpty)
        ev = t.update(device: 0, timestamp: 7, contacts: [])
        #expect(ev.isEmpty && t.totalTouching == 0)
        #expect(t.anomalies.isEmpty)
    }

    @Test func contactThatVanishesWhileTouchingEndsWithVanished() {
        var t = TouchTracker()
        _ = t.update(device: 0, timestamp: 1, contacts: [c(1, .touching, 0.1, 0.1), c(2, .touching, 0.9, 0.9)])
        #expect(t.touchingCount(device: 0) == 2)
        let ev = t.update(device: 0, timestamp: 2, contacts: [c(2, .touching, 0.9, 0.9)])
        #expect(ev.map(\.kind) == [.up(.vanished)] && ev[0].identifier == 1)
        #expect(t.touchingCount(device: 0) == 1)
        let ev2 = t.update(device: 0, timestamp: 3, contacts: [])
        #expect(ev2.map(\.kind) == [.up(.vanished)] && t.totalTouching == 0)
    }

    @Test func devicesAreIndependent() {
        var t = TouchTracker()
        _ = t.update(device: 0, timestamp: 1, contacts: [c(1, .touching, 0.1, 0.1)])
        _ = t.update(device: 1, timestamp: 1, contacts: [c(1, .touching, 0.9, 0.9), c(2, .touching, 0.5, 0.5)])
        #expect(t.touchingCount(device: 0) == 1 && t.touchingCount(device: 1) == 2 && t.totalTouching == 3)
        _ = t.update(device: 1, timestamp: 2, contacts: [])
        #expect(t.touchingCount(device: 0) == 1 && t.touchingCount(device: 1) == 0)
    }

    @Test func flagsAnomalies() {
        var t = TouchTracker()
        _ = t.update(device: 0, timestamp: 10, contacts: [c(1, .touching, 0.1, 0.1)])
        _ = t.update(device: 0, timestamp: 9, contacts: [c(1, .touching, 0.9, 0.9)])    // time backwards + 1.1 jump
        _ = t.update(device: 0, timestamp: 11, contacts: [c(1, .touching, 1.4, 0.9)])   // out of range
        #expect(t.anomalies.contains(.timestampRegression(device: 0, previous: 10, now: 9)))
        #expect(t.anomalies.contains { if case .positionJump = $0 { true } else { false } })
        #expect(t.anomalies.contains(.coordinateOutOfRange(device: 0, id: 1)))
    }

    @Test func resetClearsState() {
        var t = TouchTracker()
        _ = t.update(device: 0, timestamp: 1, contacts: [c(1, .touching, 0.1, 0.1)])
        t.reset()
        #expect(t.totalTouching == 0)
    }
}

@Suite struct TrackerMidTouchTests {
    @Test func aFingerFirstSeenInMakeTouchIsFresh_andOneFirstSeenTouchingJoinedMidTouch() {
        var t = TouchTracker()
        let fresh = t.update(device: 0, timestamp: 1, contacts: [c(1, .makeTouch, 0.5, 0.5)])
        #expect(fresh.count == 1 && fresh[0].joinedMidTouch == false)
        var t2 = TouchTracker()
        let joined = t2.update(device: 0, timestamp: 1, contacts: [c(1, .touching, 0.5, 0.5)])   // e.g. finger already down at startup/wake
        #expect(joined.count == 1 && joined[0].joinedMidTouch == true)
    }

    @Test func aFingerThatSkippedMakeTouchAfterAFrameDropIsTreatedAsJoined() {
        var t = TouchTracker()
        _ = t.update(device: 0, timestamp: 1, contacts: [c(1, .startInRange, 0.5, 0.5)])
        let ev = t.update(device: 0, timestamp: 2, contacts: [c(1, .touching, 0.5, 0.5)])
        #expect(ev.count == 1 && ev[0].joinedMidTouch)
    }

    @Test func resetThenAFingerStillDownReappearsAsJoined() {
        var t = TouchTracker()
        _ = t.update(device: 0, timestamp: 1, contacts: [c(1, .makeTouch, 0.5, 0.5)])
        t.reset()
        let ev = t.update(device: 0, timestamp: 2, contacts: [c(1, .touching, 0.5, 0.5)])
        #expect(ev.map(\.kind) == [.down] && ev[0].joinedMidTouch)
    }
}

@Suite struct GuidedEvaluationTests {
    private func ingest(_ s: inout StepStats, _ contacts: [Contact], _ events: [TouchEvent] = [], touching: Int? = nil) {
        s.ingest(contacts: contacts, events: events, touchingNow: touching ?? contacts.filter(\.isTouching).count, newAnomalies: 0)
    }

    private func step(_ id: String) -> GuidedStep { GuidedScript.steps().first { $0.id == id }! }

    @Test func leftEdgeStepPassesForEdgeHuggingSlide() {
        var s = StepStats()
        for i in 0...10 { ingest(&s, [c(1, .touching, 0.03, Float(i) / 10)]) }
        let r = step("edge-left").evaluate(s)
        #expect(r.allSatisfy { $0.passed != false }, "\(r)")
    }

    @Test func leftEdgeStepFailsWhenFingerWandersToCenter() {
        var s = StepStats()
        for i in 0...10 { ingest(&s, [c(1, .touching, 0.5, Float(i) / 10)]) }
        let r = step("edge-left").evaluate(s)
        #expect(r.contains { $0.passed == false && $0.name.contains("left edge") })
    }

    @Test func fingerCountStepRequiresExactCount() {
        var s = StepStats()
        let down = (1...3).map { TouchEvent(kind: .down, deviceIndex: 0, identifier: Int32($0), x: 0.5, y: 0.5, timestamp: 0) }
        ingest(&s, (1...3).map { c(Int32($0), .touching, 0.2 * Float($0), 0.5) }, down)
        #expect(step("three-fingers").evaluate(s).allSatisfy { $0.passed != false })
        #expect(step("four-fingers").evaluate(s).contains { $0.passed == false })
    }

    @Test func baselineFailsIfFingersAppear() {
        var s = StepStats()
        ingest(&s, [c(1, .touching, 0.5, 0.5)])
        #expect(step("baseline").evaluate(s).contains { $0.passed == false })
    }

    @Test func crossChecksDetectOrientationAndOppositeEdges() {
        var top = StepStats(), bottom = StepStats()
        for x in stride(from: Float(0), through: 1, by: 0.1) { ingest(&top, [c(1, .touching, x, 0.95)]); ingest(&bottom, [c(1, .touching, x, 0.04)]) }
        let r = GuidedScript.crossChecks(["edge-top": top, "edge-bottom": bottom])
        #expect(r.contains { $0.name.contains("opposite y") && $0.passed == true })
        #expect(r.contains { $0.name == "orientation" && $0.detail.contains("y ≈ 1") })
    }

    @Test func pressureProbeReportsFieldRangesWithoutJudging() {
        var s = StepStats()
        ingest(&s, [c(1, .touching, 0.5, 0.5, extras: [1, 2, 3])])
        ingest(&s, [c(1, .touching, 0.5, 0.5, extras: [1, 5, 3])])
        let r = step("pressure-probe").evaluate(s)
        #expect(r.filter { $0.passed == nil }.count == 3)
        #expect(r.contains { $0.passed == nil && $0.detail.contains("range 3.000") })
    }
}
