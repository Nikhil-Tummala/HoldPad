import Testing
@testable import HoldPadCore

private final class FakeSliderDriver: SystemActionDriving {
    enum Failure: Error { case unsupported, changedRoute, restoreFailed }
    struct Write: Equatable { let slider: SystemSlider; let level: Double }
    var levels: [SystemSlider: Double] = [.volume: 0.4, .brightness: 0.6]
    var writes: [Write] = []
    var restores: [Write] = []
    var changedRoute = false
    var failWrite = false
    var failRestore = false

    func level(_ slider: SystemSlider) throws -> Double {
        guard let level = levels[slider] else { throw Failure.unsupported }
        return level
    }
    func setLevel(_ level: Double, for slider: SystemSlider, authorize: () -> Bool) throws -> Bool {
        if changedRoute { throw Failure.changedRoute }
        guard authorize() else { return false }
        writes.append(Write(slider: slider, level: level))
        levels[slider] = level
        if failWrite { throw Failure.changedRoute } // intentionally model a partially applied write
        return true
    }
    func restoreLevel(_ level: Double, for slider: SystemSlider) throws {
        if failRestore { throw Failure.restoreFailed }
        restores.append(Write(slider: slider, level: level))
        levels[slider] = level
    }
}

/// Same boundary as PadEngine: apply a full frame to PadCoordinator, then pass its permit to the slider.
private final class SliderRig {
    let driver = FakeSliderDriver()
    var coordinator = PadCoordinator()
    var session: SystemSliderSession
    var media: MediaActionSession?
    var canAct = true
    var mayWrite = true
    private let ms: UInt64 = 1_000_000
    private let none: UInt64 = 0x100
    private let rightCommand: UInt64 = 0x100110

    init(reversed: Bool = false, originals: [SystemSlider: Double]? = nil, trigger: Trigger = .rightCommand,
         brightnessTuning: SliderTuning? = nil, restoreOnFinish: Bool = true, geometry: ZoneGeometry = ZoneGeometry()) {
        session = SystemSliderSession(driver: driver, tuning: SliderTuning(sensitivity: 1.5, reversed: reversed)!,
                                      originals: originals ?? driver.levels, brightnessTuning: brightnessTuning,
                                      restoreOnFinish: restoreOnFinish)
        coordinator = PadCoordinator(trigger: trigger, geometry: geometry)
    }

    @discardableResult
    func apply(_ input: PadCoordinator.Input, at time: UInt64) -> SliderUpdate? {
        let before = coordinator.permit(nowNs: time * ms)
        coordinator.handle(input)
        let after = coordinator.permit(nowNs: time * ms)
        let result = session.update(permit: after, input: input, canAct: canAct,
                                    maxFrameLagNs: coordinator.limits.maxFrameLagNs, mayWrite: { _ in mayWrite })
        _ = media?.update(before: before, after: after, input: input, canAct: canAct,
                          maxFrameLagNs: coordinator.limits.maxFrameLagNs, authorize: { _ in mayWrite })
        return result
    }

    func arm(_ time: UInt64 = 100, raw: UInt64? = nil) {
        apply(.modifierSnapshot(raw: raw ?? rightCommand, atNs: time * ms), at: time)
    }
    func release(_ time: UInt64) { arm(time, raw: none) }
    @discardableResult
    func frame(_ time: UInt64, _ events: TouchEvent..., delayedBy delay: UInt64 = 0) -> SliderUpdate? {
        apply(.touchFrame(device: 0, events: events, frameNs: time * ms, receivedNs: (time + delay) * ms), at: time + delay)
    }
}

private func touch(_ kind: TouchEvent.Kind, x: Float = 0.96, y: Float, id: Int32 = 1, joined: Bool = false) -> TouchEvent {
    TouchEvent(kind: kind, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0, joinedMidTouch: joined)
}

@Suite struct SystemSliderTests {
    @Test func topCornerTapAndSideSlideShareThePipelineWithoutCrossDispatch() {
        var prefs = HoldPadPreferences()
        prefs.media.enabled = true
        prefs.media.height = 0.24
        let rig = SliderRig(geometry: prefs.geometry)
        let media = RecordingMediaKeys()
        rig.media = MediaActionSession(strip: prefs.media, geometry: prefs.geometry, driver: media)
        rig.arm()
        rig.frame(160, touch(.down, y: 0.95)) // in the top-right, not the volume band
        rig.frame(220, touch(.up(.vanished), y: 0.95))
        #expect(media.requests == [.next])
        #expect(rig.driver.writes.isEmpty)
        rig.frame(240, touch(.down, y: 0.70))
        rig.arm(280)
        rig.frame(315, touch(.move, y: 0.85)) // crossed the strip, but owns volume
        rig.frame(335, touch(.up(.vanished), y: 0.85))
        #expect(media.requests == [.next])
        #expect(rig.driver.writes.map(\.slider) == [.volume])
    }

    @Test func backgroundServiceKeepsAppliedLevelAndUsesIndependentBrightnessTuning() {
        let rig = SliderRig(brightnessTuning: SliderTuning(sensitivity: 0.5, reversed: true), restoreOnFinish: false)
        rig.arm()
        rig.frame(160, touch(.down, x: 0.04, y: 0.25))
        rig.frame(230, touch(.move, x: 0.04, y: 0.5))
        #expect(rig.driver.writes == [.init(slider: .brightness, level: 0.475)])
        #expect(rig.session.finish().isEmpty)
        #expect(rig.driver.restores.isEmpty)
        #expect(rig.driver.levels[.brightness] == 0.475)
    }

    @Test func controlsAreRelativeAndStayInTheirTouchDownZone() {
        let rig = SliderRig()
        rig.arm()
        rig.frame(160, touch(.down, y: 0.25))
        rig.frame(190, touch(.move, y: 0.3)) // within the two-finger settling window
        #expect(rig.driver.writes.isEmpty)
        rig.frame(230, touch(.move, x: 0.5, y: 0.375)) // crossed centre, still volume
        #expect(rig.driver.writes == [.init(slider: .volume, level: 0.5875)])
        rig.release(240)
        rig.frame(250, touch(.up(.vanished), y: 0.4))
        rig.arm(260)
        rig.frame(315, touch(.down, x: 0.03, y: 0.25, id: 2))
        rig.arm(370)
        rig.frame(385, touch(.move, x: 0.03, y: 0.375, id: 2))
        #expect(rig.driver.writes.last?.slider == .brightness)
        #expect(rig.driver.writes.last?.level == 0.7875)
        #expect(rig.session.finish() == [.restored(.volume, 0.4), .restored(.brightness, 0.6)])
        #expect(rig.session.finish().isEmpty)
    }

    @Test func sliderHonoursConfiguredModifierAndRequiresFreshEligibleDown() {
        let rig = SliderRig(trigger: Trigger(keys: [.leftCommand]))
        rig.arm() // wrong side
        rig.frame(160, touch(.down, y: 0.2))
        rig.arm(170, raw: 0x100108)
        rig.frame(250, touch(.move, y: 0.4)) // finger was already down on modifier press
        rig.frame(260, touch(.up(.vanished), y: 0.4))
        rig.frame(270, touch(.down, y: 0.2, id: 2, joined: true))
        rig.frame(340, touch(.move, y: 0.4, id: 2))
        rig.frame(350, touch(.up(.vanished), y: 0.4, id: 2))
        rig.arm(360, raw: 0x100108)
        rig.frame(380, touch(.down, y: 0.2, id: 3), delayedBy: 120)
        rig.frame(505, touch(.move, y: 0.4, id: 3))
        #expect(rig.driver.writes.isEmpty)
    }

    @Test func secondFingerAndWrongZoneNeverWrite() {
        let rig = SliderRig()
        rig.arm()
        rig.frame(160, touch(.down, y: 0.2))
        rig.frame(236, touch(.move, y: 0.5), touch(.down, x: 0.8, y: 0.3, id: 2))
        rig.frame(250, touch(.up(.vanished), y: 0.3, id: 2))
        rig.frame(260, touch(.move, y: 0.6))
        rig.frame(270, touch(.up(.vanished), y: 0.6))
        rig.frame(300, touch(.down, x: 0.5, y: 0.4, id: 3))
        rig.arm(350)
        rig.frame(380, touch(.move, x: 0.95, y: 0.6, id: 3))
        #expect(rig.driver.writes.isEmpty)
    }

    @Test func throttlesPendingMotionAndDoesNotFlushOnCancellation() {
        let rig = SliderRig()
        rig.arm(); rig.frame(160, touch(.down, y: 0.2))
        rig.frame(230, touch(.move, y: 0.3))
        rig.frame(235, touch(.move, y: 0.4))
        #expect(rig.driver.writes.count == 1)
        rig.frame(264) // fresh stationary frame can flush the latest position
        #expect(rig.driver.writes.count == 2)
        rig.frame(270, touch(.move, y: 0.5))
        rig.release(275)
        rig.frame(310)
        #expect(rig.driver.writes.count == 2)
    }

    @Test func clampsWithImmediateReverseAndHonoursDirection() {
        let rig = SliderRig(reversed: true)
        rig.arm(); rig.frame(160, touch(.down, y: 0.75))
        rig.frame(230, touch(.move, y: 0.25))
        #expect(rig.driver.writes.last?.level == 1)
        rig.frame(267, touch(.move, y: 0.375))
        #expect(rig.driver.writes.last?.level == 0.8125)
        #expect(SliderTuning(sensitivity: .infinity) == nil)
    }

    @Test func brightnessFloorIsSafeButDoesNotPreventRestoringAnOlderLowerLevel() {
        let rig = SliderRig(originals: [.brightness: 0.02])
        rig.driver.levels[.brightness] = 0.02
        rig.arm()
        rig.frame(160, touch(.down, x: 0.03, y: 0.5))
        rig.frame(230, touch(.move, x: 0.03, y: 0.25))
        #expect(rig.driver.writes.isEmpty) // no downward write or jump to the normal floor
        rig.frame(270, touch(.move, x: 0.03, y: 0.5))
        #expect(rig.driver.writes.count == 1)
        #expect(rig.session.finish() == [.restored(.brightness, 0.02)])
    }

    @Test func cancelledWritesAndBackendFailuresDoNotReviveTheSameContact() {
        let rig = SliderRig()
        rig.arm(); rig.frame(160, touch(.down, y: 0.2))
        rig.mayWrite = false // fresh modifier/permission check before the write
        rig.frame(230, touch(.move, y: 0.4))
        rig.mayWrite = true
        rig.frame(245, touch(.move, y: 0.45))
        #expect(rig.driver.writes.isEmpty)
        rig.frame(255, touch(.up(.vanished), y: 0.45))
        rig.arm(265)
        rig.frame(280, touch(.down, y: 0.2, id: 2))
        rig.driver.failWrite = true
        rig.frame(350, touch(.move, y: 0.4, id: 2))
        rig.driver.failWrite = false
        rig.frame(390, touch(.move, y: 0.5, id: 2))
        #expect(rig.driver.writes.count == 1)
        #expect(rig.session.finish() == [.restored(.volume, 0.4)])
    }

    @Test func reportsFailedRestorationAndLeavesUnsupportedSliderInactive() {
        let rig = SliderRig(originals: [.volume: 0.4])
        rig.arm(); rig.frame(160, touch(.down, x: 0.03, y: 0.2))
        rig.frame(230, touch(.move, x: 0.03, y: 0.4))
        rig.frame(240, touch(.up(.vanished), x: 0.03, y: 0.4))
        rig.frame(250, touch(.down, y: 0.2, id: 2))
        rig.arm(300)
        rig.frame(330, touch(.move, y: 0.4, id: 2))
        #expect(rig.driver.writes.map(\.slider) == [.volume])
        rig.driver.failRestore = true
        #expect(rig.session.finish() == [.restoreFailed(.volume, original: 0.4, reason: "restoreFailed")])
    }

    @Test func targetFailureBeforeSetterDoesNotTouchOrRestoreTheDevice() {
        let rig = SliderRig()
        rig.arm(); rig.frame(160, touch(.down, y: 0.2))
        rig.driver.changedRoute = true
        #expect(rig.frame(230, touch(.move, y: 0.4)) == .failed(.volume, "changedRoute"))
        #expect(rig.driver.writes.isEmpty)
        #expect(rig.session.finish().isEmpty)
    }

    @Test func staleFramesAndLostMonitorCancelPendingMotion() {
        let rig = SliderRig()
        rig.arm(); rig.frame(160, touch(.down, y: 0.2))
        rig.frame(230, touch(.move, y: 0.3))
        rig.frame(235, touch(.move, y: 0.4))
        rig.arm(330)
        rig.frame(240, touch(.move, y: 0.5), delayedBy: 110)
        rig.frame(360, touch(.move, y: 0.55))
        rig.frame(370, touch(.up(.vanished), y: 0.55))
        rig.frame(380, touch(.down, y: 0.2, id: 2))
        rig.canAct = false
        rig.frame(455, touch(.move, y: 0.4, id: 2))
        rig.canAct = true
        rig.frame(465, touch(.move, y: 0.45, id: 2))
        #expect(rig.driver.writes.count == 1)
    }
}
