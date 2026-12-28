#if !HOLDPAD_MVP
import ApplicationServices
import Foundation
import PoCCore

/// `active-tap-s1 --i-approve-s1 [--cycles N]` — Phase 4C-1 test S1. The active tap is ENABLED for short windows with an immutable PASS-THROUGH-ONLY
/// callback context: it can never drop, modify or inject anything. Needs Accessibility (granted by you; read-only check, never prompts).
/// It cycles N × [enable, ≈2 s enabled, disable (owner-initiated), ≈1 s disabled] after a 1 s settle (default N = 3 ⇒ ≈ 10 s) and checks every transition.
/// It never authorises, starts a claim, creates the emergency monitor or touch capture, or changes any setting.
func runActiveTapS1(approved: Bool, cycles: Int) -> Int32 {
    hostEnvironment()
    let n = max(1, min(cycles, 5))
    let seconds = ActiveTapS1.plannedSeconds(n)
    guard approved else {
        print("""
        active-tap-s1 (Phase 4C-1 test S1) — NOT RUN: this test needs the explicit flag --i-approve-s1 (and your approval of S1).
        It would: create the active event tap DISABLED, then \(n) times ENABLE it for ≈ \(ActiveTapS1.enabledMs / 1000) s and DISABLE it again (≈ \(seconds) s in total), with a callback that can never drop, modify
        or inject anything, checking every transition and every notification.
        It would NOT: suppress or inject anything, authorise suppression, request a permission or change a setting.
        """)
        return 2
    }
    print("""
    active-tap-s1: ENABLED pass-through test, ≈ \(seconds) s. NOTHING IS SUPPRESSED: the callback can never drop, modify or inject an event.
    During each "ENABLING" window: move the pointer around steadily (and type a little); it must feel completely normal. Ctrl-C ends early (clean teardown).
    Stop commands if anything feels wrong: Ctrl-C here, or from a second Terminal:  kill \(getpid())   (then kill -9 \(getpid()))
    """)
    let finish = FinishSignal(); installSignalHandlers { finish.fire() }
    let state = SuppressionState()
    let adapter = ActiveTapAdapter(state: state, passThroughOnly: true, allowEnable: true)
    print("Accessibility (AXIsProcessTrusted, read-only, never prompts): \(AXIsProcessTrusted())")
    let report = ActiveTapS1.run(driver: adapter, state: state, cycles: n,
                                 sleep: { ms in Thread.sleep(forTimeInterval: Double(ms) / 1000); return !finish.isFired }, progress: { print($0) })
    print("\n--- S1 summary")
    print("cycles completed: \(report.cyclesCompleted) of \(report.cyclesRequested)\(report.interrupted ? " (INTERRUPTED)" : "")\(report.abortedReason.map { " (ABORTED: \($0))" } ?? "")   tap created: \(report.tapEverCreated)   teardown: \(report.stopResult.map { "\($0)" } ?? "n/a")")
    for line in report.info { print("info: \(line)") }
    print("final totals: dropped=\(report.finalDropped) authorize attempts=\(report.finalAuthorizeAttempts) timeouts=\(report.finalTimeouts) unexplained=\(report.finalUnexplained) expected matched=\(report.finalExplained) of \(report.ownerDisables) owner disables")
    switch report.outcome {
    case .passed:
        print("S1 RESULT: PASSED (\(report.checks.count) checks) — also tell me what you felt: pointer and keyboard normal, no lag or stutter, during the enabled windows and after? (yours to observe)")
        return 0
    case .incomplete(let why):
        print("S1 RESULT: INCOMPLETE — \(why). NOT a pass; re-run (and keep moving the pointer during every ENABLING window).")
        return 3
    case .failed:
        print("S1 RESULT: FAILED — failed checks: \(report.checks.filter { !$0.passed }.map(\.id).joined(separator: ", ")). The tap has been disabled and torn down; nothing was ever suppressed. Report this output; no further test runs.")
        return 1
    case .notRun(let why):
        print("S1 RESULT: NOT RUN — \(why)")
        if !AXIsProcessTrusted() { print("To run S1 you grant Accessibility yourself to the app that launched this tool (System Settings → Privacy & Security → Accessibility). This tool never asks for it.") }
        return 4
    }
}
#endif
