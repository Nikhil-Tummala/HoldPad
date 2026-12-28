import Foundation

/// Statistics accumulated while one guided step runs.
public struct StepStats: Sendable, Equatable {
    public var frames = 0
    public var downs = 0
    public var ups = 0
    public var vanishedUps = 0
    public var maxTouching = 0
    /// Largest raw `numTouches` the framework reported (may include hovering contacts).
    public var maxReportedContacts = 0
    public var minX = Float.infinity, maxX = -Float.infinity
    public var minY = Float.infinity, maxY = -Float.infinity
    public var anomalies = 0
    public var decodeFailures = 0
    public var stateHistogram: [Int32: Int] = [:]
    public var extrasMin: [Float] = []
    public var extrasMax: [Float] = []
    /// Identifiers seen touching, to check identity stability.
    public var touchingIdentifiers: Set<Int32> = []

    public init() {}

    public var hasPositions: Bool { minX.isFinite }
    public var xSpan: Float { hasPositions ? maxX - minX : 0 }
    public var ySpan: Float { hasPositions ? maxY - minY : 0 }

    public mutating func ingest(contacts: [Contact], events: [TouchEvent], touchingNow: Int, newAnomalies: Int) {
        frames += 1
        maxReportedContacts = max(maxReportedContacts, contacts.count)
        maxTouching = max(maxTouching, touchingNow)
        anomalies += newAnomalies
        for e in events {
            switch e.kind {
            case .down: downs += 1
            case .up(let r): ups += 1; if r == .vanished { vanishedUps += 1 }
            case .move: break
            }
        }
        for c in contacts {
            stateHistogram[c.stateRaw, default: 0] += 1
            guard c.isTouching else { continue }
            touchingIdentifiers.insert(c.identifier)
            minX = min(minX, c.x); maxX = max(maxX, c.x)
            minY = min(minY, c.y); maxY = max(maxY, c.y)
            if extrasMin.count < c.extras.count {
                extrasMin += Array(repeating: .infinity, count: c.extras.count - extrasMin.count)
                extrasMax += Array(repeating: -.infinity, count: c.extras.count - extrasMax.count)
            }
            for (i, v) in c.extras.enumerated() where v.isFinite {
                extrasMin[i] = min(extrasMin[i], v)
                extrasMax[i] = max(extrasMax[i], v)
            }
        }
    }
}

public struct CheckResult: Sendable, Equatable {
    public var name: String
    /// nil = informational only (no pass/fail criterion).
    public var passed: Bool?
    public var detail: String
    public init(name: String, passed: Bool?, detail: String) { self.name = name; self.passed = passed; self.detail = detail }
}

public struct GuidedStep: Sendable {
    public var id: String
    public var title: String
    public var instruction: String
    public var evaluate: @Sendable (StepStats) -> [CheckResult]
}

public enum GuidedScript {
    static func f(_ v: Float) -> String { v.isFinite ? String(format: "%.3f", v) : "—" }
    static func check(_ name: String, _ ok: Bool, _ detail: String) -> CheckResult { CheckResult(name: name, passed: ok, detail: detail) }
    static func info(_ name: String, _ detail: String) -> CheckResult { CheckResult(name: name, passed: nil, detail: detail) }

    static func boundsCheck(_ s: StepStats) -> CheckResult {
        guard s.hasPositions else { return check("coordinates within [0,1]", false, "no touching positions recorded") }
        let ok = s.minX >= -0.02 && s.maxX <= 1.02 && s.minY >= -0.02 && s.maxY <= 1.02
        return check("coordinates within [0,1] (±0.02)", ok, "x \(f(s.minX))…\(f(s.maxX)), y \(f(s.minY))…\(f(s.maxY))")
    }

    static func noAnomalies(_ s: StepStats) -> CheckResult {
        check("no decode failures / tracker anomalies", s.anomalies == 0 && s.decodeFailures == 0,
              "anomalies=\(s.anomalies) decodeFailures=\(s.decodeFailures)")
    }

    static func singleFinger(_ s: StepStats) -> CheckResult {
        check("exactly one finger at a time", s.maxTouching == 1, "max touching = \(s.maxTouching) (max reported contacts incl. hover = \(s.maxReportedContacts))")
    }

    static func multi(_ k: Int) -> @Sendable (StepStats) -> [CheckResult] {
        { s in [
            check("max simultaneous fingers == \(k)", s.maxTouching == k, "max touching = \(s.maxTouching) (max reported contacts incl. hover = \(s.maxReportedContacts))"),
            check("at least \(k) touch-downs", s.downs >= k, "downs=\(s.downs) ups=\(s.ups)"),
            noAnomalies(s),
            boundsCheck(s),
        ] }
    }

    public static func steps() -> [GuidedStep] {
        [
            GuidedStep(id: "baseline", title: "Baseline, hands off",
                       instruction: "Keep ALL fingers off the trackpad. Wait ~3 seconds, then press Return.",
                       evaluate: { s in [check("no fingers reported", s.maxTouching == 0 && s.downs == 0,
                                               "max touching = \(s.maxTouching), downs = \(s.downs); frames seen = \(s.frames)"),
                                         noAnomalies(s)] }),
            GuidedStep(id: "center-wander", title: "One finger, wander around the middle",
                       instruction: "Touch ONE finger down, move it slowly around the middle of the pad for ~5 s, lift it, then press Return.",
                       evaluate: { s in [singleFinger(s), check("movement observed", s.xSpan > 0.15 || s.ySpan > 0.15, "x span \(f(s.xSpan)), y span \(f(s.ySpan))"),
                                         check("one touch-down and one touch-up", s.downs >= 1 && s.downs == s.ups, "downs=\(s.downs) ups=\(s.ups)"),
                                         boundsCheck(s), noAnomalies(s)] }),
            GuidedStep(id: "edge-left", title: "One finger along the LEFT edge",
                       instruction: "Put one finger on the far LEFT edge of the pad and slide it slowly from the bottom to the top and back, then lift and press Return.",
                       evaluate: { s in [singleFinger(s), check("hugs left edge (max x < 0.20)", s.hasPositions && s.maxX < 0.20, "x \(f(s.minX))…\(f(s.maxX))"),
                                         check("covers most of the height (y span ≥ 0.6)", s.ySpan >= 0.6, "y \(f(s.minY))…\(f(s.maxY))"),
                                         boundsCheck(s), noAnomalies(s)] }),
            GuidedStep(id: "edge-right", title: "One finger along the RIGHT edge",
                       instruction: "Same on the far RIGHT edge: slide bottom to top and back, lift, press Return.",
                       evaluate: { s in [singleFinger(s), check("hugs right edge (min x > 0.80)", s.hasPositions && s.minX > 0.80, "x \(f(s.minX))…\(f(s.maxX))"),
                                         check("covers most of the height (y span ≥ 0.6)", s.ySpan >= 0.6, "y \(f(s.minY))…\(f(s.maxY))"),
                                         boundsCheck(s), noAnomalies(s)] }),
            GuidedStep(id: "edge-top", title: "One finger along the TOP edge",
                       instruction: "Put one finger on the edge FARTHEST FROM YOU (nearest the screen) and slide it left to right and back, lift, press Return.",
                       evaluate: { s in [singleFinger(s), check("hugs one horizontal extreme (y < 0.20 or y > 0.80)", s.hasPositions && (s.maxY < 0.20 || s.minY > 0.80), "y \(f(s.minY))…\(f(s.maxY))"),
                                         check("covers most of the width (x span ≥ 0.6)", s.xSpan >= 0.6, "x \(f(s.minX))…\(f(s.maxX))"),
                                         boundsCheck(s), noAnomalies(s)] }),
            GuidedStep(id: "edge-bottom", title: "One finger along the BOTTOM edge",
                       instruction: "Put one finger on the edge NEAREST YOU and slide it left to right and back, lift, press Return.",
                       evaluate: { s in [singleFinger(s), check("hugs one horizontal extreme (y < 0.20 or y > 0.80)", s.hasPositions && (s.maxY < 0.20 || s.minY > 0.80), "y \(f(s.minY))…\(f(s.maxY))"),
                                         check("covers most of the width (x span ≥ 0.6)", s.xSpan >= 0.6, "x \(f(s.minX))…\(f(s.maxX))"),
                                         boundsCheck(s), noAnomalies(s)] }),
            GuidedStep(id: "center-horizontal", title: "One finger across the center, left↔right",
                       instruction: "Slide one finger horizontally through the CENTER of the pad, back and forth a few times, lift, press Return.",
                       evaluate: { s in [singleFinger(s), check("covers most of the width (x span ≥ 0.6)", s.xSpan >= 0.6, "x \(f(s.minX))…\(f(s.maxX))"),
                                         check("stays mid-height (0.2 < y < 0.8)", s.hasPositions && s.minY > 0.2 && s.maxY < 0.8, "y \(f(s.minY))…\(f(s.maxY))"),
                                         boundsCheck(s), noAnomalies(s)] }),
            GuidedStep(id: "center-vertical", title: "One finger across the center, up↕down",
                       instruction: "Slide one finger vertically through the CENTER of the pad, back and forth, lift, press Return.",
                       evaluate: { s in [singleFinger(s), check("covers most of the height (y span ≥ 0.6)", s.ySpan >= 0.6, "y \(f(s.minY))…\(f(s.maxY))"),
                                         check("stays mid-width (0.2 < x < 0.8)", s.hasPositions && s.minX > 0.2 && s.maxX < 0.8, "x \(f(s.minX))…\(f(s.maxX))"),
                                         boundsCheck(s), noAnomalies(s)] }),
            GuidedStep(id: "two-fingers", title: "Two fingers",
                       instruction: "Rest TWO fingers on the pad and hold still for ~2 s (a tiny movement is fine; do NOT swipe), lift, press Return. Repeat touch/lift 3 times before pressing Return.",
                       evaluate: multi(2)),
            GuidedStep(id: "three-fingers", title: "Three fingers",
                       instruction: "Rest THREE fingers and hold still ~2 s (no swipe — a swipe would trigger a macOS gesture), lift. Repeat 3 times, then press Return.",
                       evaluate: multi(3)),
            GuidedStep(id: "four-fingers", title: "Four fingers",
                       instruction: "Rest FOUR fingers and hold still ~2 s (no swipe/pinch), lift. Repeat 3 times, then press Return.",
                       evaluate: multi(4)),
            GuidedStep(id: "five-fingers", title: "Five fingers",
                       instruction: "Rest FIVE fingers (whole hand, lightly) ~2 s without pinching or spreading, lift. Repeat 3 times, then press Return.",
                       evaluate: multi(5)),
            GuidedStep(id: "tap-cycles", title: "20 quick one-finger touch-and-release cycles",
                       instruction: "With ONE finger, touch and lift 20 times in different places (a light tap each time; ~1 per second). Count them; press Return when done.",
                       evaluate: { s in [singleFinger(s), info("touch-downs counted by the tool", "downs=\(s.downs) (the runner compares this with the count you enter)"),
                                         check("every down has an up", s.downs == s.ups, "downs=\(s.downs) ups=\(s.ups) (vanished-without-state-change: \(s.vanishedUps))"),
                                         noAnomalies(s)] }),
            GuidedStep(id: "pressure-probe", title: "Pressure probe (information only)",
                       instruction: "Rest ONE finger LIGHTLY for 2 s, then press progressively HARDER for 3 s WITHOUT clicking the pad down, then lift. Press Return.",
                       evaluate: { s in
                           var out = [singleFinger(s)]
                           for i in 0..<s.extrasMin.count where s.extrasMin[i].isFinite {
                               let range = s.extrasMax[i] - s.extrasMin[i]
                               out.append(info("field @offset \(TouchLayout.extrasStart + 4 * i)", "min \(f(s.extrasMin[i])) max \(f(s.extrasMax[i])) range \(f(range))"))
                           }
                           return out
                       }),
        ]
    }

    /// Checks that need results from several steps.
    public static func crossChecks(_ results: [String: StepStats]) -> [CheckResult] {
        var out: [CheckResult] = []
        if let top = results["edge-top"], let bottom = results["edge-bottom"], top.hasPositions, bottom.hasPositions {
            let topHigh = top.minY > 0.5, bottomHigh = bottom.minY > 0.5
            out.append(check("top and bottom edges are opposite y extremes", topHigh != bottomHigh,
                             "top edge y \(f(top.minY))…\(f(top.maxY)); bottom edge y \(f(bottom.minY))…\(f(bottom.maxY))"))
            out.append(info("orientation", topHigh ? "y ≈ 1 is the edge farthest from the user" : "y ≈ 0 is the edge farthest from the user"))
        }
        if let l = results["edge-left"], let r = results["edge-right"], l.hasPositions, r.hasPositions {
            out.append(check("left/right edges are opposite x extremes", l.maxX < r.minX, "left x ≤ \(f(l.maxX)); right x ≥ \(f(r.minX))"))
        }
        return out
    }
}
