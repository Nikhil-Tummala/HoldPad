import Foundation
import Testing
@testable import PoCCore

// Phase 4C-1 S1 (enabled active tap, pass-through-only context) against the FAKE owner. No event tap exists in the test process.

private func failedIDs(_ r: S1Report) -> [String] { r.checks.filter { !$0.passed }.map(\.id) }

@Suite struct ActiveTapS1RunnerTests {
    /// Runs S1 with a clock-advancing sleeper; `inject(totalMsSoFar)` may touch the fake.
    /// `moves` simulates a user moving the pointer: an ordinary pointer event reaches the callback in every slice while the tap is enabled.
    private func run(_ d: FakeOwnerTap, cycles: Int = 3, moves: Bool = true, inject: ((Int) -> Bool)? = nil) -> (S1Report, Int) {
        var elapsed = 0, sleeps = 0
        let r = ActiveTapS1.run(driver: d, state: d.state, cycles: cycles, sleep: { ms in
            sleeps += 1; elapsed += ms; d.advance(ms: ms)
            if moves, d.enabled { _ = d.context.shouldDrop(typeRaw: 5, nowNs: d.clock) }
            return inject?(elapsed) ?? true
        })
        return (r, sleeps)
    }

    @Test func aCleanRunPasses_everyOwnerDisableWasFollowedByTheExpectedNotification_enablesProducedNone() {
        let d = FakeOwnerTap()
        let (r, _) = run(d)
        #expect(r.outcome == .passed && failedIDs(r).isEmpty, "\(failedIDs(r))")
        #expect(r.cyclesCompleted == 3 && r.ownerDisables == 4 && r.finalExplained == 4 && r.finalUnexplained == 0 && r.finalTimeouts == 0 && r.finalDropped == 0)
        #expect(d.createCalls == 1 && d.enableCalls == 3 && d.disableCalls == 3 && d.stopCalls == 1 && r.stopResult == .clean && !d.enabled)
        #expect(r.info.joined().contains("matching the listen-only tap-compare result"))
        #expect(d.state.authorizeAttempts == 0 && !d.state.liveAuthorized)
    }

    @Test func allChecksPassingWithNoOrdinaryPointerEventWhileEnabledIsINCOMPLETE_notPASSED() {
        let d = FakeOwnerTap()
        let (r, _) = run(d, moves: false)
        #expect(failedIDs(r).isEmpty && r.ordinaryWhileEnabled == 0 && r.cyclesCompleted == 3)
        guard case .incomplete(let why) = r.outcome else { Issue.record("expected incomplete, got \(r.outcome)"); return }
        #expect(why.contains("UNVERIFIED") && why.contains("NO ordinary pointer event"))
        let d2 = FakeOwnerTap()
        let (ok, _) = run(d2, moves: true)
        #expect(ok.outcome == .passed && ok.ordinaryWhileEnabled > 0)
    }

    @Test func missingNotificationsAreAcceptable_thenTheRunStillPassesAndSaysSo() {
        let d = FakeOwnerTap(); d.notifyOnInitialDisable = .none; d.notifyOnDisable = .none
        let (r, _) = run(d)
        #expect(r.outcome == .passed && r.finalExplained == 0 && r.finalUnexplained == 0)
        #expect(r.info.joined().contains("fewer notifications than disables"))
    }

    @Test func aDuplicateOrAStrayNotificationAbortsAtOnceAsUnexplained() {
        let d = FakeOwnerTap(); d.notifyOnDisable = .twice
        let (r, sleeps) = run(d)
        #expect(r.outcome == .failed && failedIDs(r).contains("X4") && r.abortedReason != nil && r.cyclesCompleted < 3 && sleeps < 20)
        #expect(d.stopCalls == 1 && !d.enabled)
        let d2 = FakeOwnerTap()
        let (r2, _) = run(d2, inject: { t in if t == 1_500 { d2.emit() }; return true })                    // a foreign notification during a hold
        #expect(r2.outcome == .failed && failedIDs(r2).contains("X4") && r2.abortedReason?.contains("unexplained") == true)
    }

    @Test func aTimeoutAbortsAtOnceAsAFailure() {
        let d = FakeOwnerTap()
        let (r, _) = run(d, inject: { t in if t == 2_000 { d.emit(timeoutType) }; return true })
        #expect(r.outcome == .failed && failedIDs(r).contains("X3") && (r.abortedReason?.lowercased().contains("timeout") ?? false))
        #expect(d.stopCalls == 1 && !d.enabled)
    }

    @Test func aFailedEnableAbortsAndFails() {
        let d = FakeOwnerTap(); d.failEnable = true
        let (r, _) = run(d)
        #expect(r.outcome == .failed && failedIDs(r).contains("E1") && r.cyclesCompleted == 0 && d.stopCalls == 1)
    }

    @Test func aFailedDisableAbortsAndFails_andTeardownStillRuns() {
        let d = FakeOwnerTap(); d.failDisable = false
        let (r0, _) = run(d, cycles: 1)
        #expect(r0.outcome == .passed)
        let d2 = FakeOwnerTap()
        var sawEnabled = false
        let (r, _) = run(d2, inject: { _ in if d2.enabled && !sawEnabled { sawEnabled = true; d2.failDisable = true }; return true })
        #expect(r.outcome == .failed && failedIDs(r).contains("D1") && d2.stopCalls == 1)
    }

    @Test func aTapDisabledByAnyoneElseDuringTheEnabledWindowAbortsAtOnce() {
        let d = FakeOwnerTap()
        var enabledSlices = 0
        let (r, _) = run(d, inject: { _ in if d.enabled { enabledSlices += 1; if enabledSlices == 2 { d.enabled = false } }; return true })
        #expect(r.outcome == .failed && failedIDs(r).contains("E2") && r.abortedReason?.contains("disabled by someone else") == true && d.stopCalls == 1)
    }

    @Test func ordinaryPointerEventsWhileDisabledFailD2_whileEnabledTheyAreOnlyInformation() {
        let d = FakeOwnerTap()
        let (ok, _) = run(d, cycles: 2, inject: { _ in if d.enabled { _ = d.context.shouldDrop(typeRaw: 5, nowNs: d.clock) }; return true })
        #expect(ok.outcome == .passed && ok.ordinaryWhileEnabled > 0 && ok.ordinaryWhileDisabled == 0 && ok.finalDropped == 0)
        #expect(ok.info.joined().contains("ordinary pointer events"))
        let d2 = FakeOwnerTap()
        let (bad, _) = run(d2, cycles: 2, inject: { _ in if !d2.enabled { _ = d2.context.shouldDrop(typeRaw: 5, nowNs: d2.clock) }; return true })
        #expect(bad.outcome == .failed && failedIDs(bad).contains("D2"))
    }

    @Test func anAuthorisationAttemptAbortsAndFails_evenIfWithdrawn() {
        let d = FakeOwnerTap()
        let token = LiveAuthorization.make(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false, tapReady: true)!
        let (r, _) = run(d, inject: { t in if t == 1_000 { d.state.authorizeLive(token); d.state.deauthorizeLive() }; return true })
        #expect(r.outcome == .failed && failedIDs(r).contains("X2") && d.stopCalls == 1)
    }

    @Test func aContextThatCouldDropIsRefusedBeforeCreation_andMissingAccessibilityIsNotARun() {
        let d = FakeOwnerTap(passThrough: false)
        #expect(run(d).0.outcome == .notRun("pre-flight refused; no tap was created") && d.createCalls == 0)
        let d2 = FakeOwnerTap(); d2.createResult = .accessibilityMissing
        let r2 = run(d2).0
        if case .notRun = r2.outcome {} else { Issue.record("expected notRun") }
        #expect(!r2.tapEverCreated && d2.enableCalls == 0)
    }

    @Test func anInterruptEndsWithADisableAndTeardown_andIsIncompleteNeverPassed() {
        for cutMs in [250, 1_000, 1_500, 2_750, 4_000] {
            let d = FakeOwnerTap()
            let (r, _) = run(d, inject: { $0 < cutMs })
            guard case .incomplete = r.outcome else { Issue.record("cut \(cutMs): \(r.outcome)"); continue }
            #expect(d.stopCalls == 1 && !d.enabled && r.interrupted && failedIDs(r).isEmpty, "cut \(cutMs)")
        }
    }

    @Test func anUncleanTeardownFailsT1() {
        let d = FakeOwnerTap(); d.stopResult = .timedOut
        let (r, _) = run(d, cycles: 1)
        #expect(r.outcome == .failed && failedIDs(r) == ["T1"])
    }

    @Test func theRunnerHasNoPathToEnableWhileTheNotificationOfTheLastDisableIsStillPending() {
        // missing notifications and only 1 s windows: re-enable must come after the 200 ms expectation window has passed
        let d = FakeOwnerTap(); d.notifyOnDisable = .none; d.notifyOnInitialDisable = .none
        let (r, _) = run(d, cycles: 5)
        #expect(r.outcome == .passed && d.enableCalls == 5 && r.finalUnexplained == 0)
    }
}
