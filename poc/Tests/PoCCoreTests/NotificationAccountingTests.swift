import Foundation
import Testing
@testable import PoCCore

// Expected-notification accounting (2026-12-28). AUTOMATED / SIMULATED: a fake owner stands in for the tap; the C callback and the bridge are real.
// Hardware basis: tap-compare — an owner-initiated disable is followed by ONE tapDisabledByUserInput ≈0.1 ms later, or not at all; nothing else.

private let window = 200 * msNs
private func token() -> LiveAuthorization { LiveAuthorization.make(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false, tapReady: true)! }

private struct Rig {
    let state = SuppressionState(monitorHealthy: true)
    let tap: FakeOwnerTap
    let bridge: LiveTapBridge
    init(initialNotify: NotifyMode = .afterCall, disableNotify: NotifyMode = .afterCall) {
        tap = FakeOwnerTap(state: state, passThrough: false)
        tap.notifyOnInitialDisable = initialNotify; tap.notifyOnDisable = disableNotify
        precondition(tap.create() == .created)
        bridge = LiveTapBridge(driver: tap, state: state, now: { [tap] in tap.clock })
        bridge.tapWasCreated(success: true, accessibilityTrusted: true)
    }
    /// A claim as the engine would run it: begin in the C state, then enable through the bridge.
    func startClaim() -> Bool {
        let g = state.begin(expectedEpoch: state.epoch(), startNs: tap.clock)
        return g != 0 && bridge.claimBegan(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false)
    }
}

@Suite struct OwnerDisableAccountingTests {
    private func fresh() -> (TapContextHandle, SuppressionState) { let s = SuppressionState(); return (s.makeTapContext(), s) }
    private func disable(_ ctx: TapContextHandle, at t: UInt64, enabled: inout Bool, during: Bool = false, after: Bool = false, fail: Bool = false) -> OwnerDisableOutcome {
        var en = enabled
        let out = ctx.performOwnerDisable(isEnabled: { en }, disable: { if !fail { en = false }; if during { _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: t) } }, now: { t })
        if after { _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: t + 100_000) }
        enabled = en
        return out
    }

    @Test func aNotificationArrivingDURINGTheDisableCallIsMatchedBecauseTheExpectationWasRegisteredFirst() {
        let (ctx, _) = fresh(); var en = true
        #expect(disable(ctx, at: 1_000 * msNs, enabled: &en, during: true) == .disabled)
        #expect(ctx.explainedCount == 1 && ctx.unexplainedCount == 0 && ctx.failureFlags == 0 && !ctx.disableTransitionUnresolved(nowNs: 1_000 * msNs))
    }

    @Test func aNotificationArrivingAFTERTheDisableCallIsMatched() {
        let (ctx, _) = fresh(); var en = true
        #expect(disable(ctx, at: 1_000 * msNs, enabled: &en, after: true) == .disabled)
        #expect(ctx.explainedCount == 1 && ctx.unexplainedCount == 0 && ctx.failureFlags == 0)
    }

    @Test func aMissingNotificationIsAcceptable_theTransitionStaysUnresolvedUntilTheExpectationExpires_thenReEnableIsAllowed() {
        let (ctx, _) = fresh(); var en = true
        #expect(disable(ctx, at: 1_000 * msNs, enabled: &en) == .disabled)
        #expect(ctx.explainedCount == 0 && ctx.unexplainedCount == 0 && ctx.failureFlags == 0)
        #expect(ctx.disableTransitionUnresolved(nowNs: 1_000 * msNs + window), "still unresolved at the very end of the window")
        #expect(!ctx.disableTransitionUnresolved(nowNs: 1_000 * msNs + window + 1) && ctx.expiredExpectations == 1, "expired: missing is acceptable")
        #expect(ctx.failureFlags == 0)
    }

    @Test func aDuplicateNotificationIsAFailure() {
        let (ctx, _) = fresh(); var en = true
        _ = disable(ctx, at: 1_000 * msNs, enabled: &en, after: true)
        _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: 1_000 * msNs + 200_000)
        #expect(ctx.explainedCount == 1 && ctx.unexplainedCount == 1 && ctx.failureFlags & TapContextHandle.failUserInput != 0)
    }

    @Test func anUnrelatedUserRequestedDisableWithNoRegistrationIsAFailure() {
        let (ctx, s) = fresh()
        s.authorizeLive(token()); _ = s.begin(expectedEpoch: s.epoch(), startNs: 1_000 * msNs)
        _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: 1_001 * msNs)
        #expect(ctx.unexplainedCount == 1 && ctx.explainedCount == 0 && !s.liveAuthorized && s.currentGeneration == 0)
    }

    @Test func aTimeoutIsALWAYSAFailure_evenWithALiveExpectation_andItDoesNotConsumeTheExpectation() {
        let (ctx, _) = fresh()
        let t = ctx.registerOwnerDisable(nowNs: 1_000 * msNs); #expect(t != 0)
        _ = ctx.shouldDrop(typeRaw: timeoutType, nowNs: 1_001 * msNs)
        #expect(ctx.timeoutCount == 1 && ctx.failureFlags & TapContextHandle.failTimeout != 0 && ctx.explainedCount == 0)
        _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: 1_002 * msNs)
        #expect(ctx.explainedCount == 1, "the registered expectation was still there for the user-input notification")
    }

    @Test func aFailedDisableCancelsTheExpectation_soALaterNotificationIsUnexplained() {
        let (ctx, _) = fresh(); var en = true
        #expect(disable(ctx, at: 1_000 * msNs, enabled: &en, fail: true) == .stillEnabled && en)
        #expect(!ctx.disableTransitionUnresolved(nowNs: 1_000 * msNs), "nothing is pending after a failed disable")
        _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: 1_000 * msNs + 50_000)
        #expect(ctx.explainedCount == 0 && ctx.unexplainedCount == 1)
    }

    @Test func aStaleNotificationCrossingAReEnableBoundaryIsAFailure_andRevokesAuthority() {
        let (ctx, s) = fresh(); var en = true
        _ = disable(ctx, at: 1_000 * msNs, enabled: &en)                                 // notification never arrives
        let reenable = 1_000 * msNs + window + 10 * msNs
        #expect(!ctx.disableTransitionUnresolved(nowNs: reenable)); en = true            // re-enabled for the next claim
        s.authorizeLive(token()); _ = s.begin(expectedEpoch: s.epoch(), startNs: reenable)
        _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: reenable + msNs)               // the OLD notification finally shows up
        #expect(ctx.unexplainedCount == 1 && ctx.explainedCount == 0 && !s.liveAuthorized && s.currentGeneration == 0)
    }

    @Test func aSecondRegistrationWhileTheFirstIsUnresolvedIsRefused_noCreditsAccumulate() {
        let (ctx, _) = fresh()
        #expect(ctx.registerOwnerDisable(nowNs: 1_000 * msNs) != 0)
        #expect(ctx.registerOwnerDisable(nowNs: 1_001 * msNs) == 0)
        _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: 1_002 * msNs); _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: 1_003 * msNs)
        #expect(ctx.explainedCount == 1 && ctx.unexplainedCount == 1, "one credit, never two")
    }

    @Test func manyDisableEnableCyclesNeverAccumulateCredits() {
        let (ctx, _) = fresh(); var en = true
        var t = 1_000 * msNs
        for i in 0..<50 {
            en = true
            #expect(disable(ctx, at: t, enabled: &en, after: i % 3 == 0) == .disabled)                    // every third notifies, the rest are missing
            t += window + 10 * msNs                                                                       // always let the transition resolve before the next cycle
        }
        #expect(ctx.explainedCount == 17 && ctx.unexplainedCount == 0 && ctx.failureFlags == 0)
        _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: t)                                              // after 33 unused expectations: nothing left to spend
        #expect(ctx.unexplainedCount == 1, "unused credits must not have accumulated")
    }

    @Test func everyNotificationRevokesLiveAuthority_includingTheExpectedOne_andNeverReEnablesOrReAuthorises() {
        let rig = Rig(initialNotify: .none, disableNotify: .afterCall)
        rig.advanceBeyondWindow()
        #expect(rig.startClaim() && rig.state.liveAuthorized && rig.state.currentGeneration != 0)
        let attempts = rig.state.authorizeAttempts, enables = rig.tap.enableCalls
        rig.bridge.claimEnded()                                                                           // owner disable → expected notification
        #expect(rig.tap.context.explainedCount == 1 && !rig.state.liveAuthorized && rig.state.currentGeneration == 0)
        #expect(rig.state.authorizeAttempts == attempts && rig.tap.enableCalls == enables, "the callback never re-authorises or re-enables")
        // an expected notification while a (new) claim is live also revokes it
        let rig2 = Rig(initialNotify: .none)
        rig2.state.authorizeLive(token()); _ = rig2.state.begin(expectedEpoch: rig2.state.epoch(), startNs: rig2.tap.clock)
        _ = rig2.tap.context.registerOwnerDisable(nowNs: rig2.tap.clock)
        rig2.tap.emit()
        #expect(rig2.tap.context.explainedCount == 1 && !rig2.state.liveAuthorized && rig2.state.currentGeneration == 0)
    }
}

@Suite struct BridgeNotificationTests {
    @Test func aNormalClaimCycleIsNotAFailure_theExpectedNotificationAfterClaimEndIsMatched_andPollReportsNothing() {
        let rig = Rig(initialNotify: .afterCall, disableNotify: .afterCall)
        #expect(rig.startClaim())
        rig.bridge.claimEnded()
        #expect(rig.bridge.controller.phase == .ready && rig.bridge.failures.isEmpty)
        #expect(rig.bridge.poll(permission: realPermission(), monitorHealthy: true).isEmpty)
        #expect(!rig.bridge.disableUnresolved, "the notification resolved the transition at once")
        #expect(rig.startClaim(), "and the next claim may start straight away")
    }

    @Test func reactivationIsRefusedWhileThePreviousDisableIsUnresolved_withoutRecordingAFailure_andAllowedAfterExpiry() {
        let rig = Rig(initialNotify: .none, disableNotify: .none)
        rig.advanceBeyondWindow()
        #expect(rig.startClaim()); rig.bridge.claimEnded()
        #expect(rig.bridge.disableUnresolved)
        let enables = rig.tap.enableCalls
        #expect(!rig.startClaim() && rig.tap.enableCalls == enables && rig.bridge.failures.isEmpty && rig.bridge.controller.phase == .ready && !rig.state.liveAuthorized)
        rig.state.revoke()                                                   // what the engine does when the claim cannot start
        rig.tap.advance(ms: 201)
        #expect(!rig.bridge.disableUnresolved && rig.startClaim())
    }

    @Test func aStaleNotificationAfterAReEnableIsAFailureTheBridgeActsOnExactlyOnce() {
        let rig = Rig(initialNotify: .none, disableNotify: .none)
        rig.advanceBeyondWindow()
        #expect(rig.startClaim()); rig.bridge.claimEnded()
        rig.tap.advance(ms: 250)
        #expect(rig.startClaim() && rig.state.liveAuthorized)
        rig.tap.emit()                                                                                    // the old notification arrives during the NEW claim
        #expect(!rig.state.liveAuthorized && rig.state.currentGeneration == 0, "revoked by the callback itself")
        let first = rig.bridge.poll(permission: realPermission(), monitorHealthy: true)
        #expect(first.contains(.disabledByUser) && rig.bridge.controller.phase == .failed(.disabledByUser))
        let disables = rig.tap.disableCalls
        for _ in 0..<5 { #expect(rig.bridge.poll(permission: realPermission(), monitorHealthy: true).isEmpty) }
        #expect(rig.tap.disableCalls == disables, "polling an already-handled failure never disables the tap again")
    }

    @Test func aTimeoutIsAFailureTheBridgeHandlesOnce() {
        let rig = Rig(initialNotify: .none)
        rig.advanceBeyondWindow()
        #expect(rig.startClaim())
        rig.tap.emit(timeoutType)
        #expect(rig.bridge.poll(permission: realPermission(), monitorHealthy: true) == [.timeout])
        #expect(rig.bridge.controller.phase == .failed(.timeout) && !rig.tap.enabled)
        let d = rig.tap.disableCalls
        for _ in 0..<4 { #expect(rig.bridge.poll(permission: realPermission(), monitorHealthy: true).isEmpty) }
        #expect(rig.tap.disableCalls == d)
    }

    @Test func aFailedDisableAtClaimEndIsAFailureAndThePhaseSaysSo() {
        let rig = Rig(initialNotify: .none)
        rig.advanceBeyondWindow()
        #expect(rig.startClaim())
        rig.tap.failDisable = true
        rig.bridge.claimEnded()
        #expect(rig.bridge.controller.phase == .failed(.disableFailed) && rig.bridge.failures.contains(.disableFailed) && !rig.state.liveAuthorized)
    }

    @Test func aFailedEnableDeauthorisesAndIsRecorded() {
        let rig = Rig(initialNotify: .none)
        rig.advanceBeyondWindow(); rig.tap.failEnable = true
        #expect(!rig.startClaim() && !rig.state.liveAuthorized && rig.bridge.controller.phase == .failed(.enableFailed))
    }

    @Test func shutdownChecksTheDisableResultAndStillStops() {
        let rig = Rig(initialNotify: .none)
        rig.advanceBeyondWindow(); #expect(rig.startClaim())
        rig.tap.failDisable = true
        let r = rig.bridge.shutdown()
        #expect(r == .clean && rig.tap.stopCalls == 1 && rig.bridge.failures.contains(.disableFailed) && !rig.state.liveAuthorized && rig.bridge.controller.phase == .shutDown)
        let ok = Rig(initialNotify: .none); ok.advanceBeyondWindow(); #expect(ok.startClaim())
        #expect(ok.bridge.shutdown() == .clean && ok.bridge.failures.isEmpty && ok.tap.stopCalls == 1)
    }

    @Test func permissionLossDisablesOnce_theDisableIsAnOwnerDisable_andRecoveryNeedsEverythingFresh() {
        let rig = Rig(initialNotify: .none, disableNotify: .afterCall)
        rig.advanceBeyondWindow(); #expect(rig.startClaim())
        var lost = PermissionState(); lost.preflight(inputMonitoring: true, accessibilityTrusted: false)
        #expect(rig.bridge.poll(permission: lost, monitorHealthy: true) == [.permissionRevoked])
        #expect(rig.bridge.controller.phase == .failed(.permissionRevoked) && !rig.tap.enabled && rig.tap.context.explainedCount == 1, "our own disable was matched, not counted as a new failure")
        let d = rig.tap.disableCalls
        #expect(rig.bridge.poll(permission: lost, monitorHealthy: true).isEmpty && rig.tap.disableCalls == d)
        #expect(!rig.bridge.recover(permission: lost, monitorHealthy: true), "no recovery without the permission")
        #expect(!rig.bridge.recover(permission: realPermission(), monitorHealthy: false), "no recovery without a healthy emergency monitor")
        #expect(rig.bridge.recover(permission: realPermission(), monitorHealthy: true) && rig.bridge.controller.phase == .ready)
        #expect(rig.bridge.poll(permission: realPermission(), monitorHealthy: true).isEmpty, "recovery acknowledged the old failure: it is never re-handled")
    }

    @Test func recoveryIsRefusedWhileTheDisableTransitionIsUnresolved_orAClaimExists_orTheTapIsStillEnabled() {
        let rig = Rig(initialNotify: .none, disableNotify: .none)
        rig.advanceBeyondWindow(); #expect(rig.startClaim())
        var lost = PermissionState(); lost.preflight(inputMonitoring: true, accessibilityTrusted: false)
        _ = rig.bridge.poll(permission: lost, monitorHealthy: true)
        #expect(rig.bridge.controller.phase == .failed(.permissionRevoked))
        #expect(!rig.bridge.recover(permission: realPermission(), monitorHealthy: true), "the disable made by the failure is unresolved (missing notification not yet expired)")
        rig.tap.advance(ms: 201)
        _ = rig.state.begin(expectedEpoch: rig.state.epoch(), startNs: rig.tap.clock)
        #expect(!rig.bridge.recover(permission: realPermission(), monitorHealthy: true), "a claim exists")
        rig.state.revoke()
        #expect(rig.bridge.recover(permission: realPermission(), monitorHealthy: true))
    }

    @Test func anUnexpectedlyDisabledTapIsAFailure_andIsNotDisabledAgain() {
        let rig = Rig(initialNotify: .none)
        rig.advanceBeyondWindow(); #expect(rig.startClaim())
        rig.tap.enabled = false                                                                           // someone else disabled it, no notification at all
        #expect(rig.bridge.poll(permission: realPermission(), monitorHealthy: true) == [.unexpectedlyDisabled])
        #expect(rig.tap.disableCalls == 0, "it was already disabled: nothing to disable")
    }

    @Test func monitorLossEndsTheClaimThroughACheckedOwnerDisable_andIsNotAFailureOfTheTap() {
        let rig = Rig(initialNotify: .none, disableNotify: .afterCall)
        rig.advanceBeyondWindow(); #expect(rig.startClaim())
        _ = rig.bridge.poll(permission: realPermission(), monitorHealthy: false)
        #expect(rig.bridge.controller.phase == .ready && !rig.tap.enabled && rig.tap.context.explainedCount == 1 && rig.bridge.failures.isEmpty)
    }

    @Test func concurrentExpectedNotificationAndEmergencyLatchLeaveNoLiveAuthorityAndNoLateDrop() {
        for round in 0..<300 {
            let rig = Rig(initialNotify: .none)
            rig.advanceBeyondWindow(); precondition(rig.startClaim())
            let ctx = rig.tap.context, clock = rig.tap.clock, state = rig.state
            _ = ctx.registerOwnerDisable(nowNs: clock)
            let go = DispatchSemaphore(value: 0), done = DispatchGroup()
            DispatchQueue.global().async(group: done) { go.wait(); _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: clock + 1_000) }
            DispatchQueue.global().async(group: done) { go.wait(); state.latchEmergency() }
            DispatchQueue.global().async(group: done) { go.wait(); _ = ctx.shouldDrop(typeRaw: timeoutType, nowNs: clock + 2_000) }
            for _ in 0..<3 { go.signal() }
            done.wait()
            #expect(!rig.state.liveAuthorized && rig.state.currentGeneration == 0, "round \(round)")
            #expect(!ctx.shouldDrop(typeRaw: 5, nowNs: clock + 5_000), "round \(round)")
            #expect(ctx.timeoutCount == 1 && ctx.explainedCount + ctx.unexplainedCount == 1)
        }
    }
}

private extension Rig {
    /// Lets the initial owner disable's expectation expire so a test starts from a quiet, resolved state.
    func advanceBeyondWindow() { tap.advance(ms: 250) }
}
