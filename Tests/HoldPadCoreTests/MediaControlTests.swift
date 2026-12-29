import Foundation
import Testing
@testable import HoldPadCore

final class RecordingMediaKeys: MediaActionDriving {
    var canPostMediaEvents = true
    var requests: [MediaAction] = []

    func perform(_ action: MediaAction, authorize: () -> Bool) throws -> Bool {
        guard canPostMediaEvents, authorize() else { return false }
        requests.append(action)
        return true
    }
}

private final class TapRig {
    let driver = RecordingMediaKeys()
    var coordinator: PadCoordinator
    var session: MediaActionSession
    var canAct = true
    var authorize = true

    init(_ configure: (inout MediaStrip) -> Void = { _ in }) {
        var prefs = HoldPadPreferences()
        prefs.media.enabled = true
        configure(&prefs.media)
        coordinator = PadCoordinator(geometry: prefs.geometry)
        session = MediaActionSession(strip: prefs.media, geometry: prefs.geometry, driver: driver)
    }

    @discardableResult
    func send(_ input: PadCoordinator.Input, at ms: UInt64) -> MediaUpdate? {
        let before = coordinator.permit(nowNs: ms * 1_000_000)
        coordinator.handle(input)
        return session.update(before: before, after: coordinator.permit(nowNs: ms * 1_000_000), input: input,
                              canAct: canAct, maxFrameLagNs: coordinator.limits.maxFrameLagNs, authorize: { _ in authorize })
    }

    func hold(at ms: UInt64 = 100) { send(.modifierSnapshot(raw: 0x100110, atNs: ms * 1_000_000), at: ms) }
    func release(at ms: UInt64) { send(.modifierSnapshot(raw: 0x100, atNs: ms * 1_000_000), at: ms) }

    @discardableResult
    func frame(_ ms: UInt64, _ events: TouchEvent..., delayedBy delay: UInt64 = 0) -> MediaUpdate? {
        send(.touchFrame(device: 0, events: events, frameNs: ms * 1_000_000, receivedNs: (ms + delay) * 1_000_000), at: ms + delay)
    }

    @discardableResult
    func tap(_ x: Float, downAt ms: UInt64) -> MediaUpdate? {
        hold(at: ms)
        frame(ms, finger(.down, x: x))
        return frame(ms + 60, finger(.up(.vanished), x: x))
    }
}

private func finger(_ kind: TouchEvent.Kind, x: Float = 0.5, y: Float = 0.95, id: Int32 = 1,
                    joined: Bool = false) -> TouchEvent {
    TouchEvent(kind: kind, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0, joinedMidTouch: joined)
}

@Suite struct MediaControlTests {
    @Test func threeZonesAndIntentionalRepeatedTapsDispatchOnceEach() {
        let rig = TapRig()
        rig.hold()
        #expect(rig.tap(0.16, downAt: 160) == .requested(.previous))
        #expect(rig.tap(0.5, downAt: 245) == .requested(.playPause))
        #expect(rig.tap(0.86, downAt: 330) == .requested(.next))
        #expect(rig.tap(0.86, downAt: 420) == .requested(.next))
        rig.frame(481, finger(.up(.vanished), x: 0.86))
        #expect(rig.driver.requests == [.previous, .playPause, .next, .next])
    }

    @Test func pressLiftsAndNoisyContactsCannotRetrigger() {
        let rig = TapRig()
        rig.hold(); rig.frame(160, finger(.down))
        rig.frame(170, finger(.up(.stateLeftTouching))) // too short
        rig.frame(180, finger(.down, joined: true))
        rig.frame(220, finger(.up(.vanished)))
        rig.frame(236, finger(.down))
        for ms in stride(from: UInt64(260), through: 500, by: 30) {
            rig.hold(at: ms); rig.frame(ms)
        }
        rig.frame(510, finger(.move))
        rig.frame(520, finger(.up(.vanished)))
        #expect(rig.driver.requests.isEmpty)
    }

    @Test func invalidModifierTimingAndModifierReleaseCancelTap() {
        let rig = TapRig()
        rig.frame(95, finger(.down))
        rig.hold(); rig.frame(170, finger(.up(.vanished))) // pre-existing finger
        rig.release(at: 180); rig.hold(at: 190)
        rig.frame(230, finger(.down)); rig.frame(280, finger(.up(.vanished))) // inside activation guard
        rig.hold(at: 300); rig.frame(310, finger(.down))
        rig.release(at: 330)
        rig.hold(at: 350)
        rig.frame(385, finger(.up(.vanished))) // same contact stays ineligible
        #expect(rig.driver.requests.isEmpty)
    }

    @Test func twoContactsAndSameFrameReplacementCannotBecomeATap() {
        let rig = TapRig()
        rig.hold(); rig.frame(160, finger(.down), finger(.down, id: 2))
        rig.frame(220, finger(.up(.vanished)), finger(.up(.vanished), id: 2))
        rig.frame(235, finger(.down))
        rig.hold(at: 260)
        rig.frame(290, finger(.up(.vanished)), finger(.down, id: 2))
        rig.frame(355, finger(.up(.vanished), id: 2))
        #expect(rig.driver.requests.isEmpty)
    }

    @Test func excessMotionAndCrossingDividerCancelWithoutSwitchingActions() {
        let rig = TapRig()
        rig.hold(); rig.frame(160, finger(.down))
        rig.frame(184, finger(.move, x: 0.54))
        rig.frame(220, finger(.up(.stateLeftTouching))) // returning to the origin does not rescue it
        rig.frame(240, finger(.down, x: 0.33))
        rig.hold(at: 265)
        rig.frame(310, finger(.up(.vanished), x: 0.34)) // small motion crossed the divider
        #expect(rig.driver.requests.isEmpty)
    }

    @Test func delayedFramesInvalidFramesAndAStaleHeartbeatRejectRelease() {
        let rig = TapRig()
        rig.hold(); rig.frame(160, finger(.down))
        rig.frame(220, finger(.up(.vanished)), delayedBy: 101)
        rig.hold(at: 340)
        rig.frame(350, finger(.down))
        rig.send(.touchFrameInvalid(device: 0, atNs: 380_000_000), at: 380)
        rig.frame(415, finger(.up(.vanished)))
        rig.frame(430, finger(.down))
        rig.hold(at: 560)
        rig.frame(601, finger(.up(.vanished))) // <220 ms overall, but missing heartbeats for >150 ms
        #expect(rig.driver.requests.isEmpty)
    }

    @Test func permissionDenialOrRevocationCannotPostOrReviveAContact() {
        let rig = TapRig()
        rig.hold(); rig.driver.canPostMediaEvents = false
        #expect(rig.frame(160, finger(.down)) == .permissionRequired)
        rig.driver.canPostMediaEvents = true
        rig.frame(220, finger(.up(.vanished)))
        rig.frame(235, finger(.down))
        rig.hold(at: 260)
        rig.driver.canPostMediaEvents = false
        #expect(rig.frame(295, finger(.up(.vanished))) == .permissionRequired)
        rig.driver.canPostMediaEvents = true
        rig.frame(315, finger(.down))
        rig.authorize = false // late live modifier/permission/emergency preflight
        rig.frame(380, finger(.up(.vanished)))
        #expect(rig.driver.requests.isEmpty)
    }

    @Test func emergencyAndMonitorLossCancelPendingTap() {
        let rig = TapRig()
        rig.hold(); rig.frame(160, finger(.down))
        rig.canAct = false
        rig.send(.emergencyDisable(atNs: 170_000_000), at: 170)
        rig.frame(220, finger(.up(.vanished)))
        rig.canAct = true
        rig.send(.emergencyReenable(atNs: 250_000_000), at: 250)
        rig.hold(at: 270); rig.frame(340, finger(.down))
        rig.canAct = false
        rig.frame(370)
        rig.canAct = true
        rig.frame(410, finger(.up(.vanished)))
        #expect(rig.driver.requests.isEmpty)
    }

    @Test func stripConfigurationDeterminesBoundariesAndDisabledZonesDoNotFallback() {
        let rig = TapRig { strip in
            strip.height = 0.24; strip.previousWidth = 0.20; strip.nextWidth = 0.25; strip.previous = false
        }
        let geometry = rig.coordinator.model.geometry
        #expect(geometry.zone(x: 0.99, y: 1 - geometry.topBand) == .top)
        #expect(geometry.zone(x: 0.99, y: 0.75) == .right)
        #expect(geometry.zone(x: 0.01, y: 0.75) == .left)
        rig.hold()
        #expect(rig.tap(0.10, downAt: 160) == nil) // disabled previous, not brightness
        #expect(rig.tap(0.20, downAt: 240) == .requested(.playPause))
        #expect(rig.tap(0.75, downAt: 320) == .requested(.next))
        rig.hold(at: 400)
        rig.frame(415, finger(.down, x: 0.95, y: 0.75))
        rig.frame(475, finger(.up(.vanished), x: 0.95, y: 0.75)) // volume zone; never media
        #expect(rig.driver.requests == [.playPause, .next])
    }
}
