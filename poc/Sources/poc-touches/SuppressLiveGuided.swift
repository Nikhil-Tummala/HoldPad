import Foundation
import PoCCore

enum LiveGuidedRelease: Equatable, CustomStringConvertible {
    case candidateEnded(CandidateEndReason), hardCap, emergency(EmergencyTrigger)

    var description: String {
        switch self {
        case .candidateEnded(.lifted): "finger lift"
        case .candidateEnded(.modifierReleased): "modifier release"
        case .candidateEnded(.secondFinger): "second-finger arrival"
        case .candidateEnded(let reason): "\(reason)"
        case .hardCap: "five-second cap"
        case .emergency(.escapeTriple): "Esc ×3"
        case .emergency(.modifierChord): "⌃⌥⌘ + Esc"
        }
    }
}

private struct LiveGuidedStep {
    let title: String
    let action: String
    let question: String
    let expectedRelease: LiveGuidedRelease
    var trigger: Trigger = .rightCommand

    static var steps: [Self] { [
        .init(title: "S2 — Lift the finger",
              action: "Hold right ⌘, wait a beat, and slide one finger for about 1 second. Lift your finger FIRST, keeping ⌘ down. Then let go of ⌘ and slide again to check that the arrow moves.",
              question: "Did the arrow stay still during the first slide and move normally on the second slide?",
              expectedRelease: .candidateEnded(.lifted)),
        .init(title: "S3 — Release right ⌘",
              action: "Hold right ⌘, wait a beat, and start sliding one finger. Release ⌘ while still sliding.",
              question: "Did the pointer resume as soon as you released ⌘?", expectedRelease: .candidateEnded(.modifierReleased)),
        .init(title: "S4 — Five-second cap",
              action: "Hold right ⌘, wait a beat, then keep the same finger sliding for more than 5 seconds without lifting. Keep both held briefly after the pointer resumes.",
              question: "Did the pointer resume around 5 seconds and stay free with the same finger still down?", expectedRelease: .hardCap),
        .init(title: "S5 — Add a second finger and try native gestures",
              action: "Hold right ⌘, wait a beat, and slide one finger. Once the pointer freezes, add a second finger. Then try two-finger scroll, pinch and rotate, and your usual three- or four-finger swipe.",
              question: "Did the pointer resume when the second finger landed, and did your native gestures work normally?", expectedRelease: .candidateEnded(.secondFinger)),
        .init(title: "S6 — Emergency release with Esc ×3",
              action: "Hold right ⌘, wait a beat, and slide one finger. As soon as you see CLAIM BEGAN and the pointer freezes, press Esc three times quickly without releasing ⌘ or lifting your finger.",
              question: "Did the pointer resume on the third Esc while you were still holding ⌘ and sliding?",
              expectedRelease: .emergency(.escapeTriple)),
        .init(title: "S7 — Emergency release with ⌃⌥⌘ + Esc",
              action: "For this step only, hold left Control, left Option and right ⌘ together BEFORE touching the trackpad. Wait a beat and slide one finger. As soon as you see CLAIM BEGAN and the pointer freezes, press Esc while keeping the chord and finger down.",
              question: "Did the pointer resume on Esc while you were still holding the chord and sliding?",
              expectedRelease: .emergency(.modifierChord), trigger: Trigger(keys: [.leftControl, .leftOption, .rightCommand]))
    ] }
}

func runLiveGuided(engine: PadEngine, context: TapContextHandle, finish: FinishSignal) -> Bool {
    let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{1b}"))
    func ask(_ prompt: String, accepts: Set<String>) -> String? {
        while !finish.isFired {
            print(prompt, terminator: " ")
            fflush(stdout)
            guard let line = readLine(), !finish.isFired else { return nil }
            // Esc itself passes through to Terminal and may be buffered before the closing Return.
            let answer = line.trimmingCharacters(in: separators).lowercased()
            if answer == "q" { return nil }
            if accepts.contains(answer) { return answer }
        }
        return nil
    }

    var verifiedSteps = 0
    for step in LiveGuidedStep.steps {
        print("\n--- \(step.title)\n\(step.action)")
        guard ask("Release all keys and lift all fingers, then press Return to START (q + Return quits).", accepts: [""]) != nil else { return false }
        let claims = engine.counterSnapshot().claims
        let drops = context.eventsDropped
        engine.setEcho(true)
        guard engine.beginLiveStep(trigger: step.trigger) else {
            print("Step could not start safely. Check the log for tap or permission failures, and make sure no keys or fingers were held.")
            return false
        }
        let stopped = ask("RECORDING — do the action now. Release all keys and lift all fingers, then press Return to STOP.", accepts: [""]) != nil
        let releases = engine.endLiveStep()
        engine.setEcho(false)
        guard stopped else { return false }

        let claimed = engine.counterSnapshot().claims - claims
        let dropped = context.eventsDropped - drops
        print("Recorded: \(claimed) claim(s), \(dropped) pointer-motion events dropped.")
        let recorded = claimed > 0 && dropped > 0 && releases.contains(step.expectedRelease)
        if !recorded {
            let observed = releases.isEmpty ? "none" : releases.map(\.description).joined(separator: ", ")
            print("INCOMPLETE evidence: expected live drops and release by \(step.expectedRelease); recorded release: \(observed).")
        }
        guard let answer = ask("\(step.question) [y/n/u (unsure)]", accepts: ["y", "n", "u"]) else { return false }
        print("\n\(step.title): user observation = \(answer == "y" ? "yes" : answer == "n" ? "no" : "unsure").")
        if answer == "n" { print("Unexpected pointer or gesture behaviour reported. Ending the guided session."); return false }
        if recorded, answer == "y" { verifiedSteps += 1 }
    }
    let inputNormal = ask("Did the keyboard work normally throughout, with no unexpected pointer lag outside claims? [y/n/u]", accepts: ["y", "n", "u"]) == "y"
    print("\nKeyboard and pointer outside claims confirmed normal: \(inputNormal ? "yes" : "unconfirmed").")
    print("\(verifiedSteps)/\(LiveGuidedStep.steps.count) steps have both recorded evidence and a confirmed observation.")
    return inputNormal && verifiedSteps == LiveGuidedStep.steps.count
}
