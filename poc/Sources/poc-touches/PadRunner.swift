import ApplicationServices
import CMultitouchShim
import Foundation
import PoCCore

private func geometry(_ withBottom: Bool) -> ZoneGeometry { ZoneGeometry(bottomBand: withBottom ? 0.15 : nil) }

// MARK: - mods (modifier diagnostic only)

func runMods(seconds: Double?) -> Int32 {
    hostEnvironment()
    print("permission preflight: inputMonitoring=\(CGPreflightListenEventAccess())")
    let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    let counters = ModCounters()
    let monitor = ModifierMonitor(handler: { s in
        counters.add(s)
        func names(_ m: ModifierState) -> String { m.down.map(\.rawValue).sorted().joined(separator: "+").isEmpty ? "none" : m.down.map(\.rawValue).sorted().joined(separator: "+") }
        print(String(format: "[%8.3f] keycode=%-3d raw=0x%08llx bits=[%@] keycodes=[%@] consistent=%@ agree=%@ session=0x%08llx",
                     Double(s.hostTimeNs &- t0) / 1e9, s.keycode, s.rawFlags, names(s.bitsState), names(s.keycodeState),
                     s.consistent ? "yes" : "NO", s.sourcesAgree ? "yes" : "NO", s.sessionFlags))
    }, onTapDisabled: { print("[note] event tap disabled by \($0); re-enabled") })
    switch monitor.start() {
    case .permissionMissing: print(permissionHelp()); return 4
    case .tapCreationFailed: print("event tap creation FAILED even though preflight passed"); return 5
    case .ok: break
    }
    print("listening for modifier changes only (⌘ ⌥ ⌃ ⇧ fn). Press them; nothing else is read. Ctrl-C to stop\(seconds.map { " (auto-stop after \($0) s)" } ?? "").")
    let finish = FinishSignal()
    installSignalHandlers { finish.fire() }
    if let seconds { DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish.fire() } }
    finish.wait()
    let stoppedClean = reportStop("modifier monitor", monitor.stop())
    let c = counters.snapshot()
    print("\n=== ended === events=\(c.events) deviceBitInconsistent=\(c.inconsistent) sourcesDisagree=\(c.disagree) sessionFlagsDiffer=\(c.sessionDiffers) tapDisabled=\(monitor.tapDisabledCount)")
    return stoppedClean ? 0 : 6
}

final class ModCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var events = 0, inconsistent = 0, disagree = 0, sessionDiffers = 0
    func add(_ s: ModifierSample) {
        lock.lock(); defer { lock.unlock() }
        events += 1; if !s.consistent { inconsistent += 1 }; if !s.sourcesAgree { disagree += 1 }
        let mask: UInt64 = 0x00FF_FFFF
        if ModifierDecoder.state(fromFlags: s.sessionFlags & mask) != s.bitsState { sessionDiffers += 1 }
    }
    func snapshot() -> (events: Int, inconsistent: Int, disagree: Int, sessionDiffers: Int) { lock.lock(); defer { lock.unlock() }; return (events, inconsistent, disagree, sessionDiffers) }
}

// MARK: - pad (live view) and padtest (guided)

private struct Rig {
    let capture: TouchCapture
    let monitor: ModifierMonitor
    let engine: PadEngine
}

private func startRig(withBottom: Bool, allDevices: Bool, echo: Bool) -> Rig? {
    let capture = TouchCapture()
    let (rc, err) = capture.load()
    guard rc == 0 else { print("framework load FAILED (\(rc)): \(err)"); return nil }
    let engine = PadEngine(options: EngineOptions(echo: echo, safetyEnabled: false, geometry: geometry(withBottom)))
    let monitor = ModifierMonitor(handler: { engine.modifier($0) },
                                  onTapDisabled: { print("[note] modifier tap disabled by \($0)"); engine.sourceLost(.tapDisabled) },
                                  onReenabled: { engine.requestSnapshot() })
    switch monitor.start() {
    case .permissionMissing: print(permissionHelp()); reportStop("touch capture", capture.shutdown()); return nil
    case .tapCreationFailed: print("event tap creation FAILED even though preflight passed"); reportStop("touch capture", capture.shutdown()); return nil
    case .ok: break
    }
    capture.onSleep = { engine.sleeping() }
    capture.onWake = { engine.woke() }
    capture.installSleepWakeObservers()
    let started = capture.start(builtInOnly: !allDevices, log: { print("[note] \($0)") }, handler: { engine.touch($0) })
    guard !started.isEmpty else { print("no touch device started"); reportStop("modifier monitor", monitor.stop()); engine.close(); reportStop("touch capture", capture.shutdown()); return nil }
    engine.start()      // initial modifier resync: the pad cannot arm until a consistent snapshot has verified the state
    return Rig(capture: capture, monitor: monitor, engine: engine)
}

/// Ordered teardown: stop modifier callbacks (waits for one in flight), stop touch capture (same), then release the engine.
/// Returns false if anything did not stop cleanly; callers must surface that (exit code, warning). The engine is closed in every case.
@discardableResult
private func stopRig(_ rig: Rig) -> Bool {
    let m = reportStop("modifier monitor", rig.monitor.stop())
    let c = reportStop("touch capture", rig.capture.shutdown())
    rig.engine.close()
    return m && c
}

func runPad(seconds: Double?, withBottom: Bool, allDevices: Bool) -> Int32 {
    hostEnvironment()
    guard let rig = startRig(withBottom: withBottom, allDevices: allDevices, echo: true) else { return 4 }
    let g = geometry(withBottom)
    print("trigger: RIGHT ⌘ only (extra modifiers disable the pad). zones: left<\(g.leftBand) right>\(1 - g.rightBand) top(y>\(1 - g.topBand))\(g.bottomBand.map { " bottom(y<\($0))" } ?? " bottom=off") else center")
    print("live view — READ-ONLY: nothing is suppressed or injected. Ctrl-C to stop.")
    let finish = FinishSignal()
    installSignalHandlers { finish.fire() }
    if let seconds { DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish.fire() } }
    finish.wait()
    let tapDisabled = rig.monitor.tapDisabledCount
    let stoppedClean = stopRig(rig)
    let s = rig.engine.snapshotState()
    print("\n=== ended; released. armed=\(s.armed) touching=\(s.touching) trusted=\(s.trusted) modsTapDisabled=\(tapDisabled)")
    return stoppedClean ? 0 : 6
}

func runPadGuided(withBottom: Bool, allDevices: Bool, only: [String]?) -> Int32 {
    hostEnvironment()
    guard let rig = startRig(withBottom: withBottom, allDevices: allDevices, echo: true) else { return 4 }
    let finish = FinishSignal()
    installSignalHandlers { finish.fire() }
    DispatchQueue.global().async { finish.wait(); stopRig(rig); print("\ninterrupted: released"); exit(130) }

    let all = PadGuidedScript.steps(includeBottom: withBottom)
    if let only, let bad = only.first(where: { id in !all.contains { $0.id == id } }) {
        print("unknown step id '\(bad)'. valid: \(all.map(\.id).joined(separator: ", "))"); stopRig(rig); return 2
    }
    let steps = all.filter { only?.contains($0.id) ?? true }

    print("""

    ===== HoldPad Phase 4B guided validation: modifier activation + zones (read-only) =====
    Nothing is suppressed, injected or changed. Trigger = RIGHT ⌘ (any extra modifier disables it). Zones are our own defaults.
    "WOULD CLAIM" lines show what a claim would be; in 4B they have no effect. Only modifier KEY CHANGES (not typed text)
    and your Return presses in this terminal are read. Ctrl-C quits cleanly.
    """)

    var report: [(PadGuidedStep, PadStepStats, [CheckResult])] = []
    var passed = 0, failed = 0
    for (n, step) in steps.enumerated() {
        print("\n--- Step \(n + 1)/\(steps.count): \(step.title)\n    \(step.instruction)")
        print("    Press Return to START.", terminator: " "); fflush(stdout)
        guard readLine() != nil else { print("\nstdin closed; aborting"); break }
        rig.engine.beginStep()
        print("    >>> recording. Do the action, RELEASE ALL KEYS and LIFT ALL FINGERS, then press Return.", terminator: " "); fflush(stdout)
        guard readLine() != nil else { print("\nstdin closed; aborting"); _ = rig.engine.endStep(); break }
        Thread.sleep(forTimeInterval: 0.3)
        let (stats, armed, mods, touching) = rig.engine.endStep()
        var count: Int?
        if let q = step.asksCount { print("    \(q)", terminator: " "); fflush(stdout); count = readLine().flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
        var checks = step.evaluate(stats, count)
        checks.append(CheckResult(name: "safety: no claim ever started while disarmed or after a second finger", passed: stats.claimsWhileDisarmed == 0 && stats.resurrectedClaims == 0,
                                  detail: "claimsWhileDisarmed=\(stats.claimsWhileDisarmed) resurrectedClaims=\(stats.resurrectedClaims)"))
        checks.append(CheckResult(name: "pad not left armed / nothing held at end of step", passed: !armed && mods.down.isEmpty && touching == 0,
                                  detail: "armed=\(armed) modifiersDown=\(mods.down.map(\.rawValue).sorted()) fingersDown=\(touching)"))
        if step.asksHumanConfirmation {
            print("    Did all those shortcuts work exactly as normal? (y/n)", terminator: " "); fflush(stdout)
            let a = (readLine() ?? "").lowercased().trimmingCharacters(in: .whitespaces)
            checks.append(CheckResult(name: "human: shortcuts worked normally", passed: a.hasPrefix("y"), detail: "answer: '\(a)'"))
        }
        report.append((step, stats, checks))
        for c in checks { print("    \(mark(c)) \(c.name)\(c.detail.isEmpty ? "" : ": \(c.detail)")") }
    }

    print("\n===== REPORT =====")
    for (step, _, checks) in report {
        let f = checks.filter { $0.passed == false }
        failed += f.count; passed += checks.filter { $0.passed == true }.count
        print("\(f.isEmpty ? "PASS" : "FAIL")  \(step.title)")
        for c in f { print("      FAILED: \(c.name) — \(c.detail)") }
    }
    print("modifier tap disabled events: \(rig.monitor.tapDisabledCount)")
    printCounters(rig.capture)
    let stoppedClean = stopRig(rig)
    print("\nautomatic checks: \(passed) passed, \(failed) failed. HEURISTICS — your observation is the acceptance evidence.")
    return (failed == 0 && stoppedClean) ? 0 : 1
}

private func mark(_ c: CheckResult) -> String {
    switch c.passed { case true?: return "[ok]  "; case false?: return "[FAIL]"; case nil: return "[info]" }
}
