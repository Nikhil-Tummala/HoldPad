import ApplicationServices
import CoreGraphics
import Foundation
import PoCCore

/// `suppress-dry` — Phase 4C-0 read-only diagnostic of the WHOLE safety stack.
///
/// It NEVER creates an active event tap, never suppresses pointer input, never injects synthetic input and never changes a system
/// setting. What it does: runs the real touch + modifier pipeline, the real `PadCoordinator`, `SafetyCore`, lock-free
/// `SuppressionState`, watchdog and emergency monitor, and logs what a suppression tap callback WOULD have decided (the "tap
/// probe"). The only taps it creates are the two LISTEN-ONLY ones (modifier flags; key-down for Esc×3 / ⌃⌥⌘Esc, key codes classified
/// as escape/other and discarded).
func runSuppressDry(seconds: Double?, withBottom: Bool, emergency: Bool, stallMs: Int, allDevices: Bool) -> Int32 {
    hostEnvironment()
    print("""
    ===== suppress-dry (Phase 4C-0): DRY RUN =====
    No active event tap is created. Nothing is suppressed, injected or changed. Lines starting with `[tap probe]` / `##` show what the
    safety stack WOULD do. Keys while running: r + Return = re-enable after an emergency, q + Return = quit. Ctrl-C quits cleanly.
    Emergency gestures under test: Esc ×3 (≤ 1.5 s, no other key between) and ⌃⌥⌘ + Esc.
    """)
    print("permissions as seen by this process (no prompts): inputMonitoring=\(CGPreflightListenEventAccess()) accessibility(not required in the dry run)=\(AXIsProcessTrusted())")

    let capture = TouchCapture()
    let (rc, err) = capture.load()
    guard rc == 0 else { print("framework load FAILED (\(rc)): \(err)"); return 1 }

    let suppression = SuppressionState()          // private to this run; no tap will ever read it
    let engine = PadEngine(options: EngineOptions(echo: true, safetyEnabled: true, simulateAccessibility: true, stallAfterClaimMs: stallMs,
                                                  trigger: .rightCommand, geometry: ZoneGeometry(bottomBand: withBottom ? 0.15 : nil)),
                           suppression: suppression)
    let monitor = ModifierMonitor(handler: { engine.modifier($0) },
                                  onTapDisabled: { print("[note] modifier tap disabled by \($0)"); engine.sourceLost(.tapDisabled) },
                                  onReenabled: { engine.requestSnapshot() })
    switch monitor.start() {
    case .permissionMissing: print(permissionHelp()); reportStop("touch capture", capture.shutdown()); return 4
    case .tapCreationFailed: print("modifier tap creation FAILED even though preflight passed"); reportStop("touch capture", capture.shutdown()); return 5
    case .ok: break
    }
    var emergencyMonitor: EmergencyMonitor?
    if emergency {
        let em = EmergencyMonitor(state: suppression, onTrigger: { engine.emergencyTriggered($0) }, onTapDisabled: { print("[note] emergency tap disabled by \($0); re-enabled") })
        switch em.start() {
        case .ok: emergencyMonitor = em; engine.emergencyHealthProbe = { em.isEnabled }; print("emergency monitor: running (listen-only; key codes classified escape/other and discarded)")
        default: print("emergency monitor could NOT start: the dry run continues, but Esc×3 / ⌃⌥⌘Esc are NOT being watched")
        }
    } else { print("emergency monitor: not started (--no-emergency): the monitor counts as UNHEALTHY, so NO claim can begin in this run") }
    capture.onSleep = { engine.sleeping() }
    capture.onWake = { engine.woke() }
    capture.installSleepWakeObservers()
    let started = capture.start(builtInOnly: !allDevices, log: { print("[note] \($0)") }, handler: { engine.touch($0) })
    guard !started.isEmpty else {
        print("no touch device started")
        reportStop("modifier monitor", monitor.stop())
        if let em = emergencyMonitor { reportStop("emergency monitor", em.stop()) }
        engine.close(); reportStop("touch capture", capture.shutdown()); return 3
    }
    engine.start()

    let finish = FinishSignal()
    installSignalHandlers { finish.fire() }
    if let seconds { DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish.fire() } }
    Thread.detachNewThread {                                  // stdin: re-enable / quit (only your own typed commands in this terminal)
        while let line = readLine() {
            switch line.trimmingCharacters(in: .whitespaces).lowercased() {
            case "r": engine.reenable()
            case "q": finish.fire(); return
            default: break
            }
        }
    }
    finish.wait()

    // Ordered, result-checked teardown. Emergency first (independent), then modifier, then touch, then the engine.
    var clean = true
    if let em = emergencyMonitor { clean = reportStop("emergency monitor", em.stop()) && clean }
    clean = reportStop("modifier monitor", monitor.stop()) && clean
    clean = reportStop("touch capture", capture.shutdown()) && clean
    engine.close()
    print("\n=== dry run ended; everything released (\(clean ? "all callbacks drained" : "SOME CALLBACKS DID NOT DRAIN — see warnings")) ===")
    print(engine.summary())
    printCounters(capture)
    print("state at exit: current claim generation=\(suppression.currentGeneration) emergencyLatched=\(suppression.emergencyLatched) (tap decision now: \(suppression.decide(nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))))")
    return clean ? 0 : 6
}


// MARK: - guided variant (Return to start a step, Return to stop it; automatic checks)

func runSuppressDryGuided(withBottom: Bool, allDevices: Bool, only: [String]?) -> Int32 {
    hostEnvironment()
    let capture = TouchCapture()
    let (rc, err) = capture.load()
    guard rc == 0 else { print("framework load FAILED (\(rc)): \(err)"); return 1 }
    let suppression = SuppressionState()
    let engine = PadEngine(options: EngineOptions(echo: true, safetyEnabled: true, simulateAccessibility: true, stallAfterClaimMs: 0,
                                                  trigger: .rightCommand, geometry: ZoneGeometry(bottomBand: withBottom ? 0.15 : nil)),
                           suppression: suppression)
    let monitor = ModifierMonitor(handler: { engine.modifier($0) },
                                  onTapDisabled: { print("[note] modifier tap disabled by \($0)"); engine.sourceLost(.tapDisabled) },
                                  onReenabled: { engine.requestSnapshot() })
    switch monitor.start() {
    case .permissionMissing: print(permissionHelp()); reportStop("touch capture", capture.shutdown()); return 4
    case .tapCreationFailed: print("modifier tap creation FAILED even though preflight passed"); reportStop("touch capture", capture.shutdown()); return 5
    case .ok: break
    }
    let em = EmergencyMonitor(state: suppression, onTrigger: { engine.emergencyTriggered($0) }, onTapDisabled: { print("[note] emergency tap disabled by \($0); re-enabled") })
    engine.emergencyHealthProbe = { em.isEnabled }
    guard em.start() == .ok else {
        print("emergency monitor could NOT start; the guided dry run needs it"); reportStop("modifier monitor", monitor.stop()); reportStop("touch capture", capture.shutdown()); return 5
    }
    capture.onSleep = { engine.sleeping() }
    capture.onWake = { engine.woke() }
    capture.installSleepWakeObservers()
    let started = capture.start(builtInOnly: !allDevices, log: { print("[note] \($0)") }, handler: { engine.touch($0) })
    @Sendable func teardown() -> Bool {                // idempotent: safe if Ctrl-C and the normal path both reach it
        var clean = reportStop("emergency monitor", em.stop())
        clean = reportStop("modifier monitor", monitor.stop()) && clean
        clean = reportStop("touch capture", capture.shutdown()) && clean
        engine.close()
        return clean
    }
    guard !started.isEmpty else { print("no touch device started"); _ = teardown(); return 3 }
    engine.start()

    let finish = FinishSignal()
    installSignalHandlers { finish.fire() }
    DispatchQueue.global().async { finish.wait(); let ok = teardown(); print("\ninterrupted: \(ok ? "everything released" : "NOT everything confirmed released")"); exit(ok ? 130 : 6) }

    let all = DryGuidedScript.steps()
    if let only, let bad = only.first(where: { id in !all.contains { $0.id == id } }) {
        print("unknown step id '\(bad)'. valid: \(all.map(\.id).joined(separator: ", "))"); _ = teardown(); return 2
    }
    let steps = all.filter { only?.contains($0.id) ?? true }

    print("""

    ===== HoldPad Phase 4C-0 guided DRY RUN =====
    No active tap exists. Nothing is suppressed, injected or changed: the pointer, clicks and keyboard behave normally.
    Lines starting with `##` and `[tap probe]` show what the safety stack WOULD do. For EACH step the order is:
        1) read the instruction   2) press RETURN (recording starts, you will see `RECORDING`)   3) do the action   4) press RETURN again.
    Nothing is printed between steps, and anything you do BEFORE step 2 is not recorded. Anything you type is only used to detect Return.
    The emergency monitor classifies each key as Escape or other and discards the code; nothing is logged. Ctrl-C quits cleanly.
    """)

    var report: [(DryGuidedStep, [CheckResult])] = []
    engine.setEcho(false)
    for (n, step) in steps.enumerated() {
        print("\n--- Step \(n + 1)/\(steps.count): \(step.title)\n    \(step.instruction.replacingOccurrences(of: "\n", with: "\n    "))")
        engine.setEcho(false)                              // nothing is printed until you press Return: do NOT perform the action yet
        print("    >>> Do NOT start yet. Read the instruction, then press Return to START recording.", terminator: " "); fflush(stdout)
        guard readLine() != nil else { print("\nstdin closed; aborting"); break }
        var stallMs = 0
        if case .armStall(let ms) = step.setup { stallMs = ms }
        let early = engine.beginDryStep(stallMs: stallMs)
        if early > 0 { print("    (!) \(early) touch/key events happened BEFORE you pressed Return to start. They were NOT recorded. Do the action AFTER pressing Return.") }
        print("    >>> RECORDING — do the action NOW. When done: RELEASE ALL KEYS and LIFT ALL FINGERS, then press Return to STOP.", terminator: " "); fflush(stdout)
        guard readLine() != nil else { print("\nstdin closed; aborting"); _ = engine.endDryStep(); break }
        Thread.sleep(forTimeInterval: 0.4)
        let data = engine.endDryStep()
        engine.setEcho(false)
        let checks = step.evaluate(data)
        if data.emergencyLatchedAtEnd {                    // after EVERY step: a latch set by surprise must not contaminate the next step
            engine.reenableAndWait()
            print("    (the emergency latch was set during this step; this tool cleared it so the next step starts clean\(step.reenableAfter ? "" : " — it was NOT expected in this step")")
        }
        report.append((step, checks))
        for c in checks { print("    \(mark(c)) \(c.name)\(c.detail.isEmpty ? "" : ": \(c.detail)")") }
    }

    print("\n===== REPORT =====")
    var passed = 0, failed = 0
    for (step, checks) in report {
        let f = checks.filter { $0.passed == false }
        failed += f.count; passed += checks.filter { $0.passed == true }.count
        print("\(f.isEmpty ? "PASS" : "FAIL")  \(step.title)")
        for c in f { print("      FAILED: \(c.name) — \(c.detail)") }
    }
    let clean = teardown()
    print("\n\(engine.summary())")
    print("state at exit: claim generation=\(suppression.currentGeneration) emergencyLatched=\(suppression.emergencyLatched)")
    print("\nautomatic checks: \(passed) passed, \(failed) failed; shutdown \(clean ? "clean" : "NOT CLEAN"). HEURISTICS — your observation is the acceptance evidence.")
    return (failed == 0 && clean) ? 0 : 1
}

private func mark(_ c: CheckResult) -> String {
    switch c.passed { case true?: return "[ok]  "; case false?: return "[FAIL]"; case nil: return "[info]" }
}
