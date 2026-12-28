import Foundation
import Testing
@testable import PoCCore

// Phase 4C-1 implementation tests. SIMULATED / AUTOMATED only: no event tap of any kind is created here (a FakeDriver stands in).

private let ms: UInt64 = 1_000_000
private let S: UInt64 = 1_000_000 * ms
private let key1 = ContactKey(device: 0, id: 1)
private func allowed(_ k: ContactKey = key1) -> SuppressionPermit { .allowed(Candidate(key: k, zone: .left)) }

private func token() -> LiveAuthorization { LiveAuthorization.make(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false, tapReady: true)! }

/// A state with a live, authorised, current claim at `start`.
private func liveState(start: UInt64 = S) -> (SuppressionState, TapContextHandle) {
    let s = SuppressionState(monitorHealthy: true)
    s.authorizeLive(token())
    let g = s.begin(expectedEpoch: s.epoch(), startNs: start)
    precondition(g != 0)
    return (s, s.makeTapContext())
}

@Suite struct TapEventFilterTests {
    @Test func theMaskIsExactlyThePointerMotionBits() {
        #expect(TapEventFilter.pointerMotionTypes == [5, 6, 7, 27])
        #expect(TapEventFilter.mask == (1 << 5) | (1 << 6) | (1 << 7) | (1 << 27))
    }

    @Test func swiftAndCAgreeOnWhatPointerMotionIsForEveryEventType() {
        for raw in UInt32(0)..<64 { #expect(TapEventFilter.isPointerMotion(raw) == TapEventFilter.pointerMotionTypes.contains(raw), "type \(raw)") }
        #expect(!TapEventFilter.isPointerMotion(TapContextHandle.disabledByTimeoutType) && !TapEventFilter.isPointerMotion(TapContextHandle.disabledByUserInputType))
    }

    @Test func aFullyAuthorisedLiveClaimDropsPointerMotionAndNothingElse() {
        let (_, ctx) = liveState()
        var dropped: [UInt32] = []
        for raw in UInt32(0)..<64 { if ctx.shouldDrop(typeRaw: raw, nowNs: S + ms) { dropped.append(raw) } }
        #expect(dropped == [5, 6, 7, 27], "dropped types: \(dropped)")
        // keyboard (10 keyDown, 11 keyUp, 12 flagsChanged), clicks (1–4, 25, 26), scroll (22), gestures (29–32), system-defined (14) are never dropped
        for raw: UInt32 in [1, 2, 3, 4, 10, 11, 12, 14, 22, 25, 26, 29, 30, 31, 32] { #expect(!ctx.shouldDrop(typeRaw: raw, nowNs: S + 2 * ms), "type \(raw)") }
    }

    @Test func theMaskNeverContainsKeyboardClickScrollOrGestureTypes() {
        for raw: UInt32 in [1, 2, 3, 4, 10, 11, 12, 14, 22, 25, 26, 29, 30, 31, 32] { #expect(TapEventFilter.mask & (UInt64(1) << UInt64(raw)) == 0, "type \(raw) is in the mask") }
    }
}

@Suite struct TapCallbackTests {
    @Test func theTapPassesEverythingByDefaultEvenWithAClaim() {
        let s = SuppressionState(monitorHealthy: true)
        _ = s.begin(expectedEpoch: s.epoch(), startNs: S)                      // a claim exists, but nothing authorised the TAP
        let ctx = s.makeTapContext()
        for raw in TapEventFilter.pointerMotionTypes { #expect(!ctx.shouldDrop(typeRaw: raw, nowNs: S + ms)) }
        #expect(!s.liveAuthorized && ctx.eventsDropped == 0 && ctx.eventsSeen == 4)
    }

    @Test func itDropsOnlyWhileEveryConditionHolds() {
        let (s, ctx) = liveState()
        #expect(ctx.shouldDrop(typeRaw: 5, nowNs: S + ms) && ctx.eventsDropped == 1)
        #expect(ctx.shouldDrop(typeRaw: 6, nowNs: S + 149 * ms))
        #expect(!ctx.shouldDrop(typeRaw: 5, nowNs: S + 151 * ms), "soft deadline")
        _ = s.heartbeat(gen: s.currentGeneration, nowNs: S + 100 * ms)
        #expect(ctx.shouldDrop(typeRaw: 5, nowNs: S + 200 * ms))
        s.setMonitorHealthy(false); #expect(!ctx.shouldDrop(typeRaw: 5, nowNs: S + 201 * ms))
    }

    @Test func eachFailsafePassesImmediately() {
        for (name, kill) in [("deauthorise", { (s: SuppressionState) in s.deauthorizeLive() }), ("emergency", { $0.latchEmergency() }),
                             ("monitor lost", { $0.setMonitorHealthy(false) }), ("revoke", { $0.revoke() })] as [(String, (SuppressionState) -> Void)] {
            let (s, ctx) = liveState()
            #expect(ctx.shouldDrop(typeRaw: 5, nowNs: S + ms), "\(name)")
            kill(s)
            #expect(!ctx.shouldDrop(typeRaw: 5, nowNs: S + 2 * ms), "\(name)")
        }
    }

    @Test func theHardCapStillBindsTheTapEvenWithFreshHeartbeats() {
        let (s, ctx) = liveState()
        var t = S
        while t + 100 * ms < S + 4_950 * ms { t += 100 * ms; _ = s.heartbeat(gen: s.currentGeneration, nowNs: t) }
        #expect(ctx.shouldDrop(typeRaw: 5, nowNs: S + 4_999 * ms))
        #expect(!ctx.shouldDrop(typeRaw: 5, nowNs: S + 5_000 * ms), "hard cap")
    }

    @Test func tapDisabledEventsFailOpenRecordTheFailureAndRevokeTheClaim() {
        for (type, flag) in [(TapContextHandle.disabledByTimeoutType, TapContextHandle.failTimeout), (TapContextHandle.disabledByUserInputType, TapContextHandle.failUserInput)] {
            let (s, ctx) = liveState()
            #expect(!ctx.shouldDrop(typeRaw: type, nowNs: S + ms))
            #expect(ctx.failureFlags & flag != 0 && !s.liveAuthorized && s.currentGeneration == 0)
            #expect(!ctx.shouldDrop(typeRaw: 5, nowNs: S + 2 * ms))
            ctx.clearFailure(); #expect(ctx.failureFlags == 0)
        }
    }

    @Test func afterATapFailureOnlyAFreshTokenAndANewClaimCanDropAgain() {
        let (s, ctx) = liveState()
        _ = ctx.shouldDrop(typeRaw: TapContextHandle.disabledByTimeoutType, nowNs: S + ms)
        s.authorizeLive(token())                                                    // authorised again, but the claim is gone
        #expect(!ctx.shouldDrop(typeRaw: 5, nowNs: S + 2 * ms))
        let g = s.begin(expectedEpoch: s.epoch(), startNs: S + 3 * ms)
        #expect(g != 0 && ctx.shouldDrop(typeRaw: 5, nowNs: S + 4 * ms))
    }
}

@Suite struct MonitorHealthTests {
    @Test func theDefaultIsUnhealthyAndNoClaimCanBegin() {
        let s = SuppressionState()
        #expect(!s.monitorHealthy && s.begin(expectedEpoch: s.epoch(), startNs: S) == 0)
        s.setMonitorHealthy(true)
        #expect(s.begin(expectedEpoch: s.epoch(), startNs: S) != 0)
    }

    @Test func losingTheMonitorRevokesImmediatelyRefusesNewClaimsAndNeverReviveTheOldOne() {
        let s = SuppressionState(monitorHealthy: true)
        let g = s.begin(expectedEpoch: s.epoch(), startNs: S)
        let staleEpoch = s.epoch()
        s.setMonitorHealthy(false)
        #expect(s.currentGeneration == 0 && s.decide(nowNs: S + ms) == .passNoClaim)
        #expect(!s.heartbeat(gen: g, nowNs: S + 2 * ms))
        #expect(s.begin(expectedEpoch: s.epoch(), startNs: S + 3 * ms) == 0)
        s.setMonitorHealthy(true)                                                   // health re-established…
        #expect(s.begin(expectedEpoch: staleEpoch, startNs: S + 4 * ms) == 0, "…but a decision from before the loss stays dead")
        #expect(s.begin(expectedEpoch: s.epoch(), startNs: S + 5 * ms) != 0)
    }

    @Test func safetyCoreReleasesTheClaimAndBlocksTheFingerWhenTheMonitorIsLost() {
        let s = SuppressionState(monitorHealthy: true); var core = SafetyCore()
        _ = core.step(permit: allowed(), permissionOK: true, nowNs: S, epochAtDecision: s.epoch(), sink: s)
        s.setMonitorHealthy(false)
        let ev = core.step(permit: allowed(), permissionOK: true, nowNs: S + 8 * ms, epochAtDecision: s.epoch(), emergencyMonitorHealthy: false, sink: s)
        #expect(ev.contains { if case .released(.emergencyMonitorLost, _) = $0 { true } else { false } } && core.phase == .capBlocked(key1))
        for i in 1...10 { #expect(core.step(permit: allowed(), permissionOK: true, nowNs: S + UInt64(i) * 20 * ms, epochAtDecision: s.epoch(), emergencyMonitorHealthy: false, sink: s).isEmpty) }
        s.setMonitorHealthy(true)                                                   // healthy again: the SAME finger is still blocked
        #expect(core.step(permit: allowed(), permissionOK: true, nowNs: S + 300 * ms, epochAtDecision: s.epoch(), emergencyMonitorHealthy: true, sink: s).isEmpty)
        core.contactEnded(key1)
        let again = core.step(permit: allowed(ContactKey(device: 0, id: 2)), permissionOK: true, nowNs: S + 400 * ms, epochAtDecision: s.epoch(), emergencyMonitorHealthy: true, sink: s)
        #expect(again.contains { if case .began = $0 { true } else { false } })
    }

    @Test func noClaimStartsWhileTheMonitorIsUnhealthy() {
        let s = SuppressionState(monitorHealthy: false); var core = SafetyCore()
        #expect(core.step(permit: allowed(), permissionOK: true, nowNs: S, epochAtDecision: s.epoch(), emergencyMonitorHealthy: false, sink: s).isEmpty)
        #expect(core.phase == .idle && s.currentGeneration == 0)
    }
}

@Suite struct LiveAuthorizationTests {
    @Test func simulatedAccessibilityCanNeverAuthoriseRealSuppression() {
        #expect(LiveAuthorization.make(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: true, tapReady: true) == nil)
    }

    @Test func aPreflightThatMerelySaysTrustedIsNotEnough_onlyAVerifiedActiveTapIs() {
        var p = PermissionState(); p.preflight(inputMonitoring: true, accessibilityTrusted: true)               // "trusted", but no active tap ever created
        #expect(LiveAuthorization.make(permission: p, monitorHealthy: true, simulatedAccessibility: false, tapReady: true) == nil)
        p.activeTapCreated(success: false)
        #expect(LiveAuthorization.make(permission: p, monitorHealthy: true, simulatedAccessibility: false, tapReady: true) == nil)
        p.activeTapCreated(success: true)
        #expect(LiveAuthorization.make(permission: p, monitorHealthy: true, simulatedAccessibility: false, tapReady: true) != nil)
    }

    @Test func everyOtherConditionIsRequiredToo() {
        #expect(LiveAuthorization.make(permission: realPermission(), monitorHealthy: false, simulatedAccessibility: false, tapReady: true) == nil)
        #expect(LiveAuthorization.make(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false, tapReady: false) == nil)
        var lost = realPermission(); lost.preflight(inputMonitoring: true, accessibilityTrusted: false)           // revoked
        #expect(LiveAuthorization.make(permission: lost, monitorHealthy: true, simulatedAccessibility: false, tapReady: true) == nil)
        var noIM = PermissionState(); noIM.preflight(inputMonitoring: false, accessibilityTrusted: true); noIM.activeTapCreated(success: true)
        #expect(LiveAuthorization.make(permission: noIM, monitorHealthy: true, simulatedAccessibility: false, tapReady: true) == nil)
    }

    @Test func authorisingAndDeauthorisingTheState() {
        let s = SuppressionState(monitorHealthy: true)
        #expect(!s.liveAuthorized)
        s.authorizeLive(token()); #expect(s.liveAuthorized)
        _ = s.begin(expectedEpoch: s.epoch(), startNs: S)
        s.deauthorizeLive()
        #expect(!s.liveAuthorized && s.currentGeneration == 0, "de-authorising also revokes the claim")
    }
}

@Suite struct ActiveTapControllerTests {
    @Test func theNormalCycleIsCreatedReadyEnabledReady() {
        var c = ActiveTapController()
        #expect(c.phase == .notCreated)
        c.created(success: true, accessibilityTrusted: true); #expect(c.phase == .ready && c.tapExists)
        c.enabledOK(); #expect(c.phase == .enabled)
        c.claimEnded(disableSucceeded: true); #expect(c.phase == .ready)
    }

    @Test func creationFailureDistinguishesAMissingGrantFromAnOtherwiseFailedCreation() {
        var a = ActiveTapController(); a.created(success: false, accessibilityTrusted: false); #expect(a.phase == .failed(.accessibilityMissing) && !a.tapExists)
        var b = ActiveTapController(); b.created(success: false, accessibilityTrusted: true); #expect(b.phase == .failed(.creationFailed))
        #expect(a.recover() && a.phase == .notCreated)                                  // no tap exists: must be created again
    }

    @Test func aFailedDisableIsAFailure_andEveryFailureNeedsAnExplicitRecover() {
        var c = ActiveTapController(); c.created(success: true, accessibilityTrusted: true); c.enabledOK()
        c.claimEnded(disableSucceeded: false)
        #expect(c.phase == .failed(.disableFailed))
        c.enabledOK(); #expect(c.phase == .failed(.disableFailed), "a failed tap cannot be enabled")
        #expect(c.recover() && c.phase == .ready)
    }

    @Test func failuresFromAnyLivePhaseAndShutdownIsTerminal() {
        for f: TapFailure in [.timeout, .disabledByUser, .unexpectedlyDisabled, .permissionRevoked, .enableFailed] {
            var c = ActiveTapController(); c.created(success: true, accessibilityTrusted: true); c.enabledOK()
            c.fail(f); #expect(c.phase == .failed(f))
        }
        var c = ActiveTapController(); c.created(success: true, accessibilityTrusted: true)
        c.shutdown(); c.fail(.timeout); c.enabledOK()
        #expect(c.phase == .shutDown && !c.recover())
    }

    @Test func losingTheMonitorWhileEnabledGoesBackToReadyNotToFailed() {
        var c = ActiveTapController(); c.created(success: true, accessibilityTrusted: true); c.enabledOK()
        c.backToReady(); #expect(c.phase == .ready)
    }
}

// MARK: - the bridge, with a fake driver that records the world at the moment each call happens

private final class FakeDriver: ActiveTapDriving, @unchecked Sendable {
    let state: SuppressionState
    let context: TapContextHandle
    var enabled = false, failEnable = false, failDisable = false
    var stopResult: StopResult = .clean
    var enableCalls = 0, disableCalls = 0, stopCalls = 0
    var worldAtDisable: [(authorized: Bool, generation: UInt64)] = []
    var worldAtStop: [(authorized: Bool, generation: UInt64, disableCallsSoFar: Int)] = []
    init(state: SuppressionState) { self.state = state; context = state.makeTapContext() }
    func enableTap() -> Bool { enableCalls += 1; if failEnable { return false }; enabled = true; return true }
    func disableTap() -> Bool { disableCalls += 1; worldAtDisable.append((state.liveAuthorized, state.currentGeneration)); if failDisable { return false }; enabled = false; return true }
    func tapIsEnabled() -> Bool { enabled }
    func stopTap() -> StopResult { stopCalls += 1; worldAtStop.append((state.liveAuthorized, state.currentGeneration, disableCalls)); enabled = false; return stopResult }
}

private func makeBridge() -> (LiveTapBridge, FakeDriver, SuppressionState) {
    let s = SuppressionState(monitorHealthy: true)
    let d = FakeDriver(state: s)
    let b = LiveTapBridge(driver: d, state: s)
    b.tapWasCreated(success: true, accessibilityTrusted: true)
    return (b, d, s)
}

@Suite struct LiveTapBridgeTests {
    @Test func theHappyPathAndTheOrderOfRevokeBeforeDisable() {
        let (b, d, s) = makeBridge()
        _ = s.begin(expectedEpoch: s.epoch(), startNs: S)
        #expect(b.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false))
        #expect(d.enableCalls == 1 && s.liveAuthorized && b.controller.phase == .enabled)
        #expect(d.context.shouldDrop(typeRaw: 5, nowNs: S + ms) && !d.context.shouldDrop(typeRaw: 10, nowNs: S + ms))
        b.claimEnded()
        #expect(d.disableCalls == 1 && d.worldAtDisable[0].authorized == false && d.worldAtDisable[0].generation == 0, "the tap must already pass everything when it is disabled")
        #expect(b.controller.phase == .ready && !d.context.shouldDrop(typeRaw: 5, nowNs: S + 2 * ms))
    }

    @Test func itRefusesToEnableTheTapUnlessEveryConditionIsRealAndNeverTouchesTheDriver() {
        let (b, d, _) = makeBridge()
        #expect(!b.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: true))      // simulated Accessibility
        var trustedOnly = PermissionState(); trustedOnly.preflight(inputMonitoring: true, accessibilityTrusted: true)
        #expect(!b.claimBegan(permission: trustedOnly, monitorHealthy: true, simulatedAccessibility: false))          // never verified by a real tap
        #expect(!b.claimBegan(permission: realPermission(), monitorHealthy: false, simulatedAccessibility: false))    // monitor unhealthy
        #expect(d.enableCalls == 0 && !d.state.liveAuthorized)
        let (b2, d2, _) = makeBridge(); let fresh = LiveTapBridge(driver: d2, state: d2.state)                        // tap never created
        #expect(!fresh.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false) && d2.enableCalls == 0)
        _ = b2
    }

    @Test func anEnableFailureLeavesNothingAuthorisedAndTheTapFailed() {
        let (b, d, s) = makeBridge(); d.failEnable = true
        _ = s.begin(expectedEpoch: s.epoch(), startNs: S)
        #expect(!b.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false))
        #expect(!s.liveAuthorized && s.currentGeneration == 0 && b.controller.phase == .failed(.enableFailed))
    }

    @Test func aFailedDisableIsRecordedAfterTheClaimAlreadyPassed() {
        let (b, d, s) = makeBridge(); d.failDisable = true
        _ = s.begin(expectedEpoch: s.epoch(), startNs: S)
        _ = b.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false)
        b.claimEnded()
        #expect(b.controller.phase == .failed(.disableFailed) && b.failures == [.disableFailed] && !s.liveAuthorized)
    }

    @Test func aTapTimeoutIsDetectedFailsOpenAndBlocksTheNextClaimUntilRecovered() {
        let (b, d, s) = makeBridge()
        _ = s.begin(expectedEpoch: s.epoch(), startNs: S)
        _ = b.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false)
        _ = d.context.shouldDrop(typeRaw: TapContextHandle.disabledByTimeoutType, nowNs: S + ms)               // the callback saw the pseudo-event
        #expect(!s.liveAuthorized && s.currentGeneration == 0, "fail open happens inside the callback itself")
        let found = b.poll(permission: realPermission(), monitorHealthy: true)
        #expect(found.contains(.timeout) && b.controller.phase == .failed(.timeout) && d.disableCalls >= 1)
        #expect(!b.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false))
        _ = s.begin(expectedEpoch: s.epoch(), startNs: S + 10 * ms)
        #expect(!b.recover(permission: realPermission(), monitorHealthy: true), "no recovery while a claim exists")
        s.revoke()
        #expect(!b.recover(permission: realPermission(), monitorHealthy: false), "no recovery with an unhealthy monitor")
        var revoked = realPermission(); revoked.preflight(inputMonitoring: true, accessibilityTrusted: false)
        #expect(!b.recover(permission: revoked, monitorHealthy: true), "no recovery without a verified grant")
        #expect(b.recover(permission: realPermission(), monitorHealthy: true) && b.controller.phase == .ready && d.context.failureFlags == 0)
    }

    @Test func disabledByUserInputAndUnexpectedDisablementAndRevokedPermissionAreEachDetected() {
        let (b1, d1, s1) = makeBridge()
        _ = s1.begin(expectedEpoch: s1.epoch(), startNs: S); _ = b1.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false)
        _ = d1.context.shouldDrop(typeRaw: TapContextHandle.disabledByUserInputType, nowNs: S + ms)
        #expect(b1.poll(permission: realPermission(), monitorHealthy: true).contains(.disabledByUser))

        let (b2, d2, s2) = makeBridge()
        _ = s2.begin(expectedEpoch: s2.epoch(), startNs: S); _ = b2.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false)
        d2.enabled = false                                                                                       // macOS disabled it without a pseudo-event
        #expect(b2.poll(permission: realPermission(), monitorHealthy: true).contains(.unexpectedlyDisabled) && !s2.liveAuthorized)

        let (b3, _, s3) = makeBridge()
        _ = s3.begin(expectedEpoch: s3.epoch(), startNs: S); _ = b3.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false)
        var revoked = realPermission(); revoked.preflight(inputMonitoring: true, accessibilityTrusted: false)
        #expect(b3.poll(permission: revoked, monitorHealthy: true).contains(.permissionRevoked) && !s3.liveAuthorized && s3.currentGeneration == 0)
    }

    @Test func losingTheEmergencyMonitorDuringAClaimDisablesTheTapWithoutBreakingIt() {
        let (b, d, s) = makeBridge()
        _ = s.begin(expectedEpoch: s.epoch(), startNs: S); _ = b.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false)
        s.setMonitorHealthy(false)
        #expect(b.poll(permission: realPermission(), monitorHealthy: false).isEmpty)
        #expect(!s.liveAuthorized && d.disableCalls == 1 && b.controller.phase == .ready)
        #expect(!d.context.shouldDrop(typeRaw: 5, nowNs: S + ms))
    }

    @Test func shutdownDeauthorisesAndDisablesBeforeStoppingAndReportsTheStopResult() {
        let (b, d, s) = makeBridge()
        _ = s.begin(expectedEpoch: s.epoch(), startNs: S); _ = b.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false)
        #expect(b.shutdown() == .clean)
        #expect(d.worldAtStop[0].authorized == false && d.worldAtStop[0].generation == 0 && d.worldAtStop[0].disableCallsSoFar >= 1, "tap must be passing and disabled before the thread is stopped")
        #expect(b.controller.phase == .shutDown)
        let (b2, d2, _) = makeBridge(); d2.stopResult = .timedOut
        #expect(b2.shutdown() == .timedOut, "a failed drain must be reported, never swallowed")
    }

    @Test func aClaimThatEndsWhileTheTapWasNeverEnabledDoesNotTouchTheDriver() {
        let (b, d, _) = makeBridge()
        b.claimEnded()
        #expect(d.disableCalls == 0)
    }
}
