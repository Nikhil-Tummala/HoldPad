import Foundation

/// Phase 4C-1 test S1: the ACTIVE tap is ENABLED for short windows with an immutable PASS-THROUGH-ONLY callback context, so it can never drop,
/// modify or inject anything, and the serviced enable/disable transitions found necessary by the tap-compare result are exercised on the
/// real active tap. Sequence: create (disabled, as S0) → settle → N × [ENABLE, hold enabled, DISABLE (owner-initiated, expectation registered
/// first), hold disabled] → teardown. It never authorises, never starts a claim and has no code path that can suppress anything.
/// Any unexplained notification, timeout, drop, failed transition or unexpected state change ends the run AT ONCE (disable + teardown).
public struct S1Report: Sendable {
    public var checks: [S0Check] = []
    public var outcome: S0Outcome = .failed
    public var interrupted = false
    public var abortedReason: String?
    public var cyclesRequested = 0
    public var cyclesCompleted = 0
    public var stopResult: StopResult?
    public var tapEverCreated = false
    public var ownerDisables = 0
    public var ordinaryWhileEnabled: UInt64 = 0
    public var ordinaryWhileDisabled: UInt64 = 0
    public var finalExplained: UInt32 = 0
    public var finalUnexplained: UInt32 = 0
    public var finalTimeouts: UInt32 = 0
    public var finalDropped: UInt64 = 0
    public var finalAuthorizeAttempts: UInt64 = 0
    public var info: [String] = []
}

public enum ActiveTapS1 {
    public static let settleMs = 1000, enabledMs = 2000, disabledMs = 1000, sliceMs = 250, quietAfterDisableMs = 150
    public static func plannedSeconds(_ cycles: Int) -> Int { (settleMs + cycles * (enabledMs + disabledMs)) / 1000 }

    public static func run(driver: S0TapDriving, state: SuppressionState, cycles: Int, sleep: (Int) -> Bool, progress: (String) -> Void = { _ in }) -> S1Report {
        var r = S1Report(); r.cyclesRequested = max(cycles, 0)
        func add(_ id: String, _ title: String, _ ok: Bool, _ detail: String) {
            r.checks.append(S0Check(id: id, title: title, passed: ok, detail: detail)); progress("[\(ok ? "PASS" : "FAIL")] \(id) \(title): \(detail)")
        }
        let ctx = driver.context
        add("P1", "callback context is pass-through-only", ctx.isPassThroughOnly, ctx.isPassThroughOnly ? "it can never drop an event" : "REFUSED: this context could drop events")
        let quiet = !state.liveAuthorized && state.currentGeneration == 0 && !state.emergencyLatched && state.authorizeAttempts == 0
        add("P2", "no live authorisation, no claim", quiet, "liveAuthorized=\(state.liveAuthorized) generation=\(state.currentGeneration) authorizeAttempts=\(state.authorizeAttempts)")
        guard ctx.isPassThroughOnly, quiet else { r.outcome = .notRun("pre-flight refused; no tap was created"); return r }

        switch driver.create() {
        case .accessibilityMissing:
            r.outcome = .notRun("Accessibility is not granted to this process; no tap was created (expected, pass-through)"); return r
        case .failed:
            add("C1", "tap creation", false, "creation failed"); r.outcome = .failed; return r
        case .created:
            r.tapEverCreated = true; add("C1", "tap creation", true, "created")
        }
        r.ownerDisables = 1                                                      // the initial disable right after creation
        if let rep = driver.creationReport { add("C2", "tap disabled immediately after creation", !rep.enabledAfterDisable, "enabled when handed back by macOS: \(rep.enabledAtCreation) (informational); after our disable: \(rep.enabledAfterDisable)") }
        else { add("C2", "tap disabled immediately after creation", false, "no creation report") }

        var go = true
        var enableFailures = 0, disableFailures = 0, unexpectedStateChanges = 0
        var abort: String?
        var maxDropped: UInt64 = 0, maxTimeouts: UInt32 = 0, maxUnexplained: UInt32 = 0, authorisedSamples = 0
        func watch() {                                                           // called every slice; any anomaly ends the run immediately
            maxDropped = max(maxDropped, ctx.eventsDropped); maxTimeouts = max(maxTimeouts, ctx.timeoutCount); maxUnexplained = max(maxUnexplained, ctx.unexplainedCount)
            if state.liveAuthorized || state.currentGeneration != 0 { authorisedSamples += 1 }
            if abort == nil {
                if ctx.eventsDropped > 0 { abort = "an event was dropped" }
                else if ctx.timeoutCount > 0 { abort = "tapDisabledByTimeout arrived" }
                else if ctx.unexplainedCount > 0 { abort = "an unexplained disable notification arrived" }
                else if state.liveAuthorized || state.authorizeAttempts > 0 { abort = "suppression authority appeared" }
            }
        }
        /// Sleeps `ms` in slices, calling `watch` and checking the expected enabled state; returns false when the run must end.
        func hold(_ ms: Int, expectEnabled: Bool, quietCounting: ((UInt64) -> Void)? = nil) -> Bool {
            var left = ms
            while left > 0 {
                let s = min(left, sliceMs); left -= s
                if !sleep(s) { go = false; return false }
                watch()
                if driver.tapIsEnabled() != expectEnabled { unexpectedStateChanges += 1; abort = abort ?? "the tap was \(expectEnabled ? "disabled by someone else" : "enabled by someone else") during a hold"; return false }
                if abort != nil { return false }
            }
            return true
        }
        func disabledWindow(_ ms: Int) -> Bool {                                // ordinary events must be zero after a short settle following the disable
            guard hold(min(quietAfterDisableMs, ms), expectEnabled: false) else { return false }
            let base = ctx.ordinaryEvents
            let ok = hold(ms - min(quietAfterDisableMs, ms), expectEnabled: false)
            r.ordinaryWhileDisabled += ctx.ordinaryEvents - base
            return ok
        }

        if disabledWindow(settleMs) {
            for c in 1...max(cycles, 1) where cycles > 0 {
                progress("[S1] cycle \(c)/\(cycles): ENABLING (pass-through only): move the pointer around now")
                let before = ctx.ordinaryEvents
                if !driver.enableTap() || !driver.tapIsEnabled() { enableFailures += 1; abort = abort ?? "enabling the tap did not reach the enabled state"; break }
                let ok1 = hold(enabledMs, expectEnabled: true)
                r.ordinaryWhileEnabled += ctx.ordinaryEvents - before
                r.ownerDisables += 1
                let disabled = driver.disableTap() && !driver.tapIsEnabled()      // owner-initiated; the expectation is registered inside the driver BEFORE the call
                if !disabled { disableFailures += 1; abort = abort ?? "disabling the tap did not reach the disabled state"; break }
                if !ok1 { break }
                progress("[S1] cycle \(c)/\(cycles): disabled; hold with the tap disabled")
                if !disabledWindow(disabledMs) { break }
                r.cyclesCompleted = c
            }
        }
        r.interrupted = !go && abort == nil
        r.abortedReason = abort
        if abort != nil || r.interrupted {
            progress("[ABORT] \(abort ?? "interrupted"): disabling the tap (if enabled) and tearing down NOW")
            if driver.tapIsEnabled() { r.ownerDisables += 1; if !driver.disableTap() { disableFailures += 1 } }
        }
        watch()

        add("E1", "every enable reached the enabled state", enableFailures == 0, "enable failures=\(enableFailures)")
        add("E2", "the tap stayed in the expected state during every hold (nobody else enabled/disabled it)", unexpectedStateChanges == 0, "unexpected state changes=\(unexpectedStateChanges)")
        add("D1", "every owner-initiated disable reached the disabled state", disableFailures == 0, "disable failures=\(disableFailures)")
        add("D2", "no ordinary pointer event was delivered while the tap was disabled", r.ordinaryWhileDisabled == 0, "ordinary events in disabled windows=\(r.ordinaryWhileDisabled)")
        add("X1", "no event was dropped", maxDropped == 0, "dropped=\(maxDropped)")
        add("X2", "no suppression authorisation was ever attempted, no claim", authorisedSamples == 0 && state.authorizeAttempts == 0, "authorised/claim samples=\(authorisedSamples) authorize attempts=\(state.authorizeAttempts)")
        add("X3", "no tapDisabledByTimeout notification", maxTimeouts == 0, "timeouts=\(maxTimeouts)")
        add("X4", "no unexplained disable notification (duplicate, stale, foreign)", maxUnexplained == 0, "unexplained=\(maxUnexplained)")

        let stop = driver.stopTap(); r.stopResult = stop
        add("T1", "teardown completed cleanly", stop == .clean, "StopResult=\(stop)")
        add("T2", "tap not enabled after teardown", !driver.tapIsEnabled(), "enabled=\(driver.tapIsEnabled())")
        r.finalExplained = ctx.explainedCount; r.finalUnexplained = ctx.unexplainedCount; r.finalTimeouts = ctx.timeoutCount
        r.finalDropped = ctx.eventsDropped; r.finalAuthorizeAttempts = state.authorizeAttempts
        add("T3", "final totals", r.finalDropped == 0 && r.finalAuthorizeAttempts == 0 && r.finalTimeouts == 0 && r.finalUnexplained == 0 && r.finalExplained <= UInt32(r.ownerDisables),
            "dropped=\(r.finalDropped) authorize attempts=\(r.finalAuthorizeAttempts) timeouts=\(r.finalTimeouts) unexplained=\(r.finalUnexplained) expected-matched=\(r.finalExplained) (at most one per owner disable = \(r.ownerDisables))")

        r.info.append("ordinary pointer events seen by the callback while the tap was ENABLED: \(r.ordinaryWhileEnabled) (> 0 if you moved the pointer: shows the enabled tap is serviced and passes events; 0 is not a failure)")
        r.info.append("owner-initiated disables: \(r.ownerDisables); each was followed by the expected notification in \(r.finalExplained) of them (a missing one is acceptable). Enables produced no notification (any would have been 'unexplained').")
        if r.finalExplained == UInt32(r.ownerDisables), r.ownerDisables > 1 { r.info.append("every serviced disable of the ACTIVE tap was followed by exactly one notification, matching the listen-only tap-compare result") }
        else if r.finalExplained < UInt32(r.ownerDisables) { r.info.append("fewer notifications than disables: the listen-only pattern did not hold in every case for the active tap (not a failure; reported)") }

        if !r.checks.allSatisfy(\.passed) { r.outcome = .failed }
        else if r.interrupted || r.cyclesCompleted < r.cyclesRequested { r.outcome = .incomplete("\(r.cyclesCompleted) of \(r.cyclesRequested) cycles completed (interrupted); teardown \(stop == .clean ? "was clean" : "was NOT clean")") }
        else if r.ordinaryWhileEnabled == 0 {
            // Strengthened 2026-12-28 after the first S1 run: with 0 ordinary events the enabled tap was never SEEN to be in the pointer path, so the
            // pointer-path part of S1 is unverified. All checks passed, but this is not a pass.
            r.outcome = .incomplete("every check passed, but NO ordinary pointer event reached the enabled tap: either the pointer was not moved during the ENABLING windows or the enabled tap is not receiving pointer motion; the pointer-path part of S1 is UNVERIFIED")
        }
        else { r.outcome = .passed }
        return r
    }
}
