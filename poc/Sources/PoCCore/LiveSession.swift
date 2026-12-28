import Foundation

/// Evaluation of a live suppression session (`suppress-live`, Phase 4C-1 S2…S7 in one attended run). Pure: fed with what the engine, the
/// bridge and the tap's C counters recorded. It judges only what the machine can observe; the user's observations (pointer froze while the
/// claim existed, was free afterwards, keyboard unaffected, gestures intact) are requested separately and are NOT assumed.
public struct LiveSessionInput: Sendable {
    public var claims = 0
    public var hardCapReleases = 0
    public var maxClaimNs: UInt64 = 0
    public var releases: [String: Int] = [:]
    public var emergencies = 0
    public var permissionLosses = 0
    public var invalidFrames = 0
    public var droppedEvents: UInt64 = 0
    public var ordinaryEvents: UInt64 = 0
    public var authorizeAttempts: UInt64 = 0
    public var timeouts: UInt32 = 0
    public var unexplained: UInt32 = 0
    public var explained: UInt32 = 0
    public var bridgeFailures: [String] = []
    public var teardownClean = true
    public var tapCreated = true
    public var finalTapEnabled = false
    public var finalAuthorized = false
    public var finalGeneration: UInt64 = 0
    public init() {}
}

public struct LiveSessionReport: Sendable {
    public var checks: [S0Check] = []
    public var outcome: S0Outcome = .failed
    public var info: [String] = []
}

public enum LiveSession {
    /// A claim may exceed the 5 s cap by at most this much in the report (measured releases were 5.002–5.004 s).
    public static let capToleranceNs: UInt64 = 100_000_000

    public static func evaluate(_ i: LiveSessionInput) -> LiveSessionReport {
        var r = LiveSessionReport()
        func add(_ id: String, _ title: String, _ ok: Bool, _ detail: String) { r.checks.append(S0Check(id: id, title: title, passed: ok, detail: detail)) }
        add("L1", "every claim ended within the 5 s hard cap", i.maxClaimNs <= SuppressionState.hardCapNs + capToleranceNs,
            "longest claim=\(String(format: "%.3f", Double(i.maxClaimNs) / 1e9)) s (limit 5 s + 0.1 s measurement tolerance)")
        add("L2", "no claim outlived the cap unnoticed", i.hardCapReleases <= i.claims, "claims=\(i.claims) hard-cap releases=\(i.hardCapReleases)")
        add("L3", "no tapDisabledByTimeout notification", i.timeouts == 0, "timeouts=\(i.timeouts)")
        add("L4", "no unexplained disable notification", i.unexplained == 0, "unexplained=\(i.unexplained) (matched to our own disables: \(i.explained))")
        add("L5", "no tap failure was recorded by the bridge", i.bridgeFailures.isEmpty, i.bridgeFailures.isEmpty ? "none" : i.bridgeFailures.joined(separator: ", "))
        add("L6", "suppression authority was requested once per claim and never otherwise", i.authorizeAttempts == UInt64(i.claims), "authorize attempts=\(i.authorizeAttempts) claims=\(i.claims)")
        add("L7", "everything torn down cleanly (tap, monitors, capture)", i.teardownClean, i.teardownClean ? "all stop results clean" : "a stop result was NOT clean")
        add("L8", "nothing left over at the end: tap disabled, no authority, no claim", !i.finalTapEnabled && !i.finalAuthorized && i.finalGeneration == 0,
            "tap enabled=\(i.finalTapEnabled) authorised=\(i.finalAuthorized) claim generation=\(i.finalGeneration)")
        if i.claims > 0 {
            add("L9", "the tap dropped pointer-motion events", i.droppedEvents > 0, "events dropped=\(i.droppedEvents); on-screen cursor movement is not measured")
        }
        let rel = i.releases.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: ", ")
        r.info = ["claims=\(i.claims) release reasons: [\(rel.isEmpty ? "none" : rel)] emergencies=\(i.emergencies) permission losses=\(i.permissionLosses) invalid frames=\(i.invalidFrames)",
                  "ordinary pointer events seen by the tap=\(i.ordinaryEvents), dropped=\(i.droppedEvents)"]
        if !i.tapCreated { r.outcome = .notRun("the active tap could not be created"); return r }
        if !r.checks.allSatisfy(\.passed) { r.outcome = .failed }
        else if i.claims == 0 { r.outcome = .incomplete("every check passed but NO claim ever began, so nothing was suppressed and nothing about suppression was tested") }
        else { r.outcome = .passed }
        return r
    }
}
