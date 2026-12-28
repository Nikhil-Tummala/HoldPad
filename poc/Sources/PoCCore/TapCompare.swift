import Foundation

// Phase 4C-1 diagnostic `tap-compare` (S0 attempts 2/3/5 showed one tapDisabledByUserInput notification reaching a DISABLED active tap's
// callback). This is a controlled comparison with LISTEN-ONLY taps (they cannot drop, change or delay input) and a pass-through-only
// callback context. It changes ONE thing at a time to see which step of the S0 sequence the notification follows. Pure logic here; the real
// listen-only tap lives in the executable. Nothing here can be used for a decision in the app: it is evidence-gathering only.

/// Steps executed ON THE WORKER THREAD, in order, before its run loop starts servicing sources.
public enum CompareStep: Sendable, Equatable {
    case create, disable, enable, addSource
    case waitMs(Int)
}
/// Steps executed from the controller thread AFTER the worker's run loop is running (the tap is being serviced).
public enum CompareLaterStep: Sendable, Equatable {
    case waitMs(Int), disable, enable
}

public struct CompareVariant: Sendable, Equatable {
    public let id: String
    public let title: String
    public let setup: [CompareStep]
    public let later: [CompareLaterStep]
    /// Final quiet period after the last later-step, with the tap left as it is.
    public let holdMs: Int
    public var plannedDurationMs: Int {
        setup.reduce(0) { if case .waitMs(let m) = $1 { $0 + m } else { $0 } } + later.reduce(0) { if case .waitMs(let m) = $1 { $0 + m } else { $0 } } + holdMs
    }
}

public enum TapCompare {
    /// Fixed in advance (see docs/PHASE4C_TAPCOMPARE.md). Order of execution = array order.
    public static let variants: [CompareVariant] = [
        CompareVariant(id: "V0", title: "control: create, serve, never disable", setup: [.create, .addSource], later: [], holdMs: 3000),
        CompareVariant(id: "V1", title: "S0 order: create, DISABLE, then add the source", setup: [.create, .disable, .addSource], later: [], holdMs: 3000),
        CompareVariant(id: "V1b", title: "create, add the source, DISABLE before the run loop services it", setup: [.create, .addSource, .disable], later: [], holdMs: 3000),
        CompareVariant(id: "V2", title: "create, serve, THEN disable while the run loop is already servicing", setup: [.create, .addSource], later: [.waitMs(500), .disable], holdMs: 3000),
        CompareVariant(id: "V3", title: "creation window only: create, 30 ms with no source, add the source, never disable", setup: [.create, .waitMs(30), .addSource], later: [], holdMs: 3000),
        CompareVariant(id: "V4", title: "repeatability: serve, disable, enable, disable (all while servicing)", setup: [.create, .addSource], later: [.waitMs(500), .disable, .waitMs(500), .enable, .waitMs(500), .disable], holdMs: 2000),
    ]
}

/// Stamps (CLOCK_UPTIME_RAW ns) recorded by the driver around its OWN calls. 0 = not recorded.
public struct CompareStamps: Sendable, Equatable {
    public var createdAtNs: UInt64 = 0
    public var sourceAddedAtNs: UInt64 = 0
    public var runLoopEnteredAtNs: UInt64 = 0
    public var enabledAtCreation = false
    public var disableCallsNs: [UInt64] = []
    public var enableCallsNs: [UInt64] = []
    /// Enable/disable calls (made by the driver on its own thread during setup) after which the tap was NOT in the expected state.
    public var failedTransitions: [String] = []
    public init() {}
}

public protocol CompareTapDriving: AnyObject {
    var context: TapContextHandle { get }
    /// Starts the worker, which performs the variant's setup steps on its thread; true once the run loop is about to run.
    func start() -> Bool
    /// Enable/disable from the controller thread. Returns true only if the tap is afterwards in the REQUESTED state.
    func perform(_ step: CompareLaterStep) -> Bool
    func tapIsEnabled() -> Bool
    func stopTap() -> StopResult
    var stamps: CompareStamps { get }
}

public struct VariantResult: Sendable {
    public var id: String
    public var started = false
    public var refused: String?
    public var interrupted = false
    public var stamps = CompareStamps()
    public var eventsSeen: UInt64 = 0
    public var pseudoEvents: [(type: UInt32, atNs: UInt64)] = []
    public var pseudoCount: UInt32 = 0
    public var enabledAtEnd = false
    public var stopResult: StopResult?
    /// Transitions (controller thread) that did not reach the requested state, and "run loop never entered" if the runner gave up waiting.
    public var transitionFailures: [String] = []
    public init(id: String) { self.id = id }

    /// The user-input notification (the one seen in S0). Timeouts are a DIFFERENT phenomenon and never count here.
    public var userInputCount: Int { pseudoEvents.filter { $0.type == TapContextHandle.disabledByUserInputType }.count }
    public var timeoutCount: Int { pseudoEvents.filter { $0.type == TapContextHandle.disabledByTimeoutType }.count }
    public var userInputPositive: Bool { userInputCount > 0 }
    public var timeoutPositive: Bool { timeoutCount > 0 }
    public var firstUserInputAtNs: UInt64? { pseudoEvents.first { $0.type == TapContextHandle.disabledByUserInputType }?.atNs }
    public var nonPseudoEvents: UInt64 { eventsSeen > UInt64(pseudoCount) ? eventsSeen - UInt64(pseudoCount) : 0 }
    public var problems: [String] { TapCompare.problems(forVariant: id, stamps: stamps) + transitionFailures }
    public var incompleteReasons: [String] {
        var out: [String] = []
        if !started { out.append("not started") }
        if let r = refused { out.append(r) }
        if interrupted { out.append("interrupted") }
        if started, stopResult != .clean { out.append("teardown \(stopResult.map { "\($0)" } ?? "missing")") }
        if started { out += problems }
        return out
    }
    public var completed: Bool { incompleteReasons.isEmpty }
}

extension TapCompare {
    /// Does the recorded sequence match the variant's definition? Anything else means the variant did not test what it claims to.
    /// In particular V2/V4 are only "serviced-disable" experiments if the run loop was entered BEFORE every disable/enable call, and
    /// V1/V1b only "early-disable" experiments if the disable preceded the run-loop entry.
    public static func problems(forVariant id: String, stamps s: CompareStamps) -> [String] {
        var p: [String] = []
        let ms: UInt64 = 1_000_000
        if s.createdAtNs == 0 { p.append("tap creation was not stamped") }
        if s.sourceAddedAtNs == 0 { p.append("source attach was not stamped") }
        if s.runLoopEnteredAtNs == 0 { p.append("the run loop was never confirmed entered") }
        p += s.failedTransitions.map { "transition failed: \($0)" }
        let e = s.runLoopEnteredAtNs
        switch id {
        case "V0": if !s.disableCallsNs.isEmpty || !s.enableCallsNs.isEmpty { p.append("V0 must never disable or enable") }
        case "V1":
            if s.disableCallsNs.count != 1 || s.enableCallsNs.count != 0 { p.append("V1 needs exactly one disable") }
            else if s.sourceAddedAtNs != 0, s.disableCallsNs[0] > s.sourceAddedAtNs { p.append("V1's disable did not precede the source attach") }
        case "V1b":
            if s.disableCallsNs.count != 1 || s.enableCallsNs.count != 0 { p.append("V1b needs exactly one disable") }
            else {
                if s.sourceAddedAtNs != 0, s.disableCallsNs[0] < s.sourceAddedAtNs { p.append("V1b's disable preceded the source attach") }
                if e != 0, s.disableCallsNs[0] > e { p.append("V1b's disable came AFTER the run loop was entered (not an early disable)") }
            }
        case "V2":
            if s.disableCallsNs.count != 1 || s.enableCallsNs.count != 0 { p.append("V2 needs exactly one disable") }
            else if e == 0 || s.disableCallsNs[0] < e { p.append("V2's disable was not confirmed to come after the run loop was entered, so it is not a serviced-disable experiment") }
        case "V3":
            if !s.disableCallsNs.isEmpty || !s.enableCallsNs.isEmpty { p.append("V3 must never disable or enable") }
            if s.createdAtNs != 0, s.sourceAddedAtNs != 0, s.sourceAddedAtNs - min(s.sourceAddedAtNs, s.createdAtNs) < 25 * ms { p.append("V3's unserviced window was shorter than 25 ms") }
        case "V4":
            if s.disableCallsNs.count != 2 || s.enableCallsNs.count != 1 { p.append("V4 needs two disables and one enable") }
            else {
                let all = s.disableCallsNs + s.enableCallsNs
                if e == 0 || all.contains(where: { $0 < e }) { p.append("V4's disable/enable calls were not all confirmed to come after the run loop was entered, so it is not a serviced-disable experiment") }
                if !(s.disableCallsNs[0] < s.enableCallsNs[0] && s.enableCallsNs[0] < s.disableCallsNs[1]) { p.append("V4's disable/enable/disable order was not as defined") }
            }
        default: break
        }
        return p
    }

    /// Runs one variant against a driver. `sleep(ms)` returns false if the user interrupted. Never touches anything but the driver.
    public static func run(_ v: CompareVariant, driver: CompareTapDriving, sleep: (Int) -> Bool) -> VariantResult {
        var r = VariantResult(id: v.id)
        guard driver.context.isPassThroughOnly else { r.refused = "REFUSED: the callback context is not pass-through-only; nothing was created"; return r }
        guard driver.start() else { return r }
        r.started = true
        var go = true
        let needsServicedLoop = v.later.contains { if case .waitMs = $0 { false } else { true } }
        var loopReady = true
        if needsServicedLoop {
            // Never treat V2/V4 as serviced-disable experiments unless the run loop has actually been entered.
            loopReady = false
            for _ in 0..<40 {
                if driver.stamps.runLoopEnteredAtNs != 0 { loopReady = true; break }
                if !sleep(50) { go = false; break }
            }
            if !loopReady && go { r.transitionFailures.append("the run loop was not entered within 2 s; the later steps were NOT performed") }
        }
        if loopReady {
            for step in v.later where go {
                switch step {
                case .waitMs(let ms): go = sleep(ms)
                case .disable, .enable:
                    if !driver.perform(step) { r.transitionFailures.append("\(step) did not leave the tap in the requested state") }
                }
            }
        }
        if go { go = sleep(v.holdMs) }
        r.interrupted = !go
        // Counts are read BEFORE teardown (what happened while running) and teardown is always performed and checked.
        r.eventsSeen = driver.context.eventsSeen; r.pseudoCount = driver.context.pseudoEventCount; r.pseudoEvents = driver.context.pseudoEvents
        r.enabledAtEnd = driver.tapIsEnabled()
        r.stopResult = driver.stopTap()
        r.stamps = driver.stamps
        return r
    }

    // MARK: reading the results (rules fixed in advance)

    static func rel(_ a: UInt64, to b: UInt64) -> String? { b == 0 || a == 0 ? nil : String(format: "%+.3f ms", (Double(a) - Double(b)) / 1e6) }

    static func typeName(_ t: UInt32) -> String {
        t == TapContextHandle.disabledByUserInputType ? "tapDisabledByUserInput" : t == TapContextHandle.disabledByTimeoutType ? "tapDisabledByTimeout" : "unknown"
    }

    public static func describe(_ r: VariantResult) -> String {
        guard r.started, r.refused == nil else { return "\(r.id): NOT RUN (\(r.refused ?? "the listen-only tap could not be created or started"))" }
        let verdict = r.userInputPositive ? "POSITIVE for tapDisabledByUserInput" : "negative for tapDisabledByUserInput"
        var s = "\(r.id): \(verdict) — userInput=\(r.userInputCount) timeout=\(r.timeoutCount) pseudo-events total=\(r.pseudoCount)\(r.pseudoCount > 8 ? " (only the first 8 are typed)" : ""), other events received=\(r.nonPseudoEvents), tap enabled at end=\(r.enabledAtEnd), teardown=\(r.stopResult.map { "\($0)" } ?? "n/a")\(r.interrupted ? ", INTERRUPTED" : "")"
        if !r.problems.isEmpty { s += "\n      INCOMPLETE — " + r.problems.joined(separator: "; ") }
        for (i, e) in r.pseudoEvents.enumerated() {
            var parts = ["type 0x\(String(e.type, radix: 16, uppercase: true)) (\(typeName(e.type)))"]
            if let x = rel(e.atNs, to: r.stamps.createdAtNs) { parts.append("\(x) after tapCreate returned") }
            if let x = rel(e.atNs, to: r.stamps.sourceAddedAtNs) { parts.append("\(x) after the source was added") }
            if let x = rel(e.atNs, to: r.stamps.runLoopEnteredAtNs) { parts.append("\(x) after the run loop was entered") }
            if let d = r.stamps.disableCallsNs.last(where: { $0 <= e.atNs }), let x = rel(e.atNs, to: d) { parts.append("\(x) after our latest disable call") }
            if let d = r.stamps.enableCallsNs.last(where: { $0 <= e.atNs }), let x = rel(e.atNs, to: d) { parts.append("\(x) after our latest enable call") }
            s += "\n      #\(i + 1): " + parts.joined(separator: ", ")
        }
        return s
    }

    /// Fixed reading rules. Always ends with the caveats; never states a root cause as proven. Only the user-input notification is
    /// evidence for the hypotheses; timeouts are reported as a separate phenomenon.
    public static func interpret(_ results: [VariantResult]) -> [String] {
        let by = Dictionary(results.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [String] = []
        let caveats = [
            "CAVEAT 1: every stamp is when OUR run loop delivered the notification to the callback; delivery time is not generation time. The run-loop-entered stamp shows how much of a delay can be our own start-up.",
            "CAVEAT 2: these are LISTEN-ONLY taps, one run per variant. They do NOT establish that an ACTIVE tap behaves identically; an active-tap comparison would need its own, separate approval.",
            "CAVEAT 3: this explains what the notification FOLLOWS in this sequence, not why macOS sends it. No handling of the notification is changed by this experiment.",
        ]
        let bad = variants.map(\.id).filter { by[$0]?.completed != true }
        if !bad.isEmpty {
            let why = bad.map { id in "\(id): " + (by[id].map { $0.incompleteReasons.joined(separator: ", ") } ?? "not run") }
            return ["INCOMPLETE: no conclusion is drawn. " + why.joined(separator: " | ")] + caveats
        }
        func pos(_ id: String) -> Bool { by[id]!.userInputPositive }
        let v0 = pos("V0"), v1 = pos("V1"), v1b = pos("V1b"), v2 = pos("V2"), v3 = pos("V3"), v4 = pos("V4")
        out.append("Pattern for tapDisabledByUserInput: V0=\(v0) V1=\(v1) V1b=\(v1b) V2=\(v2) V3=\(v3) V4=\(v4)  (true = it arrived)")
        let timeouts = results.filter(\.timeoutPositive).map(\.id)
        if !timeouts.isEmpty { out.append("SEPARATE PHENOMENON: tapDisabledByTimeout (the system judged the tap unresponsive) arrived in \(timeouts.joined(separator: ", ")). It is NOT the same notification and is not counted as evidence for or against the hypotheses below; it needs its own explanation.") }
        if results.contains(where: { $0.pseudoEvents.contains { $0.type != TapContextHandle.disabledByUserInputType && $0.type != TapContextHandle.disabledByTimeoutType } }) { out.append("NOTE: a pseudo-event of an unrecognised type arrived; see the per-variant lines.") }
        if results.contains(where: { $0.nonPseudoEvents > 0 }) { out.append("NOTE: some variants also received ordinary (non-pseudo) events; they are listed per variant.") }
        if v0 {
            out.append("V0 (never disabled, serviced) ALSO received tapDisabledByUserInput: not explained by our disable call or by the creation order. The cause is something else; no conclusion about our disable.")
        } else if v3 {
            out.append("V3 (creation window with no source, never disabled) received tapDisabledByUserInput while V0 did not: the unserviced creation window is SUFFICIENT to produce it (hypothesis C). Compare V1/V2 for whether disabling adds anything.")
            if v1 || v1b || v2 { out.append("Variants that also disable received it too, so a disable may not be needed at all.") }
        } else if v2 {
            let r = by["V2"]!
            let afterDisable = r.firstUserInputAtNs.map { t in r.stamps.disableCallsNs.contains { $0 <= t } } ?? false
            out.append("V2 (disable issued after the run loop was confirmed entered) received tapDisabledByUserInput, V0 and V3 did not: consistent with the disable call itself generating it (hypothesis A)." + (afterDisable ? " It was delivered after our disable call, as expected for that reading." : " BUT its stamp is not after our disable call, which is inconsistent with that reading; treat as inconclusive."))
            if v4 { out.append("V4 (repeated disable/enable, all confirmed serviced) also produced it; per-event timing above shows whether each disable was followed by one.") }
        } else if v1 || v1b {
            out.append("Only variants that disable BEFORE the run loop services the tap received tapDisabledByUserInput (V1\(v1 ? "" : "b")); a confirmed serviced disable (V2) and the no-disable controls did not: consistent with a notification queued by an early disable, not with a serviced disable generating one.")
        } else if v4 {
            out.append("Only V4 received tapDisabledByUserInput: unexplained by the other variants; repeat before concluding anything.")
        } else {
            out.append("No variant reproduced tapDisabledByUserInput with listen-only taps. Either it is specific to the ACTIVE tap (or its options), or it depends on timing not covered here. This experiment cannot say which.")
        }
        return out + caveats
    }
}
