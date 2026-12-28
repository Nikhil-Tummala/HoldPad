import Foundation

public enum ActiveTapCreateResult: Sendable, Equatable { case created, accessibilityMissing, failed }

/// What the adapter saw at the instant the system handed back the tap and right after it was disabled (informational + checked).
public struct TapCreationReport: Sendable, Equatable {
    public var enabledAtCreation: Bool
    public var enabledAfterDisable: Bool
    /// Observation stamps (CLOCK_UPTIME_RAW ns) taken on the adapter's worker thread; 0 = not recorded. Diagnostics only.
    public var createdAtNs: UInt64
    public var disabledAtNs: UInt64
    public var sourceAddedAtNs: UInt64
    public init(enabledAtCreation: Bool, enabledAfterDisable: Bool, createdAtNs: UInt64 = 0, disabledAtNs: UInt64 = 0, sourceAddedAtNs: UInt64 = 0) {
        self.enabledAtCreation = enabledAtCreation; self.enabledAfterDisable = enabledAfterDisable
        self.createdAtNs = createdAtNs; self.disabledAtNs = disabledAtNs; self.sourceAddedAtNs = sourceAddedAtNs
    }
}

public protocol S0TapDriving: ActiveTapDriving {
    func create() -> ActiveTapCreateResult
    var creationReport: TapCreationReport? { get }
}

public struct S0Check: Sendable, Equatable {
    public let id: String
    public let title: String
    public let passed: Bool
    public let detail: String
}

public enum S0Outcome: Sendable, Equatable {
    case passed
    case failed
    /// The hold did not run its full length (Ctrl-C / SIGTERM) and nothing failed. Teardown may have succeeded; this is still NOT a pass.
    case incomplete(String)
    /// Nothing was created (missing Accessibility, or a pre-flight refusal); this is NOT a pass of the lifecycle.
    case notRun(String)
}

public struct S0Report: Sendable {
    public var checks: [S0Check] = []
    public var outcome: S0Outcome = .failed
    public var interrupted = false
    public var holdSamplesTaken = 0
    public var holdSamplesRequested = 0
    /// The hold was cut short because the tap was observed enabled (C2/H1): teardown ran immediately.
    public var abortedBecauseEnabled = false
    public var finalEventsSeen: UInt64 = 0
    public var finalOrdinaryEvents: UInt64 = 0
    public var finalEventsDropped: UInt64 = 0
    public var finalTimeouts: UInt32 = 0
    public var finalUnexplained: UInt32 = 0
    public var finalExplained: UInt32 = 0
    public var finalAuthorizeAttempts: UInt64 = 0
    /// Informational lines (never part of a verdict): what arrived, and when relative to our own calls.
    public var diagnostics: [String] = []
    public var stopResult: StopResult?
    public var tapEverCreated = false
}

/// Phase 4C-1 test S0: create the active tap DISABLED, watch that it stays disabled and receives no ordinary events, tear it down cleanly.
/// The acceptance criteria were changed DELIBERATELY on 2026-12-28 after hardware showed that macOS delivers ONE tapDisabledByUserInput to the
/// callback after the owner's own disable (tap-compare): at most one such notification, registered in advance for the initial disable, is
/// expected and a missing one is fine; ordinary events, drops, authorisation attempts, timeouts and unexplained notifications still fail.
/// The historical S0 results (attempts 2, 3, 5: FAILED under the old criteria) are preserved unchanged in the docs and logs.
/// It NEVER enables the tap (the runner has no code path that calls `enableTap`), never authorises, never starts a claim, and refuses to
/// create anything unless the callback context is pass-through-only. Pure logic over `S0TapDriving`, so it is tested with a fake.
public enum ActiveTapS0 {
    public static func run(driver: S0TapDriving, state: SuppressionState, holdSamples: Int,
                           sample: (Int) -> Bool, progress: (String) -> Void = { _ in }) -> S0Report {
        var r = S0Report()
        r.holdSamplesRequested = max(holdSamples, 0)
        func add(_ id: String, _ title: String, _ ok: Bool, _ detail: String) {
            r.checks.append(S0Check(id: id, title: title, passed: ok, detail: detail)); progress("[\(ok ? "PASS" : "FAIL")] \(id) \(title): \(detail)")
        }

        // Pre-flight: nothing has been created yet. Any failure here means the tap is never created.
        let ctx = driver.context
        add("P1", "callback context is pass-through-only", ctx.isPassThroughOnly, ctx.isPassThroughOnly ? "it can never drop an event" : "REFUSED: this context could drop events")
        let quiet = !state.liveAuthorized && state.currentGeneration == 0 && !state.emergencyLatched && state.authorizeAttempts == 0
        add("P2", "no live authorisation, no claim", quiet, "liveAuthorized=\(state.liveAuthorized) generation=\(state.currentGeneration) authorizeAttempts=\(state.authorizeAttempts)")
        guard ctx.isPassThroughOnly, quiet else {
            r.outcome = .notRun("pre-flight refused; no tap was created"); return r
        }

        switch driver.create() {
        case .accessibilityMissing:
            r.outcome = .notRun("Accessibility is not granted to this process; no tap was created (expected, pass-through)")
            progress("[NOT RUN] Accessibility is not granted; nothing was created")
            return r
        case .failed:
            add("C1", "tap creation", false, "creation failed")
            r.outcome = .failed
            return r
        case .created:
            r.tapEverCreated = true
            add("C1", "tap creation", true, "created")
        }

        if let rep = driver.creationReport {
            add("C2", "tap disabled immediately after creation", !rep.enabledAfterDisable,
                "enabled when handed back by macOS: \(rep.enabledAtCreation) (informational); after our disable: \(rep.enabledAfterDisable)")
        } else {
            add("C2", "tap disabled immediately after creation", false, "no creation report")
        }

        var firstSeenSample: Int?
        var enabledSeen = 0, maxOrdinary: UInt64 = 0, maxDropped: UInt64 = 0, authorisedSeen = 0, claimSeen = 0
        var maxTimeouts: UInt32 = 0, maxUnexplained: UInt32 = 0, maxExplained: UInt32 = 0
        // An enabled tap (C2 already failed, or seen during the hold) ends the hold AT ONCE: take one observation, disable, tear down.
        let c2Failed = !(r.checks.last?.passed ?? false)
        let reportSaysEnabled = driver.creationReport?.enabledAfterDisable == true
        let holdLength = c2Failed ? 1 : max(holdSamples, 0)
        for i in 0..<holdLength {
            let enabled = driver.tapIsEnabled()
            if enabled { enabledSeen += 1 }
            if firstSeenSample == nil, ctx.eventsSeen > 0 { firstSeenSample = i }
            maxOrdinary = max(maxOrdinary, ctx.ordinaryEvents); maxDropped = max(maxDropped, ctx.eventsDropped)
            maxTimeouts = max(maxTimeouts, ctx.timeoutCount); maxUnexplained = max(maxUnexplained, ctx.unexplainedCount); maxExplained = max(maxExplained, ctx.explainedCount)
            if state.liveAuthorized { authorisedSeen += 1 }
            if state.currentGeneration != 0 { claimSeen += 1 }
            r.holdSamplesTaken = i + 1
            if enabled || c2Failed {
                r.abortedBecauseEnabled = enabled || reportSaysEnabled
                progress("[ABORT] the tap is (or was reported) enabled: ending the hold NOW and tearing down")
                _ = driver.disableTap()                    // disabling is always safe; never the other way round
                break
            }
            if !sample(i) { r.interrupted = true; break }
        }
        let holdDetail = "\(r.holdSamplesTaken) of \(r.holdSamplesRequested) samples, enabled in \(enabledSeen)" + (r.abortedBecauseEnabled ? " — hold ABORTED immediately" : "")
        add("H1", "tap stayed disabled while held", enabledSeen == 0 && !r.abortedBecauseEnabled, holdDetail)
        add("H2", "no event was dropped", maxDropped == 0, "dropped=\(maxDropped)")
        add("H3", "no ordinary (pointer) event was delivered while disabled", maxOrdinary == 0, "ordinary events received=\(maxOrdinary)")
        add("H4", "no suppression authorisation was ever attempted, no claim", authorisedSeen == 0 && claimSeen == 0 && state.authorizeAttempts == 0,
            "authorised samples=\(authorisedSeen) claim samples=\(claimSeen) authorize attempts=\(state.authorizeAttempts)")
        add("H5", "no tapDisabledByTimeout notification", maxTimeouts == 0, "timeouts=\(maxTimeouts)")
        add("H6", "no unexplained disable notification", maxUnexplained == 0, "unexplained=\(maxUnexplained) (duplicate, stale or without a registered owner disable)")
        add("H7", "at most one expected user-input-disabled notification (the initial explicit disable)", maxExplained <= 1,
            "expected notification observed=\(maxExplained) of at most 1 (a missing one is acceptable)")

        let stop = driver.stopTap()
        r.stopResult = stop
        add("T1", "teardown completed cleanly", stop == .clean, "StopResult=\(stop)")
        add("T2", "tap not enabled after teardown", !driver.tapIsEnabled(), "enabled=\(driver.tapIsEnabled())")
        // FINAL totals, read AFTER teardown (nothing may have arrived, been dropped or failed during it either).
        r.finalEventsSeen = ctx.eventsSeen; r.finalOrdinaryEvents = ctx.ordinaryEvents; r.finalEventsDropped = ctx.eventsDropped
        r.finalTimeouts = ctx.timeoutCount; r.finalUnexplained = ctx.unexplainedCount; r.finalExplained = ctx.explainedCount; r.finalAuthorizeAttempts = state.authorizeAttempts
        for c in finalChecks(ordinary: r.finalOrdinaryEvents, dropped: r.finalEventsDropped, timeouts: r.finalTimeouts, unexplained: r.finalUnexplained,
                             explained: r.finalExplained, authorizeAttempts: r.finalAuthorizeAttempts) { add(c.id, c.title, c.passed, c.detail) }

        r.diagnostics = diagnostics(ctx: ctx, report: driver.creationReport, firstSeenSample: firstSeenSample)

        if !r.checks.allSatisfy(\.passed) { r.outcome = .failed }
        else if r.interrupted || r.holdSamplesTaken < r.holdSamplesRequested {
            r.outcome = .incomplete("hold ended after \(r.holdSamplesTaken) of \(r.holdSamplesRequested) samples (interrupted); teardown \(stop == .clean ? "was clean" : "was NOT clean")")
        } else { r.outcome = .passed }
        return r
    }

    /// Diagnostics for unexpected callback activity. Pure description: it changes no check and no verdict.
    static func diagnostics(ctx: TapContextHandle, report: TapCreationReport?, firstSeenSample: Int?) -> [String] {
        guard ctx.eventsSeen > 0 || ctx.pseudoEventCount > 0 else { return ["no callback activity; the expected notification (at most one) did not arrive, which is acceptable"] }
        var out = ["callback activity: events received=\(ctx.eventsSeen) tap-disabled pseudo-events=\(ctx.pseudoEventCount) (matched to our own disable: \(ctx.explainedCount), unexplained: \(ctx.unexplainedCount), timeouts: \(ctx.timeoutCount))"
                   + (firstSeenSample.map { ", first noticed at hold sample \($0) (250 ms resolution)" } ?? ", first noticed only after the hold")]
        if let p = ctx.firstPseudoEvent {
            let name = p.type == TapContextHandle.disabledByUserInputType ? "tapDisabledByUserInput" : p.type == TapContextHandle.disabledByTimeoutType ? "tapDisabledByTimeout" : "unknown"
            var line = "first pseudo-event: type 0x\(String(p.type, radix: 16, uppercase: true)) (\(name))"
            if let rep = report {
                func rel(_ label: String, _ base: UInt64) -> String { base == 0 ? "" : String(format: ", %+.3f ms after %@", (Double(p.atNs) - Double(base)) / 1e6, label) }
                line += rel("tapCreate returned", rep.createdAtNs) + rel("our disable call", rep.disabledAtNs) + rel("the run-loop source was added", rep.sourceAddedAtNs)
            }
            out.append(line)
        }
        if ctx.eventsSeen > UInt64(ctx.pseudoEventCount) { out.append("NOTE: \(ctx.eventsSeen - UInt64(ctx.pseudoEventCount)) received event(s) were NOT tap-disabled pseudo-events") }
        return out
    }

    /// The post-teardown checks, separately testable.
    public static func finalChecks(ordinary: UInt64, dropped: UInt64, timeouts: UInt32, unexplained: UInt32, explained: UInt32, authorizeAttempts: UInt64) -> [S0Check] {
        [S0Check(id: "T3", title: "final ordinary events received after teardown", passed: ordinary == 0, detail: "ordinary=\(ordinary) (a disabled tap must receive none)"),
         S0Check(id: "T4", title: "final dropped events and authorisation attempts", passed: dropped == 0 && authorizeAttempts == 0, detail: "dropped=\(dropped) authorize attempts=\(authorizeAttempts)"),
         S0Check(id: "T5", title: "final notification totals", passed: timeouts == 0 && unexplained == 0 && explained <= 1,
                 detail: "timeouts=\(timeouts) unexplained=\(unexplained) expected-and-matched=\(explained) (at most 1 allowed, 0 acceptable)")]
    }
}
