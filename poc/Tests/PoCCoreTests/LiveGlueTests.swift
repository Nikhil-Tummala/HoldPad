import Foundation
import Testing
@testable import PoCCore

// The engine's live glue (permission poll ordering, claim begin/end through the bridge) driven the way PadEngine drives it, with a FAKE owner:
// no event tap exists in the test process. Regression for S2 attempt 1 (2026-12-28): a false `permissionRevoked` on the very first poll.

private let rawNone: UInt64 = 0x100
private let rawRCmd: UInt64 = 0x100000 | 0x10 | 0x100
private func down(_ id: Int32, _ x: Float = 0.03, _ y: Float = 0.5) -> TouchEvent { TouchEvent(kind: .down, deviceIndex: 0, identifier: id, x: x, y: y, timestamp: 0) }
private func up(_ id: Int32) -> TouchEvent { TouchEvent(kind: .up(.stateLeftTouching), deviceIndex: 0, identifier: id, x: 0.03, y: 0.5, timestamp: 0) }

private final class EngineSim {
    let tap = FakeOwnerTap(passThrough: false, monitor: true)
    var coord = PadCoordinator()
    var core = SafetyCore()
    var permission = PermissionState()
    let bridge: LiveTapBridge
    var state: SuppressionState { tap.state }
    var log: [SafetyEvent] = []
    var tapFailures: [[TapFailure]] = []
    var claimStarts: [LiveGlue.ClaimStart] = []

    init(initialNotify: NotifyMode = .afterCall) {
        coord.limits.activationGuardNs = 0
        tap.notifyOnInitialDisable = initialNotify
        precondition(tap.create() == .created)
        bridge = LiveTapBridge(driver: tap, state: tap.state, now: { [tap] in tap.clock })
        // exactly what the engine does at start-up: record the creation, then the first (forced) poll
        permission.activeTapCreated(success: true)
        bridge.tapWasCreated(success: true, accessibilityTrusted: true)
    }
    var t: UInt64 { tap.clock }
    func advance(_ ms: Int) { tap.advance(ms: ms) }

    func poll(inputMonitoring: Bool = true, accessibility: Bool = true) {
        let out = LiveGlue.poll(permission: &permission, inputMonitoring: inputMonitoring, accessibilityTrusted: accessibility, bridge: bridge, monitorHealthy: state.monitorHealthy)
        if !out.tapFailures.isEmpty { tapFailures.append(out.tapFailures); handle(core.tapFailed(nowNs: t, sink: state)) }
        if out.permissionLost { handle(core.permissionLost(nowNs: t, sink: state)) }
    }
    func step() {
        let epoch = state.epoch()
        let permit = coord.permit(nowNs: t)
        handle(core.step(permit: permit, permissionOK: permission.inputMonitoringOK && permission.suppressionAllowed, nowNs: t, epochAtDecision: epoch,
                         emergencyMonitorHealthy: state.monitorHealthy, sink: state))
    }
    private func handle(_ events: [SafetyEvent]) {
        log += events
        for e in events {
            switch e {
            case .began:
                let r = LiveGlue.beginClaim(bridge: bridge, permission: permission, monitorHealthy: state.monitorHealthy, simulatedAccessibility: false)
                claimStarts.append(r)
                if r == .refused { handle(core.tapFailed(nowNs: t, sink: state)) }
            case .released: bridge.claimEnded()
            default: break
            }
        }
    }
    func input(_ i: PadCoordinator.Input) {
        for ev in coord.handle(i) { if case .touchUp(let k, _, _, _) = ev { core.contactEnded(k) } }
        step()
    }
    func snapshot(_ raw: UInt64) { input(.modifierSnapshot(raw: raw, atNs: t)) }
    func frame(_ evs: [TouchEvent] = []) { input(.touchFrame(device: 0, events: evs, frameNs: t, receivedNs: t)) }
    /// A realistic engine: a valid frame every 8 ms and a verification snapshot every 48 ms while armed.
    private var tick = 0
    func run(ms: Int, held: UInt64 = rawRCmd) {
        var left = ms
        while left > 0 { advance(8); left -= 8; tick += 1; frame(); if tick % 6 == 0 { snapshot(held) } }
    }
    var began: Int { log.filter { if case .began = $0 { true } else { false } }.count }
    var releasedReasons: [ReleaseReason] { log.compactMap { if case .released(let r, _) = $0 { r } else { nil } } }
    func pointerMotionDropped() -> Bool { tap.context.shouldDrop(typeRaw: 5, nowNs: t) }
}

@Suite struct LiveGlueTests {
    @Test func theVeryFirstPollAtStartupRecordsNoFailure_theS2Attempt1Regression() {
        let sim = EngineSim()
        sim.poll()
        #expect(sim.tapFailures.isEmpty && sim.bridge.failures.isEmpty && sim.bridge.controller.phase == .ready)
        #expect(sim.permission.suppressionAllowed && sim.permission.inputMonitoringOK)
    }

    @Test func theOldOrderWouldHaveFailedExactlyLikeTheHardwareRun() {
        // bridge BEFORE preflight, as the engine used to do: Input Monitoring still unknown ⇒ a false permissionRevoked
        let sim = EngineSim()
        let failures = sim.bridge.poll(permission: sim.permission, monitorHealthy: true)
        #expect(failures == [.permissionRevoked], "documents the bug the new order fixes")
    }

    @Test func aWholeClaimCycleThroughTheGlue_beginDropEnd_thenAnotherClaimAtOnce() {
        let sim = EngineSim()
        sim.poll()
        sim.snapshot(rawNone); sim.snapshot(rawRCmd)                               // ⌘ pressed, verified
        sim.advance(60); sim.frame([down(1)])                                      // one finger on the left edge, after the key
        sim.run(ms: 40)
        #expect(sim.began == 1 && sim.claimStarts == [.started])
        #expect(sim.tap.enabled && sim.state.liveAuthorized && sim.bridge.controller.phase == .enabled)
        #expect(sim.pointerMotionDropped(), "while the claim exists the tap drops pointer motion")
        #expect(!sim.tap.context.shouldDrop(typeRaw: 10, nowNs: sim.t) && !sim.tap.context.shouldDrop(typeRaw: 1, nowNs: sim.t), "never keyboard or clicks")
        sim.snapshot(rawNone)                                                      // ⌘ released
        #expect(!sim.tap.enabled && !sim.state.liveAuthorized && sim.state.currentGeneration == 0 && !sim.pointerMotionDropped())
        #expect(sim.releasedReasons.count == 1 && sim.tap.context.explainedCount == 2, "the claim-end disable's notification was matched (plus the initial one)")
        sim.poll()
        #expect(sim.tapFailures.isEmpty && sim.bridge.controller.phase == .ready, "the expected notification is not a failure")
        // lift, then a fresh finger after the key again: a second claim works at once
        sim.frame([up(1)]); sim.advance(60); sim.snapshot(rawRCmd); sim.advance(60); sim.frame([down(2)]); sim.run(ms: 40)
        #expect(sim.began == 2 && sim.tap.enabled && sim.pointerMotionDropped())
    }

    @Test func theHardCapEndsTheClaimEvenWithHeartbeatsAndTheTapStopsDropping() {
        let sim = EngineSim()
        sim.poll(); sim.snapshot(rawNone); sim.snapshot(rawRCmd); sim.advance(60); sim.frame([down(1)])
        var claimStart: UInt64 = 0, droppedBeforeCap = false, droppedAfterCap = false
        for _ in 0..<720 {                                                          // 5.76 s of valid frames and verification: heartbeats never stop
            sim.run(ms: 8)
            if claimStart == 0, sim.began == 1 { claimStart = sim.t }
            guard claimStart != 0 else { continue }
            let age = sim.t - claimStart
            if age > 5_010 * msNs, sim.pointerMotionDropped() { droppedAfterCap = true }
            if age > 1_000 * msNs, age < 4_900 * msNs, sim.pointerMotionDropped() { droppedBeforeCap = true }
        }
        #expect(claimStart != 0 && droppedBeforeCap, "the claim really was dropping before the cap")
        #expect(sim.releasedReasons.contains(.hardCap), "\(sim.releasedReasons)")
        #expect(!droppedAfterCap && !sim.tap.enabled && !sim.state.liveAuthorized)
        #expect(sim.began == 1, "the same finger cannot re-claim")
    }

    @Test func anEmergencyLatchEndsTheClaimAndNothingStartsAgainUntilReEnabled() {
        let sim = EngineSim()
        sim.poll(); sim.snapshot(rawNone); sim.snapshot(rawRCmd); sim.advance(60); sim.frame([down(1)]); sim.run(ms: 40)
        #expect(sim.tap.enabled)
        sim.state.latchEmergency(); sim.run(ms: 16)
        #expect(!sim.tap.enabled && !sim.state.liveAuthorized && !sim.pointerMotionDropped())
        sim.frame([up(1)]); sim.advance(60); sim.frame([down(2)]); sim.run(ms: 60)
        #expect(sim.began == 1, "no new claim while the emergency latch is set")
    }

    @Test func aSimultaneousFreshClaimAfterAMissingNotificationIsDeferredNotAFailure() {
        let sim = EngineSim(initialNotify: .none)
        sim.tap.notifyOnDisable = .none
        sim.advance(250); sim.poll()
        sim.snapshot(rawNone); sim.snapshot(rawRCmd); sim.advance(60); sim.frame([down(1)]); sim.run(ms: 40)
        #expect(sim.began == 1 && sim.tap.enabled)
        sim.snapshot(rawNone)                                                      // claim ends: owner disable, notification missing
        sim.frame([up(1)]); sim.advance(20); sim.snapshot(rawRCmd); sim.advance(60); sim.frame([down(2)]); sim.run(ms: 40)   // new finger well inside the 200 ms window
        #expect(sim.claimStarts.contains(.deferredUnresolved), "re-enable refused while unresolved")
        #expect(sim.tapFailures.isEmpty && sim.bridge.failures.isEmpty && sim.bridge.controller.phase == .ready, "deferred is not a failure")
        #expect(!sim.tap.enabled && !sim.pointerMotionDropped())
        sim.run(ms: 240)
        #expect(sim.claimStarts == [.started, .deferredUnresolved], "expiry does not let the same finger restart")
        sim.frame([up(2)]); sim.advance(60); sim.frame([down(3)]); sim.run(ms: 40)
        #expect(sim.claimStarts == [.started, .deferredUnresolved, .started] && sim.pointerMotionDropped())
    }

    @Test func aRealPermissionLossEndsTheClaimAndIsReportedOnce() {
        let sim = EngineSim()
        sim.poll(); sim.snapshot(rawNone); sim.snapshot(rawRCmd); sim.advance(60); sim.frame([down(1)]); sim.run(ms: 40)
        #expect(sim.tap.enabled)
        sim.poll(accessibility: false)
        #expect(!sim.tap.enabled && !sim.state.liveAuthorized && sim.tapFailures.count == 1 && sim.tapFailures[0].contains(.permissionRevoked))
        sim.poll(accessibility: false)
        #expect(sim.tapFailures.count == 1, "reported once")
    }

    @Test func missingInputMonitoringAtTheFirstPollIsAFailure_failClosed() {
        let sim = EngineSim()
        sim.poll(inputMonitoring: false)
        #expect(!sim.tapFailures.isEmpty && !sim.permission.suppressionAllowed)
    }
}
