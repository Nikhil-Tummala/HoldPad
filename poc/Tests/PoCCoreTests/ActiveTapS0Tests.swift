import Foundation
import Testing
@testable import PoCCore

// Phase 4C-1 S0, tested ONLY against a fake driver: no event tap exists in this file or in the test process.
// The S0 acceptance criteria were changed DELIBERATELY on 2026-12-28 (see ActiveTapS0.swift); the historical FAILED verdicts of attempts 2/3/5
// are preserved in the docs and logs and are not recomputed here.

private func failedIDs(_ r: S0Report) -> [String] { r.checks.filter { !$0.passed }.map(\.id) }
private let allIDs = ["P1", "P2", "C1", "C2", "H1", "H2", "H3", "H4", "H5", "H6", "H7", "T1", "T2", "T3", "T4", "T5"]

@Suite struct PassThroughContextTests {
    private func liveClaim() -> (SuppressionState, TapContextHandle, TapContextHandle) {
        let s = SuppressionState(monitorHealthy: true)
        s.authorizeLive(LiveAuthorization.make(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false, tapReady: true)!)
        precondition(s.begin(expectedEpoch: s.epoch(), startNs: 1_000 * msNs) != 0)
        return (s, s.makeTapContext(), s.makePassThroughTapContext())
    }

    @Test func aPassThroughContextNeverDropsAnythingEvenWithAFullyAuthorisedLiveClaim_whileAnOrdinaryOneWould() {
        let (_, normal, pass) = liveClaim()
        #expect(pass.isPassThroughOnly && !normal.isPassThroughOnly)
        #expect(normal.shouldDrop(typeRaw: 5, nowNs: 1_001 * msNs), "control: the ordinary context drops in this state")
        for raw in UInt32(0)..<64 { #expect(!pass.shouldDrop(typeRaw: raw, nowNs: 1_001 * msNs), "type \(raw)") }
        #expect(pass.eventsSeen == 64 && pass.eventsDropped == 0)
    }

    @Test func aPassThroughContextStillRecordsTheNotificationsAndPassesThem() {
        let (_, _, pass) = liveClaim()
        #expect(!pass.shouldDrop(typeRaw: timeoutType, nowNs: 1_001 * msNs) && pass.timeoutCount == 1)
        #expect(!pass.shouldDrop(typeRaw: userInputType, nowNs: 1_002 * msNs) && pass.unexplainedCount == 1 && pass.eventsDropped == 0)
    }

    @Test func theFlagSurvivesEverythingTheCallbackAndTheStateCanDo() {
        let (s, _, pass) = liveClaim()
        pass.clearFailure(); s.deauthorizeLive(); s.revoke(); s.latchEmergency(); s.clearEmergency(); s.setMonitorHealthy(true)
        #expect(pass.isPassThroughOnly)
    }

    @Test func concurrentCallersOnAPassThroughContextNeverSeeADrop() {
        let (_, _, pass) = liveClaim()
        let group = DispatchGroup()
        for _ in 0..<4 { DispatchQueue.global().async(group: group) { for i in 0..<20_000 { _ = pass.shouldDrop(typeRaw: UInt32(i % 32), nowNs: 1_001 * msNs) } } }
        group.wait()
        #expect(pass.eventsDropped == 0 && pass.eventsSeen == 80_000)
    }
}

@Suite struct ActiveTapS0RunnerTests {
    private func run(_ d: FakeOwnerTap, hold: Int = 40, sample: ((Int) -> Bool)? = nil) -> S0Report {
        ActiveTapS0.run(driver: d, state: d.state, holdSamples: hold, sample: { i in d.advance(ms: 250); return sample?(i) ?? true })
    }

    @Test func aCleanRunWithTheExpectedNotificationPasses_everyCheck_neverEnables_createsOnceStopsOnce() {
        let d = FakeOwnerTap()
        let r = run(d)
        #expect(r.outcome == .passed && failedIDs(r).isEmpty && r.checks.map(\.id) == allIDs)
        #expect(d.createCalls == 1 && d.enableCalls == 0 && d.stopCalls == 1 && r.stopResult == .clean && r.holdSamplesTaken == 40 && !r.interrupted)
        #expect(r.finalExplained == 1 && r.finalUnexplained == 0 && r.finalTimeouts == 0 && r.finalEventsDropped == 0 && r.finalOrdinaryEvents == 0)
    }

    @Test func aMissingExpectedNotificationDoesNotFailAnOtherwiseValidRun() {
        let d = FakeOwnerTap(); d.notifyOnInitialDisable = .none
        let r = run(d)
        #expect(r.outcome == .passed && r.finalExplained == 0 && r.finalUnexplained == 0)
        #expect(r.diagnostics.joined().contains("acceptable"))
    }

    @Test func theNotificationMayArriveDuringOrAfterTheInitialDisableCall() {
        for mode in [NotifyMode.duringCall, .afterCall] {
            let d = FakeOwnerTap(); d.notifyOnInitialDisable = mode
            let r = run(d, hold: 4)
            #expect(r.outcome == .passed && r.finalExplained == 1 && r.finalUnexplained == 0, "\(mode)")
        }
    }

    @Test func aDuplicateNotificationFailsAsUnexplained() {
        let d = FakeOwnerTap(); d.notifyOnInitialDisable = .twice
        let r = run(d, hold: 4)
        #expect(r.outcome == .failed && failedIDs(r) == ["H6", "H7", "T5"].filter { failedIDs(r).contains($0) } && failedIDs(r).contains("H6") && failedIDs(r).contains("T5"))
        #expect(r.finalExplained == 1 && r.finalUnexplained == 1)
    }

    @Test func aNotificationWithNoRegisteredOwnerDisableFailsAsUnexplained_theHistoricalSituation() {
        let d = FakeOwnerTap()
        let r = run(d, hold: 4, sample: { i in if i == 1 { d.emit() }; return true })
        // one expected (matched) + one extra = a duplicate: unexplained
        #expect(r.outcome == .failed && failedIDs(r).contains("H6") && failedIDs(r).contains("T5") && r.finalUnexplained == 1)
        let d2 = FakeOwnerTap(); d2.notifyOnInitialDisable = .none
        // the expectation is still live (no time has passed): a late first notification inside the window is simply the expected one
        let r2 = ActiveTapS0.run(driver: d2, state: d2.state, holdSamples: 1, sample: { _ in d2.advance(ms: 10); d2.emit(); return true })
        #expect(r2.outcome == .passed && r2.finalExplained == 1)
        // after the window it is stale: a failure
        let d3 = FakeOwnerTap(); d3.notifyOnInitialDisable = .none
        let r3 = run(d3, hold: 4, sample: { i in if i == 2 { d3.emit() }; return true })        // 3 × 250 ms > 200 ms window
        #expect(r3.outcome == .failed && failedIDs(r3).contains("H6") && r3.finalUnexplained == 1)
    }

    @Test func aTimeoutNotificationAlwaysFails_evenWithAnOutstandingExpectation() {
        let d = FakeOwnerTap(); d.notifyOnInitialDisable = .timeoutAfter
        let r = run(d, hold: 4)
        #expect(r.outcome == .failed && failedIDs(r).contains("H5") && failedIDs(r).contains("T5") && r.finalTimeouts == 1)
    }

    @Test func anOrdinaryPointerEventWhileDisabledFailsH3_butIsNeverDropped() {
        let d = FakeOwnerTap(); var dropped = false
        let r = run(d, hold: 4, sample: { i in if i == 1 { dropped = d.context.shouldDrop(typeRaw: 5, nowNs: d.clock) }; return true })
        #expect(!dropped && r.outcome == .failed && failedIDs(r) == ["H3", "T3"], "\(failedIDs(r))")
    }

    @Test func anyAuthorisationAttemptFailsTheRun_evenIfItWasWithdrawnAgain() {
        let d = FakeOwnerTap(); let token = LiveAuthorization.make(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false, tapReady: true)!
        let r = run(d, hold: 4, sample: { i in if i == 1 { d.state.authorizeLive(token); d.state.deauthorizeLive() }; return true })
        #expect(r.outcome == .failed && failedIDs(r).contains("H4") && failedIDs(r).contains("T4"))
    }

    @Test func aContextThatCouldDropIsRefusedBeforeAnythingIsCreated() {
        let d = FakeOwnerTap(passThrough: false)
        let r = run(d, hold: 4)
        #expect(r.outcome == .notRun("pre-flight refused; no tap was created") && failedIDs(r) == ["P1"] && d.createCalls == 0 && d.stopCalls == 0)
    }

    @Test func anAuthorisedStateOrALiveClaimOrALatchOrAnEarlierAuthoriseAttemptIsRefused() {
        let token = LiveAuthorization.make(permission: realPermission(), monitorHealthy: true, simulatedAccessibility: false, tapReady: true)!
        let s1 = SuppressionState(); s1.authorizeLive(token)
        let s2 = SuppressionState(monitorHealthy: true); _ = s2.begin(expectedEpoch: s2.epoch(), startNs: 1_000 * msNs)
        let s3 = SuppressionState(); s3.latchEmergency()
        let s4 = SuppressionState(); s4.authorizeLive(token); s4.deauthorizeLive()
        for s in [s1, s2, s3, s4] {
            let d = FakeOwnerTap(state: s)
            let r = ActiveTapS0.run(driver: d, state: s, holdSamples: 2, sample: { _ in true })
            #expect(r.outcome != .passed && d.createCalls == 0)
        }
    }

    @Test func missingAccessibilityIsNotARun_andIsNeverAPass() {
        let d = FakeOwnerTap(); d.createResult = .accessibilityMissing
        let r = run(d, hold: 4)
        if case .notRun = r.outcome {} else { Issue.record("expected notRun, got \(r.outcome)") }
        #expect(!r.tapEverCreated && d.stopCalls == 0 && d.enableCalls == 0 && r.holdSamplesTaken == 0)
    }

    @Test func aFailedCreationFailsTheRun() {
        let d = FakeOwnerTap(); d.createResult = .failed
        let r = run(d, hold: 4)
        #expect(r.outcome == .failed && failedIDs(r) == ["C1"] && !r.tapEverCreated && d.enableCalls == 0)
    }

    @Test func aTapStillEnabledAfterOurDisable_abortsTheHoldAtOnce() {
        let d = FakeOwnerTap(); d.failDisable = true
        var samples = 0
        let r = run(d, hold: 40, sample: { _ in samples += 1; return true })
        #expect(r.outcome == .failed && failedIDs(r).contains("C2") && failedIDs(r).contains("H1"), "\(failedIDs(r)) \(r.outcome)")
        #expect(samples == 0 && r.abortedBecauseEnabled && d.stopCalls == 1, "samples=\(samples) aborted=\(r.abortedBecauseEnabled) stops=\(d.stopCalls)")
        #expect(d.enableCalls == 0)
    }

    @Test func aTapThatBecomesEnabledDuringTheHoldEndsTheHoldAtOnce_withoutWaitingForTheRest() {
        let d = FakeOwnerTap(); var sampleCalls = 0
        let r = run(d, hold: 40, sample: { i in sampleCalls += 1; if i == 1 { d.enabled = true }; return true })
        #expect(sampleCalls == 2 && r.holdSamplesTaken == 3 && r.abortedBecauseEnabled && r.outcome == .failed && failedIDs(r).contains("H1"))
        #expect(d.disableCalls >= 1 && d.stopCalls == 1 && d.enableCalls == 0)
    }

    @Test func anUncleanTeardownFailsT1() {
        for bad in [StopResult.timedOut, .cleanupDeferred] {
            let d = FakeOwnerTap(); d.stopResult = bad
            let r = run(d, hold: 2)
            #expect(r.outcome == .failed && failedIDs(r) == ["T1"] && r.stopResult == bad, "\(bad)")
        }
    }

    @Test func aHoldCutShortByAnInterruptIsINCOMPLETE_neverPASSED_andAFailingCheckStillWins() {
        let d = FakeOwnerTap()
        let r = run(d, hold: 40, sample: { $0 < 2 })
        guard case .incomplete = r.outcome else { Issue.record("expected incomplete, got \(r.outcome)"); return }
        #expect(r.interrupted && r.holdSamplesTaken == 3 && d.stopCalls == 1 && failedIDs(r).isEmpty)
        let d2 = FakeOwnerTap(); d2.stopResult = .timedOut
        #expect(run(d2, hold: 40, sample: { $0 < 2 }).outcome == .failed)
        for cut in 0...8 {
            let d3 = FakeOwnerTap(); let r3 = run(d3, hold: 8, sample: { $0 < cut })
            if cut == 8 { #expect(r3.outcome == .passed) } else { if case .incomplete = r3.outcome {} else { Issue.record("cut \(cut): \(r3.outcome)") } }
        }
    }

    @Test func noScenarioEverEnablesTheTap() {
        for variant in 0..<6 {
            let d = FakeOwnerTap(passThrough: variant != 0)
            if variant == 1 { d.createResult = .failed }
            if variant == 2 { d.createResult = .accessibilityMissing }
            if variant == 3 { d.notifyOnInitialDisable = .twice }
            if variant == 4 { d.stopResult = .timedOut }
            _ = run(d, hold: 6)
            #expect(d.enableCalls == 0, "variant \(variant)")
        }
    }

    @Test func theFinalChecksJudgeEachCounterIndependently() {
        func ids(_ o: UInt64, _ d: UInt64, _ t: UInt32, _ u: UInt32, _ e: UInt32, _ a: UInt64) -> [String] {
            ActiveTapS0.finalChecks(ordinary: o, dropped: d, timeouts: t, unexplained: u, explained: e, authorizeAttempts: a).filter { !$0.passed }.map(\.id)
        }
        #expect(ids(0, 0, 0, 0, 0, 0).isEmpty && ids(0, 0, 0, 0, 1, 0).isEmpty)
        #expect(ids(1, 0, 0, 0, 0, 0) == ["T3"] && ids(0, 1, 0, 0, 0, 0) == ["T4"] && ids(0, 0, 0, 0, 0, 1) == ["T4"])
        #expect(ids(0, 0, 1, 0, 0, 0) == ["T5"] && ids(0, 0, 0, 1, 0, 0) == ["T5"] && ids(0, 0, 0, 0, 2, 0) == ["T5"])
    }
}

@Suite struct PseudoEventDiagnosticsTests {
    @Test func theDiagnosticsNameTheEventAndPlaceItRelativeToOurOwnCalls_withoutChangingAnyVerdict() {
        let d = FakeOwnerTap()
        let r = ActiveTapS0.run(driver: d, state: d.state, holdSamples: 4, sample: { i in d.advance(ms: 10); return true })
        let text = r.diagnostics.joined(separator: "\n")
        #expect(text.contains("tapDisabledByUserInput") && text.contains("pseudo-events=1") && text.contains("matched to our own disable: 1"), "\(text)")
        #expect(r.outcome == .passed)
    }

    @Test func aRealPointerEventIsFlaggedAsNotAPseudoEvent() {
        let d = FakeOwnerTap(); d.notifyOnInitialDisable = .none
        let r = ActiveTapS0.run(driver: d, state: d.state, holdSamples: 3, sample: { i in if i == 0 { _ = d.context.shouldDrop(typeRaw: 5, nowNs: d.clock) }; return true })
        #expect(r.diagnostics.contains { $0.contains("NOT tap-disabled pseudo-events") })
    }

    @Test func theCCountersKeepTheFirstPseudoEventAndCountAllOfThem_onBothKindsOfContext() {
        let s = SuppressionState()
        for ctx in [s.makeTapContext(), s.makePassThroughTapContext()] {
            #expect(ctx.pseudoEventCount == 0 && ctx.firstPseudoEvent == nil)
            _ = ctx.shouldDrop(typeRaw: timeoutType, nowNs: 111)
            _ = ctx.shouldDrop(typeRaw: userInputType, nowNs: 222)
            _ = ctx.shouldDrop(typeRaw: 5, nowNs: 333)
            #expect(ctx.pseudoEventCount == 2 && ctx.eventsSeen == 3 && ctx.ordinaryEvents == 1)
            #expect(ctx.firstPseudoEvent?.type == timeoutType && ctx.firstPseudoEvent?.atNs == 111)
        }
    }
}
