import ApplicationServices
import CoreGraphics
import Foundation
import PoCCore

/// `tap-compare --i-approve-tap-compare` — diagnostic comparison with LISTEN-ONLY taps (cannot drop or change input). Needs Input Monitoring
/// (read-only preflight, never prompts), not Accessibility. Runs the six fixed variants (≈ 23 s) one after another, each with a fresh tap and a
/// pass-through-only context, checks every teardown, then prints the per-variant facts and the pre-agreed reading. It is evidence-gathering:
/// its exit code says whether it COMPLETED, not whether anything "passed".
func runTapCompare(approved: Bool) -> Int32 {
    hostEnvironment()
    let planned = TapCompare.variants.reduce(0) { $0 + $1.plannedDurationMs } / 1000
    guard approved else {
        print("""
        tap-compare — NOT RUN: needs the explicit flag --i-approve-tap-compare (and your approval).
        It would create six short-lived LISTEN-ONLY event taps one after another (≈ \(planned) s in total), each with a pass-through-only callback, to see
        which step of the S0 sequence the tapDisabledByUserInput notification follows. It cannot drop, change or delay any input, creates no active tap,
        requests no permission and changes no setting.
        """)
        return 2
    }
    guard CGPreflightListenEventAccess() else {
        print("tap-compare — NOT RUN: Input Monitoring is not granted to this process (needed for listen-only taps; this tool never asks for it).")
        return 4
    }
    print("""
    tap-compare: LISTEN-ONLY diagnostic, ≈ \(planned) s, nothing can be dropped, changed or delayed. Leave the pointer and keyboard alone, or use them normally.
    Stop commands if anything feels wrong: Ctrl-C here, or from a second Terminal:  kill \(getpid())   (then kill -9 \(getpid()))
    """)
    let finish = FinishSignal(); installSignalHandlers { finish.fire() }
    let sleep: (Int) -> Bool = { ms in
        var left = ms
        while left > 0 { if finish.isFired { return false }; let s = min(left, 50); Thread.sleep(forTimeInterval: Double(s) / 1000); left -= s }
        return !finish.isFired
    }
    var results: [VariantResult] = []
    for v in TapCompare.variants {
        if finish.isFired { break }
        print("\n--- \(v.id): \(v.title)  (≈ \(v.plannedDurationMs / 1000) s)")
        let state = SuppressionState()
        let driver = ListenOnlyCompareTap(state: state, setup: v.setup)
        let r = TapCompare.run(v, driver: driver, sleep: sleep)
        print(TapCompare.describe(r))
        results.append(r)
        if r.stopResult != nil && r.stopResult != .clean { print("teardown was NOT clean — stopping here."); break }
        if !r.started { print("the listen-only tap could not be created/started — stopping here."); break }
    }
    print("\n=== facts per variant")
    for r in results { print(TapCompare.describe(r)) }
    print("\n=== reading (rules fixed in advance)")
    for line in TapCompare.interpret(results) { print("• \(line)") }
    let interrupted = finish.isFired || results.contains { $0.interrupted }
    let complete = results.count == TapCompare.variants.count && results.allSatisfy(\.completed)
    print("\ntap-compare \(complete ? "COMPLETED" : interrupted ? "INTERRUPTED" : "INCOMPLETE") (\(results.count) of \(TapCompare.variants.count) variants run). This is evidence, not a pass/fail.")
    return complete ? 0 : interrupted ? 3 : 5
}
