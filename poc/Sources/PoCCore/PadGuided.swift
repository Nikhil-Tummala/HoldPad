import Foundation

public struct Crossing: Sendable, Equatable { public var from: Zone; public var to: Zone
    public init(from: Zone, to: Zone) { self.from = from; self.to = to } }

/// Statistics for one guided 4B step. Fed by the engine queue only.
public struct PadStepStats: Sendable, Equatable {
    public var activations = 0
    public var deactivations = 0
    public var fingersAlreadyDown: [Int] = []
    public var eligibleDowns = 0
    public var ineligibleDowns = 0
    public var eligibleDownZones: [Zone] = []
    public var crossings: [Crossing] = []
    public var candidateStarts: [Zone] = []
    public var candidateEnds: [CandidateEndReason] = []
    public var touchUps = 0
    public var lastUpEndZone: Zone?
    public var lastUpStartZone: Zone?
    public var maxTouching = 0
    public var modifierKeyDowns: [ModifierKey: Int] = [:]
    public var modifierEvents = 0
    /// Events whose device-dependent bits disagreed with the generic masks (bits not delivered / stale).
    public var deviceBitInconsistencies = 0
    /// Events where device-bit decoding and key-code tracking produced different states.
    public var sourceDisagreements = 0
    public var tapDisabledEvents = 0
    /// Safety invariants observed over the whole step.
    public var armedNow = false
    public var claimsWhileDisarmed = 0
    /// A claim that started after a second finger had disqualified the touch, before all fingers lifted.
    public var resurrectedClaims = 0
    private var disqualified = false

    public init(startingArmed: Bool = false) { armedNow = startingArmed }

    public mutating func ingest(_ e: PadEvent, touching: Int) {
        maxTouching = max(maxTouching, touching)
        switch e {
        case .activated(let n): activations += 1; fingersAlreadyDown.append(n); armedNow = true
        case .deactivated: deactivations += 1; armedNow = false
        case .touchDown(_, let z, let eligible):
            if eligible { eligibleDowns += 1; eligibleDownZones.append(z) } else { ineligibleDowns += 1 }
        case .zoneCrossed(_, let f, let t, _): crossings.append(Crossing(from: f, to: t))
        case .touchUp(_, let s, let end, _): touchUps += 1; lastUpStartZone = s; lastUpEndZone = end
        case .candidateStarted(let c):
            candidateStarts.append(c.zone)
            if !armedNow { claimsWhileDisarmed += 1 }
            if disqualified { resurrectedClaims += 1 }
        case .candidateEnded(_, let r):
            candidateEnds.append(r)
            if r == .secondFinger { disqualified = true }
        }
        if touching == 0 { disqualified = false }
    }

    public mutating func ingestModifier(old: ModifierState, new: ModifierState, consistent: Bool, sourcesAgree: Bool) {
        modifierEvents += 1
        for k in new.down.subtracting(old.down) { modifierKeyDowns[k, default: 0] += 1 }
        if !consistent { deviceBitInconsistencies += 1 }
        if !sourcesAgree { sourceDisagreements += 1 }
    }
}

public struct PadGuidedStep: Sendable {
    public var id: String
    public var title: String
    public var instruction: String
    /// If true the runner asks "Did everything behave normally? (y/n)" and records the human answer.
    public var asksHumanConfirmation: Bool
    /// If non-nil the runner asks for a count (e.g. number of presses) and passes it to `evaluate`.
    public var asksCount: String?
    public var evaluate: @Sendable (PadStepStats, Int?) -> [CheckResult]
}

public enum PadGuidedScript {
    static func check(_ n: String, _ ok: Bool, _ d: String) -> CheckResult { CheckResult(name: n, passed: ok, detail: d) }
    static func info(_ n: String, _ d: String) -> CheckResult { CheckResult(name: n, passed: nil, detail: d) }
    static func quality(_ s: PadStepStats) -> [CheckResult] {
        [check("device-dependent modifier bits delivered and consistent", s.deviceBitInconsistencies == 0, "inconsistent events: \(s.deviceBitInconsistencies) of \(s.modifierEvents)"),
         check("device-bit decoding agrees with key-code tracking", s.sourceDisagreements == 0, "disagreements: \(s.sourceDisagreements) of \(s.modifierEvents)")]
    }

    public static func steps(includeBottom: Bool) -> [PadGuidedStep] {
        var steps: [PadGuidedStep] = [
            PadGuidedStep(id: "right-cmd", title: "Right Command activates",
                          instruction: "Do NOT touch the pad. Press and release RIGHT ⌘ three times (about 1 s apart).",
                          asksHumanConfirmation: false, asksCount: nil,
                          evaluate: { s, _ in [check("3 activations and 3 deactivations", s.activations == 3 && s.deactivations == 3, "activations=\(s.activations) deactivations=\(s.deactivations)"),
                                               check("right ⌘ seen 3 times, left ⌘ never", s.modifierKeyDowns[.rightCommand] == 3 && s.modifierKeyDowns[.leftCommand] == nil, "keyDowns=\(describe(s.modifierKeyDowns))")] + quality(s) }),
            PadGuidedStep(id: "left-cmd", title: "Left Command does NOT activate",
                          instruction: "Do NOT touch the pad. Press and release LEFT ⌘ three times.",
                          asksHumanConfirmation: false, asksCount: nil,
                          evaluate: { s, _ in [check("0 activations", s.activations == 0, "activations=\(s.activations)"),
                                               check("left ⌘ seen 3 times, right ⌘ never", s.modifierKeyDowns[.leftCommand] == 3 && s.modifierKeyDowns[.rightCommand] == nil, "keyDowns=\(describe(s.modifierKeyDowns))")] + quality(s) }),
            PadGuidedStep(id: "other-modifiers", title: "Left/right distinction for the other modifiers",
                          instruction: "Press and release each once, in any order: LEFT ⌥, RIGHT ⌥, LEFT ⌃, LEFT ⇧, RIGHT ⇧. (MacBook keyboards have NO right ⌃: skip it; if you have an external keyboard with one, press it too.) Then press fn once (informational).",
                          asksHumanConfirmation: false, asksCount: nil,
                          evaluate: { s, _ in
                              let required: [ModifierKey] = [.leftOption, .rightOption, .leftControl, .leftShift, .rightShift]
                              return [check("the 5 keys present on a MacBook are distinguished (each seen once)", required.allSatisfy { s.modifierKeyDowns[$0] == 1 }, "keyDowns=\(describe(s.modifierKeyDowns))"),
                                      check("none of them activated the pad", s.activations == 0, "activations=\(s.activations)"),
                                      info("right ⌃", s.modifierKeyDowns[.rightControl].map { "seen ×\($0)" } ?? "not pressed — absent on MacBook keyboards; decoder covered by unit tests ONLY (not hardware-verified)"),
                                      info("fn", s.modifierKeyDowns[.fn].map { "seen ×\($0)" } ?? "not seen (fn/Globe may not generate modifier events on this keyboard)")] + quality(s) }),
            PadGuidedStep(id: "rapid-toggle", title: "Rapid activation / deactivation",
                          instruction: "Do NOT touch the pad. Tap RIGHT ⌘ as fast as you comfortably can, about 20 times. COUNT them.",
                          asksHumanConfirmation: false, asksCount: "How many right-⌘ presses did you make?",
                          evaluate: { s, n in
                              var out = [check("activations == deactivations", s.activations == s.deactivations, "activations=\(s.activations) deactivations=\(s.deactivations)")]
                              if let n { out.append(check("tool count matches your count (±1)", abs(s.activations - n) <= 1, "you: \(n), tool: \(s.activations)")) }
                              return out + quality(s) }),
            PadGuidedStep(id: "release-during-move", title: "Modifier released during finger movement",
                          instruction: "HOLD right ⌘. Touch ONE finger on the LEFT edge (mid-height) and start sliding up. While still sliding, RELEASE ⌘ (keep the finger moving for another second), then lift. Do nothing else on the pad.",
                          asksHumanConfirmation: false, asksCount: nil,
                          evaluate: { s, _ in [check("a claim started on the left edge", s.candidateStarts.contains(.left), "candidateStarts=\(s.candidateStarts.map(\.rawValue))"),
                                               check("the FIRST claim ended because the modifier was released (not by lifting)", s.candidateEnds.first == .modifierReleased, "candidateEnds=\(s.candidateEnds)"),
                                               check("1 activation, 1 deactivation", s.activations == 1 && s.deactivations == 1, "a=\(s.activations) d=\(s.deactivations)"),
                                               check("no claim started while the pad was disarmed (incl. touches after the release)", s.claimsWhileDisarmed == 0, "claimsWhileDisarmed=\(s.claimsWhileDisarmed)")] }),
            PadGuidedStep(id: "finger-before-activation", title: "Finger already on the pad before activation",
                          instruction: "(1) Put ONE finger in the CENTER and leave it. (2) Press and HOLD right ⌘ for 2 s. (3) Release ⌘. (4) Lift the finger. (5) Press and hold right ⌘ again. (6) Touch the CENTER with one finger for 1 s, lift. (7) Release ⌘.",
                          asksHumanConfirmation: false, asksCount: nil,
                          evaluate: { s, _ in [check("first activation saw 1 finger already down; second saw 0", s.fingersAlreadyDown == [1, 0], "fingersAlreadyDown=\(s.fingersAlreadyDown)"),
                                               check("only the finger that touched down AFTER activation became eligible", s.eligibleDowns == 1, "eligible downs while armed=\(s.eligibleDowns)"),
                                               check("exactly one claim (that later finger, centre); the pre-existing finger never claimed", s.candidateStarts == [.center], "candidateStarts=\(s.candidateStarts.map(\.rawValue))")] }),
            PadGuidedStep(id: "zones", title: "Zone detection",
                          instruction: """
                          HOLD right ⌘. One finger at a time (lift between), touch the MIDDLE of each target (stay away from corners):
                                +--------------------------------+  <- edge FARTHEST from you
                                |   TOP   (upper 15 %)           |
                                |--------------------------------|
                                | L |                        | R |   L/R = outer 12 % each side
                                | E |         CENTER         | I |
                                | F |                        | G |
                                | T |                        | H |
                                +--------------------------------+  <- edge NEAREST you
                              Order: LEFT edge (mid-height), RIGHT edge (mid-height), TOP edge (mid-width), CENTER. Release ⌘.
                          """,
                          asksHumanConfirmation: false, asksCount: nil,
                          evaluate: { s, _ in
                              let target: Set<Zone> = [.left, .right, .top, .center]
                              let missing = target.subtracting(Set(s.eligibleDownZones))
                              return [check("all four target zones were touched while armed", missing.isEmpty, "touched (in order): \(s.eligibleDownZones.map(\.rawValue)); missing: \(missing.map(\.rawValue).sorted())"),
                                      check("every single-finger touch produced a claim in its start zone", s.candidateStarts == s.eligibleDownZones, "claims=\(s.candidateStarts.map(\.rawValue))")] }),
            PadGuidedStep(id: "crossing", title: "Touch crossing zone boundaries",
                          instruction: "HOLD right ⌘. Start in the CENTER, slide to the LEFT edge, back to the CENTER, then to the RIGHT edge and LIFT THERE (don't return to the centre). Release ⌘. Do one touch only.",
                          asksHumanConfirmation: false, asksCount: nil,
                          evaluate: { s, _ in [check("the first claim started in the centre", s.candidateStarts.first == .center, "candidateStarts=\(s.candidateStarts.map(\.rawValue))"),
                                               check("boundary crossings seen (≥ 3)", s.crossings.count >= 3, "crossings=\(s.crossings.map { "\($0.from.rawValue)→\($0.to.rawValue)" })"),
                                               check("crossing never created a new claim (one claim per touch)", s.candidateStarts.count == s.eligibleDowns, "claims=\(s.candidateStarts.count) armed touch-downs=\(s.eligibleDowns)"),
                                               info("where the finger lifted", s.lastUpEndZone.map { "end zone = \($0.rawValue) (instruction: right)" } ?? "-")] }),
            PadGuidedStep(id: "multi-finger", title: "Multiple simultaneous fingers",
                          instruction: "HOLD right ⌘. Touch ONE finger on the LEFT edge, add a SECOND finger in the center, then a THIRD; hold ~1 s; lift ALL. Release ⌘. (Rest, do not swipe.)",
                          asksHumanConfirmation: false, asksCount: nil,
                          evaluate: { s, _ in [check("reached 3 fingers", s.maxTouching >= 3, "maxTouching=\(s.maxTouching)"),
                                               check("a claim was ended by the second finger", s.candidateEnds.contains(.secondFinger), "candidateEnds=\(s.candidateEnds)"),
                                               check("no claim came back while fingers remained (stays disqualified)", s.resurrectedClaims == 0, "resurrectedClaims=\(s.resurrectedClaims)"),
                                               check("no claim started while the pad was disarmed", s.claimsWhileDisarmed == 0, "claimsWhileDisarmed=\(s.claimsWhileDisarmed)")] }),
        ]
        if includeBottom {
            steps.insert(PadGuidedStep(id: "zone-bottom", title: "Optional bottom edge",
                                       instruction: "HOLD right ⌘. Touch the BOTTOM edge (nearest you) once, lift, then the CENTER once, lift. Release ⌘.",
                                       asksHumanConfirmation: false, asksCount: nil,
                                       evaluate: { s, _ in [check("bottom then centre", s.eligibleDownZones == [.bottom, .center], "zones=\(s.eligibleDownZones.map(\.rawValue))")] }), at: steps.firstIndex { $0.id == "crossing" }!)
        }
        steps += [
            PadGuidedStep(id: "shortcuts", title: "Normal shortcuts still work",
                          instruction: "Switch to TextEdit (or Notes), type a word, then: ⌘A, ⌘C, ⌘V with the LEFT ⌘ and again with the RIGHT ⌘; ⌘Tab (left ⌘) to another app and back; ⌘Tab with the RIGHT ⌘. Come back to this terminal. The tool only observes modifier changes; it cannot affect these.",
                          asksHumanConfirmation: true, asksCount: nil,
                          evaluate: { s, _ in [check("modifier activity observed", s.modifierEvents > 0, "modifier events=\(s.modifierEvents)"),
                                               info("pad activations during shortcuts", "\(s.activations) (expected: right-⌘ shortcuts do arm the pad; nothing is suppressed in 4B)")] + quality(s) }),
            PadGuidedStep(id: "idle-sanity", title: "No stuck activation",
                          instruction: "Release everything, touch nothing, wait 2 s.",
                          asksHumanConfirmation: false, asksCount: nil,
                          evaluate: { s, _ in [check("no activations while idle", s.activations == 0 && s.deactivations == 0, "a=\(s.activations) d=\(s.deactivations)")] }),
        ]
        return steps
    }

    static func describe(_ d: [ModifierKey: Int]) -> String { d.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key.rawValue)×\($0.value)" }.joined(separator: ",") }
}
