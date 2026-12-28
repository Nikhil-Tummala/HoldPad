#if !HOLDPAD_MVP
import ApplicationServices
import Foundation
import PoCCore

/// `active-tap-s0 --i-approve-s0 [--hold-seconds N]` — Phase 4C-1 test S0 (lifecycle only). THE ONLY PLACE the active-tap adapter is instantiated.
///
/// What it does: (1) refuses unless `--i-approve-s0` is given; (2) uses a FRESH, default `SuppressionState` (unhealthy, unauthorised, no claim) and a
/// pass-through-only callback context; (3) if Accessibility is not granted it creates NOTHING and says so (it never prompts); (4) otherwise creates
/// the tap, which the adapter disables before its run-loop source exists, and holds for N seconds checking that it stays disabled and sees/drops
/// nothing; (5) tears it down and checks the result.
/// What it never does: enable the tap, authorise, start a claim, create the emergency monitor or the touch capture, post/inject anything, change
/// a setting, or request a permission.
func runActiveTapS0(approved: Bool, holdSeconds: Double) -> Int32 {
    hostEnvironment()
    guard approved else {
        print("""
        active-tap-s0 (Phase 4C-1 test S0) — NOT RUN: this test needs the explicit flag --i-approve-s0 (and your approval of S0).
        It would: create the active event tap DISABLED, keep it disabled for \(Int(max(1, min(holdSeconds, 30)))) s checking it stays disabled and receives no pointer events (at most one expected notification after our own disable), then tear it down.
        It would NOT: enable the tap, suppress or inject anything, request a permission or change a setting.
        """)
        return 2
    }
    let hold = max(1, min(holdSeconds, 30))
    print("""
    active-tap-s0: lifecycle test, NOTHING IS SUPPRESSED. The tap is created DISABLED and never enabled; its callback can never drop an event.
    During the \(Int(hold)) s hold: move the pointer around and type a little (e.g. in this terminal). It must feel completely normal. Ctrl-C ends early (clean teardown).
    Stop commands if anything feels wrong: Ctrl-C here, or from a second Terminal:  kill \(getpid())   (then kill -9 \(getpid()))
    """)
    let finish = FinishSignal(); installSignalHandlers { finish.fire() }
    let state = SuppressionState()                                    // default: unhealthy monitor, no live authorisation, no claim
    let adapter = ActiveTapAdapter(state: state, passThroughOnly: true)
    print("Accessibility (AXIsProcessTrusted, read-only, never prompts): \(AXIsProcessTrusted())")

    let report = ActiveTapS0.run(driver: adapter, state: state, holdSamples: Int(hold * 4),
                                 sample: { _ in Thread.sleep(forTimeInterval: 0.25); return !finish.isFired },
                                 progress: { print($0) })
    print("\n--- S0 summary")
    print("hold samples taken: \(report.holdSamplesTaken) of \(report.holdSamplesRequested)\(report.interrupted ? " (INTERRUPTED)" : "")\(report.abortedBecauseEnabled ? " (ABORTED: tap seen enabled)" : "")   tap created: \(report.tapEverCreated)   teardown: \(report.stopResult.map { "\($0)" } ?? "n/a")")
    for line in report.diagnostics { print("diagnostic: \(line)") }
    print("final totals: ordinary events=\(report.finalOrdinaryEvents) dropped=\(report.finalEventsDropped) authorize attempts=\(report.finalAuthorizeAttempts) timeouts=\(report.finalTimeouts) unexplained disable notifications=\(report.finalUnexplained) expected notification matched=\(report.finalExplained) (0 or 1 are both fine)")
    switch report.outcome {
    case .passed:
        print("S0 RESULT: PASSED (\(report.checks.count) checks) — also tell me what you felt: pointer and keyboard normal during the hold? (that part is yours to observe)")
        return 0
    case .incomplete(let why):
        print("S0 RESULT: INCOMPLETE — \(why). This is NOT a pass (all \(report.checks.count) checks that ran were fine, but the full hold did not happen). Re-run for the full hold.")
        return 3
    case .failed:
        print("S0 RESULT: FAILED — failed checks: \(report.checks.filter { !$0.passed }.map(\.id).joined(separator: ", ")). The tap has been torn down; nothing was ever suppressed. Report this output; no further test runs.")
        return 1
    case .notRun(let why):
        print("S0 RESULT: NOT RUN — \(why)")
        if !AXIsProcessTrusted() {
            print("To run S0 you grant Accessibility yourself to the app that launched this tool (System Settings → Privacy & Security → Accessibility). This tool never asks for it.")
        }
        return 4
    }
}
#endif
