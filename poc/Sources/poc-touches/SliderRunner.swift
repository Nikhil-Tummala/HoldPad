import ApplicationServices
import Foundation
import PoCCore

private func readSliderLevels(_ actions: any SystemActionDriving) -> [SystemSlider: Double] {
    var originals: [SystemSlider: Double] = [:]
    for slider in SystemSlider.allCases {
        do {
            let level = try actions.level(slider)
            originals[slider] = level
            print("\(slider.rawValue): \(String(format: "%.2f", level * 100))% (readable)")
        } catch { print("\(slider.rawValue): unavailable — \(error)") }
    }
    return originals
}

func runSliderStatus() -> Int32 {
    print("Read-only output volume and built-in brightness check. No permission prompts or writes.")
    return readSliderLevels(NativeSystemActions(writesApproved: false)).isEmpty ? 5 : 0
}

func runSliders(approved: Bool, tuning: SliderTuning, trigger: ModifierKey, seconds: Double) -> Int32 {
    guard approved else { print("NOT RUN: live volume and brightness changes require --i-approve-4d and an attended session."); return 2 }
    guard isatty(STDIN_FILENO) == 1, seconds.isFinite, (10...180).contains(seconds) else {
        print("NOT RUN: use an attended Terminal and a 10…180 s session."); return 2
    }
    guard CGPreflightListenEventAccess() else { print(permissionHelp()); return 4 }

    let actions = NativeSystemActions(writesApproved: approved)
    let originals = readSliderLevels(actions)
    guard !originals.isEmpty else { print("NOT RUN: neither slider has a supported target."); return 5 }

    let state = SuppressionState()
    let finish = FinishSignal()
    installSignalHandlers { state.latchEmergency(); finish.fire() }
    let runtime = SliderRuntime(options: EngineOptions(echo: false, simulateAccessibility: false, trigger: Trigger(keys: [trigger])),
        session: SystemSliderSession(driver: actions, tuning: tuning, originals: originals), state: state,
        interrupted: { _ in finish.fire() })

    if let issue = runtime.start() {
        print("NOT RUN: \(issue)")
        return runtime.stop() ? 5 : 1
    }
    print("READY for \(Int(seconds)) s. Hold \(trigger == .rightCommand ? "right ⌘" : "left ⌘") only; wait a beat, then slide one finger on the left (brightness) or right (volume).")
    print("Direction: \(tuning.reversed ? "toward you increases" : "away from you increases"); sensitivity \(tuning.sensitivity)×. Pointer, keyboard and native gestures are passed through.")
    print("Stop: Esc three times, ⌃⌥⌘Esc, or Ctrl-C. The test restores any setting it changed.")
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { state.latchEmergency(); finish.fire() }
    finish.wait()
    guard runtime.stop() else { return 1 }
    let summary = runtime.engine.sliderSummary()
    for slider in SystemSlider.allCases where originals[slider] != nil {
        print("\(slider.rawValue): \(summary.writes[slider, default: 0]) successful writes")
    }
    if summary.failures > 0 { print("FAILED: \(summary.failures) action error(s); see the log."); return 1 }
    let untested = originals.keys.filter { summary.writes[$0, default: 0] == 0 }.map(\.rawValue).sorted()
    if !untested.isEmpty { print("INCOMPLETE: no successful writes for \(untested.joined(separator: ", "))."); return 3 }
    print("System-action checks completed. Confirm the visible/audible changes, pass-through behaviour, and restored levels.")
    return 0
}
