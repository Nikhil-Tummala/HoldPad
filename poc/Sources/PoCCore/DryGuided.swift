import Foundation

/// Everything observed during one guided dry-run step (filled by the engine; evaluated here, purely).
public struct DryStepData: Sendable {
    public var pad = PadStepStats()
    public var safety: [SafetyEvent] = []
    public var emergencies: [EmergencyTrigger] = []
    public var sleeps = 0, wakes = 0
    public var trustRestored = 0
    public var invalidFrames = 0
    public var stallsInjected = 0
    public var probeDrops = 0
    public var probePassReasons: [String: Int] = [:]
    public var probeMaxDropNs: UInt64 = 0
    public var watchdogCancels = 0
    public var armedAtEnd = false
    public var fingersAtEnd = 0
    public var emergencyLatchedAtEnd = false
    public var trustedAtEnd = true
    public var phaseAtEnd: SafetyPhase = .idle
    public init() {}

    public var began: Int { safety.reduce(0) { if case .began = $1 { $0 + 1 } else { $0 } } }
    public func released(_ r: ReleaseReason) -> Bool { safety.contains { if case .released(let x, _) = $0, x == r { true } else { false } } }
    public func releaseCount(_ r: ReleaseReason) -> Int { safety.reduce(0) { if case .released(let x, _) = $1, x == r { $0 + 1 } else { $0 } } }
    /// Any release caused by the permit being denied (modifier released, finger lifted, second finger, stale…).
    public var permitDeniedReleases: Int {
        safety.reduce(0) { if case .released(.permitDenied, _) = $1 { $0 + 1 } else { $0 } }
    }
    public func durations(of r: ReleaseReason) -> [UInt64] { safety.compactMap { if case .released(let x, let d) = $0, x == r { d } else { nil } } }
}

public enum DryStepSetup: Sendable, Equatable {
    case none
    /// Fault injection: stall the engine queue this long (once) shortly after the next claim begins.
    case armStall(ms: Int)
}

public struct DryGuidedStep: Sendable {
    public var id: String
    public var title: String
    public var instruction: String
    public var setup: DryStepSetup
    /// Emergency steps latch the pad; the runner re-enables it after the step so the next step starts clean.
    public var reenableAfter: Bool
    public var evaluate: @Sendable (DryStepData) -> [CheckResult]
}

public enum DryGuidedScript {
    static func check(_ n: String, _ ok: Bool, _ d: String) -> CheckResult { CheckResult(name: n, passed: ok, detail: d) }
    static func info(_ n: String, _ d: String) -> CheckResult { CheckResult(name: n, passed: nil, detail: d) }

    /// Generic checks appended to every step.
    static func common(_ s: DryStepData, expectEmergency: Bool = false) -> [CheckResult] {
        var out = [
            check("nothing left claiming at the end of the step", { if case .claiming = s.phaseAtEnd { return false }; return true }(), "phase=\(s.phaseAtEnd)"),
            check("safety invariants: no claim while disarmed, none after a second finger", s.pad.claimsWhileDisarmed == 0 && s.pad.resurrectedClaims == 0,
                  "claimsWhileDisarmed=\(s.pad.claimsWhileDisarmed) resurrected=\(s.pad.resurrectedClaims)"),
        ]
        if !expectEmergency { out.append(check("no emergency was triggered", s.emergencies.isEmpty, "emergencies=\(s.emergencies)")) }
        return out
    }

    public static func steps() -> [DryGuidedStep] {
        [
            DryGuidedStep(id: "idle", title: "A. Idle", instruction: "Touch nothing and press no keys. Wait ~3 seconds, then press Return.",
                          setup: .none, reenableAfter: false,
                          evaluate: { s in [check("no claim, trust verified, pad not armed", s.began == 0 && s.trustedAtEnd && !s.armedAtEnd, "began=\(s.began) trusted=\(s.trustedAtEnd) armed=\(s.armedAtEnd)")] + common(s) }),
            DryGuidedStep(id: "basic-claim", title: "B. A basic claim",
                          instruction: "HOLD right ⌘. After ~1 s touch the LEFT edge (mid-height) with ONE finger and slide up/down for ~2 s. LIFT the finger. Then release ⌘. (Stay UNDER 4 seconds of touching: at 5 s the cap would end the claim by itself — that is tested separately in step D.)",
                          setup: .none, reenableAfter: false,
                          evaluate: { s in [check("exactly one claim began and was released", s.began == 1 && s.permitDeniedReleases == 1, "began=\(s.began) permitDeniedReleases=\(s.permitDeniedReleases)"),
                                            check("the tap probe dropped, then passed again", s.probeDrops >= 1 && (s.probePassReasons["passNoClaim"] ?? 0) >= 1, "drops=\(s.probeDrops) pass=\(s.probePassReasons)"),
                                            check("pad ended disarmed", !s.armedAtEnd, "armed=\(s.armedAtEnd)")] + common(s) }),
            DryGuidedStep(id: "release-key", title: "C1. Release the key mid-claim",
                          instruction: "HOLD right ⌘, touch the left edge with one finger and keep sliding. Within ~2 seconds of touching, RELEASE ⌘ (keep the finger moving ~1 s more). Then lift. (Under 4 s from touch to key release, or the 5 s cap ends the claim first.)",
                          setup: .none, reenableAfter: false,
                          evaluate: { s in [check("a claim began and ended because ⌘ was released", s.began == 1 && s.pad.candidateEnds.first == .modifierReleased && s.released(.permitDenied(.notArmed)), "began=\(s.began) candidateEnds=\(s.pad.candidateEnds)")] + common(s) }),
            DryGuidedStep(id: "second-finger", title: "C2. Second finger",
                          instruction: "HOLD right ⌘, touch the left edge with ONE finger (claim), then ADD A SECOND finger anywhere. Lift both, release ⌘.",
                          setup: .none, reenableAfter: false,
                          evaluate: { s in [check("the second finger ended the claim", s.began >= 1 && s.pad.candidateEnds.contains(.secondFinger), "began=\(s.began) candidateEnds=\(s.pad.candidateEnds)"),
                                            check("no claim came back while the fingers stayed down", s.pad.resurrectedClaims == 0, "resurrected=\(s.pad.resurrectedClaims)")] + common(s) }),
            DryGuidedStep(id: "touch-before-key", title: "C3. Touch first, key second",
                          instruction: "Put ONE finger on the pad (anywhere) and leave it. THEN press and hold right ⌘ for ~2 s. Lift the finger, release ⌘.",
                          setup: .none, reenableAfter: false,
                          evaluate: { s in [check("no claim (a finger that was down before the key never qualifies)", s.began == 0 && s.pad.eligibleDowns == 0 && s.pad.ineligibleDowns >= 1, "began=\(s.began) eligibleDowns=\(s.pad.eligibleDowns) ineligibleDowns=\(s.pad.ineligibleDowns)")] + common(s) }),
            DryGuidedStep(id: "natural-speed", title: "C4. Natural speed",
                          instruction: "THREE times: press right ⌘ and touch the left edge as soon as feels natural (not deliberately slow), slide ~1 s, lift, release ⌘.",
                          setup: .none, reenableAfter: false,
                          evaluate: { s in [check("at least 2 of the 3 natural-speed attempts produced a claim", s.began >= 2, "claims=\(s.began)"),
                                            info("claims", "\(s.began) of 3 — if fewer than 3, the 50 ms activation guard may be too strict for you; tell me")] + common(s) }),
            DryGuidedStep(id: "hard-cap", title: "D. The 5-second cap",
                          instruction: """
                          HOLD right ⌘. Touch ONE finger on the pad and keep it STILL for 7 seconds (count slowly).
                          While the finger is STILL DOWN: release ⌘ and press it again (once).
                          Then LIFT the finger, wait 1 second, touch again for ~1 s, lift. Release ⌘.
                          """,
                          setup: .none, reenableAfter: false,
                          evaluate: { s in
                              let cap = s.durations(of: .hardCap)
                              let capSeconds = cap.first.map { Double($0) / 1e9 }
                              return [check("the first claim was released by the 5 s cap", s.releaseCount(.hardCap) == 1 && (capSeconds.map { $0 >= 5.0 && $0 < 5.1 } ?? false),
                                            "hardCap releases=\(s.releaseCount(.hardCap)) at \(capSeconds.map { String(format: "%.3f s", $0) } ?? "—")"),
                                      check("the tap probe passed because of the cap", (s.probePassReasons["passHardExpired"] ?? 0) >= 1, "pass reasons=\(s.probePassReasons)"),
                                      check("no drop episode lasted longer than the cap (+50 ms)", s.probeMaxDropNs <= 5_050_000_000, String(format: "longest %.3f s", Double(s.probeMaxDropNs) / 1e9)),
                                      check("only ONE more claim, and only after the finger lifted (⌘ toggling did not re-claim)", s.began == 2, "claims=\(s.began) (expected 2)")] + common(s) }),
            DryGuidedStep(id: "emergency-escape", title: "E1. Emergency: Esc ×3 during a claim",
                          instruction: "HOLD right ⌘ and touch the left edge with one finger (a claim starts). With your OTHER hand press Esc three times QUICKLY (don't hold it). Then lift and release everything.",
                          setup: .none, reenableAfter: true,
                          evaluate: { s in [check("Esc ×3 was detected", s.emergencies == [.escapeTriple], "emergencies=\(s.emergencies)"),
                                            check("the claim was released by the emergency and the latch was set", s.released(.emergency) && s.emergencyLatchedAtEnd, "released(emergency)=\(s.released(.emergency)) latched=\(s.emergencyLatchedAtEnd)")] + common(s, expectEmergency: true) }),
            DryGuidedStep(id: "emergency-chord", title: "E2. Emergency: ⌃⌥⌘ + Esc",
                          instruction: "HOLD Control, Option and Command together, press Esc ONCE, release all. (macOS may open its own Force Quit window for this chord: just close it.)",
                          setup: .none, reenableAfter: true,
                          evaluate: { s in [check("the chord was detected", s.emergencies == [.modifierChord], "emergencies=\(s.emergencies)"),
                                            check("the latch was set", s.emergencyLatchedAtEnd, "latched=\(s.emergencyLatchedAtEnd)")] + common(s, expectEmergency: true) }),
            DryGuidedStep(id: "emergency-none", title: "E3. No false triggers",
                          instruction: """
                          Do these in order. NEVER press Esc three times in a row without another key in between, and never three within 1.5 s.
                          (1) HOLD the Esc key down for 3 seconds, release.   (2) Press the letter a.   (3) Press Esc, Esc (only two), then the letter b.
                          (4) Press Esc, wait 2 seconds, Esc, wait 2 seconds, Esc (slow).   (5) Press the letter c.
                          """,
                          setup: .none, reenableAfter: false,
                          evaluate: { s in [check("none of those triggered an emergency", s.emergencies.isEmpty && !s.emergencyLatchedAtEnd, "emergencies=\(s.emergencies) latched=\(s.emergencyLatchedAtEnd)")] + common(s) }),
            DryGuidedStep(id: "sleep-wake", title: "F. Sleep and wake",
                          instruction: """
                          Choose  ▸ Sleep  from the Apple menu (the tool clears any emergency latch between steps). Wait ~10 s, wake the Mac and make sure this terminal window is in front.
                          Then HOLD right ⌘, touch the left edge for ~1 s, lift, release ⌘. Then press Return.
                          """,
                          setup: .none, reenableAfter: false,
                          evaluate: { s in [check("sleep and wake were both seen", s.sleeps == 1 && s.wakes == 1, "sleeps=\(s.sleeps) wakes=\(s.wakes)"),
                                            check("modifier trust was re-established after wake", s.trustRestored >= 1 && s.trustedAtEnd, "restored=\(s.trustRestored) trusted=\(s.trustedAtEnd)"),
                                            check("a claim works again after wake", s.began >= 1, "claims=\(s.began)")] + common(s) }),
            DryGuidedStep(id: "engine-stall", title: "H. Engine stall (fault injection)",
                          instruction: "HOLD right ⌘, touch the left edge with ONE finger and KEEP IT DOWN for 4 seconds (the tool will freeze its own engine for 0.7 s ~0.3 s after the claim starts). Then lift and release ⌘.",
                          setup: .armStall(ms: 700), reenableAfter: false,
                          evaluate: { s in [check("the stall was injected", s.stallsInjected >= 1, "stalls=\(s.stallsInjected)"),
                                            check("the claim lapsed on its own (soft deadline) while the engine was frozen", (s.probePassReasons["passSoftExpired"] ?? 0) >= 1, "pass reasons=\(s.probePassReasons)"),
                                            check("the watchdog revoked the claim", s.watchdogCancels >= 1, "watchdogCancels=\(s.watchdogCancels)"),
                                            check("the engine recorded the lapse (revoked externally or a stale-data release) and did NOT restart it for the same finger",
                                                  (s.released(.revokedExternally) || s.released(.permitDenied(.modifierStale)) || s.released(.permitDenied(.inputStale))) && s.began == 1,
                                                  "revokedExternally=\(s.released(.revokedExternally)) modifierStale=\(s.released(.permitDenied(.modifierStale))) inputStale=\(s.released(.permitDenied(.inputStale))) claims=\(s.began) (expected 1)")] + common(s) }),
        ]
    }
}
