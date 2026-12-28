#if !HOLDPAD_MVP
import ApplicationServices
import CoreGraphics
import Foundation
import PoCCore

/// `suppress-live --i-approve-s2 [--seconds N]` — Phase 4C-1 tests S2…S7 in ONE attended session: REAL SUPPRESSION of pointer motion.
///
/// THIS IS THE FIRST COMMAND THAT CAN FREEZE YOUR POINTER. It runs the full, already hardware-verified safety stack (touch + modifier
/// pipeline, `PadCoordinator`, `SafetyCore`, lock-free state, independent watchdog, listen-only emergency monitor) with a REAL active tap whose
/// callback drops POINTER MOTION ONLY (mouseMoved / dragged), only while: live-authorised ∧ emergency monitor healthy ∧ a current claim ∧ ≤ 5 s
/// since it began (hard cap, not extendable) ∧ ≤ 150 ms since the last heartbeat. Keyboard, clicks, scrolling and gestures are never in the tap's
/// mask. It injects nothing and changes no setting. The tap is disabled whenever no claim exists.
/// Needs Accessibility (granted by the user; read-only check) and Input Monitoring. Refuses to run if the emergency monitor cannot start.
func runSuppressLive(approved: Bool, seconds: Double, guided: Bool) -> Int32 {
    hostEnvironment()
    let total = max(10, min(seconds, 180))
    guard approved else {
        print("""
        suppress-live (Phase 4C-1 S2…S7) — NOT RUN: this test REALLY SUPPRESSES POINTER MOTION and needs the explicit flag --i-approve-s2 (and your approval).
        This test drops pointer-motion events for at most 5 s per claim. Whether the on-screen arrow stays still is a separate observation.
        Keyboard, clicks and gestures are never suppressed. Session length ≈ \(Int(total)) s. It injects nothing and changes no setting.
        """)
        return 2
    }
    print("""
    ===== suppress-live (S2…S7): REAL SUPPRESSION of POINTER MOTION, \(Int(total)) s =====
    The tap drops pointer-motion events only during a claim: hold right ⌘ (the printed chord in guided S7), then touch down with exactly one finger.
    Every claim ends by itself within 5 s. The drop count does not measure whether the on-screen arrow moved.
    Keyboard, clicks, scrolling and gestures are never suppressed. Nothing is injected or changed.
    STOP / RECOVER: release ⌘ or lift the finger · Esc ×3 quickly · hold ⌃⌥⌘ and press Esc · Ctrl-C in this terminal ·
    from a second Terminal:  kill \(getpid())   (then kill -9 \(getpid())). q + Return quits.
    """)
    if guided {
        print("Guided: Return starts each step; Return again stops it. Suppression is disabled between steps.")
    } else {
        print("""
    r + Return re-enables after an emergency.
    Suggested order (each ≈ 5–10 s; tell me what you SEE after each): S2 hold ⌘ + slide one finger on the left edge, lift → pointer frozen while sliding, free after lifting ·
    S3 start a slide then release ⌘ → frees at once · S4 hold ⌘ and keep one finger sliding > 5 s → motion resumes at ≈ 5 s, the same finger must lift before another claim ·
    S5 with ⌘ held: two-finger scroll, pinch, rotate, 3/4-finger swipes, 1→2 fingers → native gestures unaffected, pointer free with 2 fingers ·
    S6 during a claim press Esc ×3 (re-enable with r + Return). Use --guided for S7: it configures the exact emergency chord as the trigger for that step.
    """)
    }
    print("permissions as seen by this process (no prompts): inputMonitoring=\(CGPreflightListenEventAccess()) accessibility=\(AXIsProcessTrusted())")

    let capture = TouchCapture()
    let (rc, err) = capture.load()
    guard rc == 0 else { print("framework load FAILED (\(rc)): \(err)"); return 1 }

    let suppression = SuppressionState()
    let adapter = ActiveTapAdapter(state: suppression, passThroughOnly: false)
    switch adapter.create() {                                                   // created DISABLED; the bridge enables it for one claim at a time
    case .accessibilityMissing:
        print("suppress-live — NOT RUN: Accessibility is not granted to this process; nothing was created (this tool never asks for it).")
        reportStop("touch capture", capture.shutdown()); return 4
    case .failed:
        print("suppress-live — NOT RUN: the active tap could not be created; nothing was suppressed.")
        reportStop("touch capture", capture.shutdown()); return 5
    case .created: break
    }
    guard adapter.creationReport?.enabledAfterDisable == false, !adapter.tapIsEnabled() else {
        print("suppress-live — NOT RUN: could not confirm the active tap's initial disable; no suppression was authorised.")
        reportStop("touch capture", capture.shutdown())
        reportStop("active tap", adapter.stopTap())
        return 5
    }
    let bridge = LiveTapBridge(driver: adapter, state: suppression)
    let engine = PadEngine(options: EngineOptions(echo: true, safetyEnabled: true, guidedLive: guided, simulateAccessibility: false, stallAfterClaimMs: 0,
                                                  trigger: .rightCommand, geometry: ZoneGeometry()),
                           suppression: suppression, liveBridge: bridge)
    engine.liveTapCreated(success: true, accessibilityTrusted: true)
    let monitor = ModifierMonitor(handler: { engine.modifier($0) },
                                  onTapDisabled: { print("[note] modifier tap disabled by \($0)"); engine.sourceLost(.tapDisabled) },
                                  onReenabled: { engine.requestSnapshot() })
    func abort(_ why: String, _ code: Int32, em: EmergencyMonitor? = nil, mod: Bool = false) -> Int32 {
        print("suppress-live — NOT RUN: \(why)")
        if let em { reportStop("emergency monitor", em.stop()) }
        if mod { reportStop("modifier monitor", monitor.stop()) }
        reportStop("touch capture", capture.shutdown()); engine.close(); return code
    }
    switch monitor.start() {
    case .permissionMissing: print(permissionHelp()); return abort("Input Monitoring is missing", 4)
    case .tapCreationFailed: return abort("the modifier tap could not be created", 5)
    case .ok: break
    }
    let em = EmergencyMonitor(state: suppression, onTrigger: { engine.emergencyTriggered($0) }, onTapDisabled: { print("[note] emergency tap disabled by \($0); re-enabled") })
    engine.emergencyHealthProbe = { em.isEnabled }
    guard em.start() == .ok else { return abort("the independent emergency monitor could not start; suppression is never allowed without it", 5, mod: true) }
    capture.onSleep = { engine.sleeping() }
    capture.onWake = { engine.woke() }
    capture.installSleepWakeObservers()
    let started = capture.start(builtInOnly: true, log: { print("[note] \($0)") }, handler: { engine.touch($0) })
    guard !started.isEmpty else { return abort("no touch device started", 3, em: em, mod: true) }
    print("emergency monitor: running (listen-only); active tap: created DISABLED (enabled only while a claim exists)")
    engine.setEcho(!guided)
    engine.start()

    let finish = FinishSignal(); installSignalHandlers { finish.fire() }
    let guidedComplete = FinishSignal()
    DispatchQueue.global().asyncAfter(deadline: .now() + total) { finish.fire() }
    Thread.detachNewThread {
        if guided {
            if runLiveGuided(engine: engine, context: adapter.context, finish: finish) { guidedComplete.fire() }
            finish.fire()
            return
        }
        while let line = readLine() {
            switch line.trimmingCharacters(in: .whitespaces).lowercased() {
            case "r": engine.reenable()
            case "q": finish.fire(); return
            default: break
            }
        }
    }
    finish.wait()

    // Ordered, result-checked teardown: emergency monitor, modifier monitor, touch capture, then the engine (which de-authorises, disables and stops the tap).
    var clean = reportStop("emergency monitor", em.stop())
    clean = reportStop("modifier monitor", monitor.stop()) && clean
    clean = reportStop("touch capture", capture.shutdown()) && clean
    clean = engine.close() && clean
    let c = engine.counterSnapshot()
    let ctx = adapter.context
    var input = LiveSessionInput()
    input.claims = c.claims; input.hardCapReleases = c.hardCaps; input.maxClaimNs = c.maxClaimNs; input.releases = c.releases
    input.emergencies = c.emergencies; input.permissionLosses = c.permissionLosses; input.invalidFrames = c.invalidFrames
    input.droppedEvents = ctx.eventsDropped; input.ordinaryEvents = ctx.ordinaryEvents; input.authorizeAttempts = suppression.authorizeAttempts
    input.timeouts = ctx.timeoutCount; input.unexplained = ctx.unexplainedCount; input.explained = ctx.explainedCount
    input.bridgeFailures = bridge.failures.map { "\($0)" }
    input.teardownClean = clean
    input.finalTapEnabled = adapter.tapIsEnabled(); input.finalAuthorized = suppression.liveAuthorized; input.finalGeneration = suppression.currentGeneration
    let report = LiveSession.evaluate(input)

    print("\n=== suppress-live ended; \(clean ? "everything released" : "SOME CALLBACKS DID NOT DRAIN — see warnings") ===")
    print(engine.summary())
    for line in report.info { print("info: \(line)") }
    for chk in report.checks { print("[\(chk.passed ? "PASS" : "FAIL")] \(chk.id) \(chk.title): \(chk.detail)") }
    switch report.outcome {
    case .passed:
        if guided, !guidedComplete.isFired {
            print("S2…S7 RESULT: INCOMPLETE — guided steps or observations remain; L1–L9 passed for recorded activity.")
            return 3
        }
        if guided {
            print("S2…S7 guided steps complete; L1–L9 passed. Keep the log for review.")
            return 0
        }
        print("S2…S7 machine checks: PASSED (\(report.checks.count)) — NOT a verdict on S2–S7 by itself: report what you SAW per step (frozen while sliding? free after lift / ⌘ release / 5 s / Esc×3 / ⌃⌥⌘Esc? keyboard and gestures unaffected?)")
        return 0
    case .incomplete(let why): print("S2…S7 RESULT: INCOMPLETE — \(why)"); return 3
    case .failed: print("S2…S7 RESULT: FAILED — failed checks: \(report.checks.filter { !$0.passed }.map(\.id).joined(separator: ", ")). Report this output; no further live test."); return 1
    case .notRun(let why): print("S2…S7 RESULT: NOT RUN — \(why)"); return 4
    }
}
#endif
