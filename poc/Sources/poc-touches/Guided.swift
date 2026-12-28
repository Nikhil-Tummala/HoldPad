import Foundation
import PoCCore

/// Accumulates stats for the step in progress; written by the consumer thread, read by the guided thread.
final class StepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var current: StepStats?
    private var _lastFrameNs: UInt64 = 0
    /// Host time of the most recent frame of any kind (used to tell a held finger from a stuck contact).
    var lastFrameNs: UInt64 { lock.lock(); defer { lock.unlock() }; return _lastFrameNs }
    func begin() { lock.lock(); current = StepStats(); lock.unlock() }
    func end() -> StepStats { lock.lock(); defer { lock.unlock() }; let s = current ?? StepStats(); current = nil; return s }
    func ingest(_ u: CaptureUpdate) {
        lock.lock(); defer { lock.unlock() }
        _lastFrameNs = u.frame.hostTimeNs
        guard current != nil else { return }
        switch u.decode {
        case .failure: current!.decodeFailures += 1
        case .success(let d):
            current!.ingest(contacts: d.contacts, events: u.events, touchingNow: u.touchingNow, newAnomalies: u.newAnomalies)
        }
    }
}

func runGuided(allDevices: Bool, only: [String]?) -> Int32 {
    hostEnvironment()
    let capture = TouchCapture()
    let (rc, err) = capture.load()
    guard rc == 0 else { print("framework load FAILED (\(rc)): \(err)"); return 1 }

    let recorder = StepRecorder()
    capture.installSleepWakeObservers()
    let started = capture.start(builtInOnly: !allDevices, log: { print("[note] \($0)") }) { recorder.ingest($0) }
    guard !started.isEmpty else { print("no device started"); reportStop("touch capture", capture.shutdown()); return 3 }

    let finish = FinishSignal()
    installSignalHandlers { finish.fire() }
    DispatchQueue.global().async { finish.wait(); let ok = reportStop("touch capture", capture.shutdown()); print("\ninterrupted: \(ok ? "devices released" : "NOT confirmed released")"); exit(ok ? 130 : 6) }

    print("""

    ===== HoldPad Phase 4A guided hardware validation (read-only) =====
    Devices started: \(started). Nothing is suppressed, injected or changed; the Mac behaves normally.
    Only your Return key presses in THIS terminal are read (to end each step). Ctrl-C quits cleanly.
    For multi-finger steps: rest the fingers, do not swipe/pinch (that would trigger native macOS gestures
    and could switch windows away from this terminal).
    Before pressing Return in each step: LIFT ALL FINGERS (the tool then checks for phantom contacts).
    """)

    var results: [(GuidedStep, StepStats, [CheckResult])] = []
    var byID: [String: StepStats] = [:]
    let allSteps = GuidedScript.steps()
    if let only, let bad = only.first(where: { id in !allSteps.contains { $0.id == id } }) {
        print("unknown step id '\(bad)'. valid ids: \(allSteps.map(\.id).joined(separator: ", "))"); reportStop("touch capture", capture.shutdown()); return 2
    }
    let steps = allSteps.filter { only?.contains($0.id) ?? true }
    for (n, step) in steps.enumerated() {
        print("\n--- Step \(n + 1)/\(steps.count): \(step.title)\n    \(step.instruction)")
        print("    Press Return to START this step.", terminator: " ")
        guard ask() != nil else { print("\nstdin closed; aborting"); break }
        recorder.begin()
        print("    >>> recording. Perform the action, lift all fingers, then press Return.", terminator: " ")
        guard ask() != nil else { print("\nstdin closed; aborting"); _ = recorder.end(); break }
        // Phantom check: poll up to 2 s. A finger still lifting keeps producing frames; a stuck contact produces none.
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var leftover = capture.totalTouchingNow
        while leftover > 0, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0 < 2_000_000_000 {
            Thread.sleep(forTimeInterval: 0.05)
            leftover = capture.totalTouchingNow
        }
        let waitedMs = Int((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1_000_000)
        let sinceFrameMs = Int((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- recorder.lastFrameNs) / 1_000_000)
        let stats = recorder.end()
        var checks = step.evaluate(stats)
        let phantomDetail: String
        if leftover == 0 { phantomDetail = waitedMs < 100 ? "touching after lift = 0" : "cleared after \(waitedMs) ms (a finger was still lifting; frames were arriving)" }
        else { phantomDetail = sinceFrameMs < 300 ? "touching = \(leftover) after 2 s and frames are STILL ARRIVING (last \(sinceFrameMs) ms ago): a finger is still on the pad" : "touching = \(leftover) after 2 s and NO frames for \(sinceFrameMs) ms: STUCK CONTACT (tool or framework fault)" }
        checks.append(CheckResult(name: "no phantom contacts after lift (≤ 2 s)", passed: leftover == 0, detail: phantomDetail))
        if step.id == "tap-cycles" {
            print("    How many touches did you actually make? (enter a number)", terminator: " ")
            if let line = ask(), let n = Int(line.trimmingCharacters(in: .whitespaces)) {
                checks.append(CheckResult(name: "tool's touch-down count matches your count (±1)", passed: abs(stats.downs - n) <= 1, detail: "you: \(n), tool: \(stats.downs) downs; contacts that only hovered (states 1/2 without 3): \((stats.stateHistogram[1] ?? 0) - stats.downs)"))
            }
        }
        results.append((step, stats, checks))
        byID[step.id] = stats
        for c in checks { print("    \(mark(c)) \(c.name): \(c.detail)") }
    }

    print("\n===== REPORT =====")
    var failed = 0, passed = 0
    for (step, stats, checks) in results {
        let f = checks.filter { $0.passed == false }.count
        failed += f; passed += checks.filter { $0.passed == true }.count
        print("\(f == 0 ? "PASS" : "FAIL")  \(step.title)  [frames=\(stats.frames) downs=\(stats.downs) ups=\(stats.ups) maxTouching=\(stats.maxTouching) states=\(stats.stateHistogram.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ","))]")
        for c in checks where c.passed == false { print("      FAILED: \(c.name) — \(c.detail)") }
    }
    let cross = GuidedScript.crossChecks(byID)
    for c in cross { print("\(mark(c)) \(c.name): \(c.detail)"); if c.passed == false { failed += 1 } else if c.passed == true { passed += 1 } }
    printCounters(capture)
    printAbiSummary(capture)
    // Stride can only be established by a frame with ≥2 contacts, so only demand it when such a step ran.
    let multiFingerIDs: Set<String> = ["two-fingers", "three-fingers", "four-fingers", "five-fingers"]
    let needsStride = steps.contains { multiFingerIDs.contains($0.id) }
    let strideOK = capture.establishedStride != nil || !needsStride
    if !strideOK { print("NOTE: record stride was never established (no frame with ≥ 2 contacts) — layout not fully validated"); failed += 1 }
    else if capture.establishedStride == nil { print("NOTE: no multi-finger step was selected, so the record stride was not (re)validated in this run") }
    let stopped = reportStop("touch capture", capture.shutdown())
    print("\nautomatic checks: \(passed) passed, \(failed) failed. These are HEURISTICS; your own observation (finger counts, movement, nothing odd in macOS) is the acceptance evidence.")
    return (failed == 0 && stopped) ? 0 : 1
}

private func mark(_ c: CheckResult) -> String {
    switch c.passed { case true?: return "[ok]  "; case false?: return "[FAIL]"; case nil: return "[info]" }
}

/// Reads one line from stdin (the user's Return key), flushing any pending prompt first.
private func ask() -> String? { fflush(stdout); return readLine() }
