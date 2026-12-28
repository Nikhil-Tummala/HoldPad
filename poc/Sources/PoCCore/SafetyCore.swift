import Foundation

public enum ReleaseReason: Sendable, Equatable {
    case permitDenied(SuppressionDenial)
    case differentCandidate
    case hardCap
    /// The sink said the claim was already gone (soft window lapsed, watchdog, tap failure, emergency from another thread).
    case revokedExternally
    case emergency, tapFailure, permissionLost, invalidInput
    /// The independent emergency monitor became unavailable: the claim is revoked and no new one can start until it is healthy again.
    case emergencyMonitorLost
    case reset
}

public enum SafetyPhase: Sendable, Equatable {
    case idle
    case claiming(gen: UInt64, key: ContactKey, startNs: UInt64)
    /// The finger that held a claim until the cap / an external revoke must LIFT before any new claim can start.
    case capBlocked(ContactKey)
    /// Emergency latched: nothing may start until explicitly re-enabled.
    case disabled
}

public enum SafetyEvent: Sendable, Equatable {
    case began(gen: UInt64, key: ContactKey)
    case released(ReleaseReason, durationNs: UInt64)
    /// begin() was refused by the sink (emergency latch / the epoch moved since the decision was made).
    case beginRefused
}

/// Policy layer between the coordinator's `permit` and the C state. Pure and deterministic: time is passed in, effects go
/// through `SuppressionSink`. Owned by the engine queue (single writer).
///
/// Invariants (each has a regression test):
///  * a claim starts only from `permit == .allowed`, with the permission/tap/emergency flags all OK;
///  * the hard deadline is `start + 5 s`, fixed at `begin`; nothing can extend it;
///  * after the cap, after any external revoke, and after ANY release that leaves the same finger eligible and down (stale verification or
///    touch data, permission loss, tap failure), that finger is `capBlocked` until it lifts (heartbeats, modifier
///    toggling and delayed events cannot bypass this: the model never re-arms a finger that was down at re-arm);
///  * heartbeats are renewed only while `permit == .allowed` (i.e. while touch data and modifier verification are fresh);
///  * a decision is only acted on under the epoch it was made in (`epochAtDecision`): emergency / watchdog / tap failure
///    advance the epoch, so a stale decision cannot begin a claim afterwards;
///  * emergency is latched until `reenable`; tap failure keeps suppression off until `tapRecovered`.
public struct SafetyCore: Sendable {
    public private(set) var phase: SafetyPhase = .idle
    public private(set) var emergencyLatched = false
    public private(set) var tapHealthy = true
    public private(set) var claimsBegun = 0
    public private(set) var hardCapReleases = 0

    public init() {}

    private mutating func release(_ reason: ReleaseReason, startNs: UInt64, nowNs: UInt64, to next: SafetyPhase, sink: some SuppressionSink) -> SafetyEvent {
        sink.revoke()
        phase = next
        return .released(reason, durationNs: nowNs >= startNs ? nowNs - startNs : 0)
    }

    /// One evaluation. `epochAtDecision` MUST be read from the sink BEFORE `permit` was computed.
    public mutating func step(permit: SuppressionPermit, permissionOK: Bool, nowNs: UInt64,
                              epochAtDecision: UInt64, emergencyMonitorHealthy: Bool = true, sink: some SuppressionSink) -> [SafetyEvent] {
        sink.engineBeat(nowNs: nowNs)
        if emergencyLatched {
            if case .claiming(_, _, let start) = phase { return [release(.emergency, startNs: start, nowNs: nowNs, to: .disabled, sink: sink)] }
            phase = .disabled
            return []
        }
        if !emergencyMonitorHealthy {
            // No claim may exist without a live emergency monitor: release at once (the same finger stays blocked) and start nothing new.
            if case .claiming(_, let key, let start) = phase { return [release(.emergencyMonitorLost, startNs: start, nowNs: nowNs, to: .capBlocked(key), sink: sink)] }
            return []
        }
        // A blocked finger that is no longer the candidate is gone (lifted, or forgotten by the model after invalid data, in which case
        // no touch-up event ever arrives): a DIFFERENT finger may claim. The blocked finger itself stays blocked until `contactEnded`.
        if case .capBlocked(let blocked) = phase, case .allowed(let c) = permit, c.key != blocked { phase = .idle }
        switch phase {
        case .disabled:
            return []
        case .capBlocked:
            return []                                            // only `contactEnded` / `reset` / a different candidate leave this phase
        case .idle:
            guard permissionOK, tapHealthy, case .allowed(let c) = permit else { return [] }
            let gen = sink.begin(expectedEpoch: epochAtDecision, startNs: nowNs)
            guard gen != 0 else { return [.beginRefused] }
            phase = .claiming(gen: gen, key: c.key, startNs: nowNs)
            claimsBegun += 1
            return [.began(gen: gen, key: c.key)]
        case .claiming(let gen, let key, let start):
            guard case .allowed(let c) = permit else {
                guard case .denied(let d) = permit else { return [] }
                // Denials that make the finger ineligible (key released, finger lifted, second finger, emergency…) can return to idle. A
                // LIVENESS denial (stale modifier verification / stale touch data) leaves the SAME finger eligible and still down, so
                // the claim must not restart for it: it is blocked until it lifts. (Found on hardware: engine stall → stale permit → restart.)
                return [release(.permitDenied(d), startNs: start, nowNs: nowNs, to: d.isLivenessDenial ? .capBlocked(key) : .idle, sink: sink)]
            }
            if c.key != key { return [release(.differentCandidate, startNs: start, nowNs: nowNs, to: .idle, sink: sink)] }
            if !permissionOK { return [release(.permissionLost, startNs: start, nowNs: nowNs, to: .capBlocked(key), sink: sink)] }
            if !tapHealthy { return [release(.tapFailure, startNs: start, nowNs: nowNs, to: .capBlocked(key), sink: sink)] }
            if nowNs >= start &+ SuppressionState.hardCapNs {
                hardCapReleases += 1
                return [release(.hardCap, startNs: start, nowNs: nowNs, to: .capBlocked(key), sink: sink)]
            }
            if !sink.heartbeat(gen: gen, nowNs: nowNs) {
                return [release(.revokedExternally, startNs: start, nowNs: nowNs, to: .capBlocked(key), sink: sink)]
            }
            return []
        }
    }

    /// The finger lifted (or vanished). Ends a cap block; a claim on it is released by the next `step` (permit is denied).
    public mutating func contactEnded(_ key: ContactKey) {
        if case .capBlocked(let k) = phase, k == key { phase = .idle }
    }

    public mutating func emergency(nowNs: UInt64, sink: some SuppressionSink) -> [SafetyEvent] {
        emergencyLatched = true
        sink.revoke()
        var out: [SafetyEvent] = []
        if case .claiming(_, _, let start) = phase { out.append(.released(.emergency, durationNs: nowNs >= start ? nowNs - start : 0)) }
        phase = .disabled
        return out
    }

    /// Explicit user action. The coordinator must also re-verify modifiers before the pad can arm again.
    public mutating func reenable(sink: some SuppressionSink) {
        guard emergencyLatched else { return }
        emergencyLatched = false
        sink.clearEmergency()
        phase = .idle
    }

    /// Tap disabled by timeout / user input, or failed to (re)enable: terminates any claim; no new claim until `tapRecovered`.
    public mutating func tapFailed(nowNs: UInt64, sink: some SuppressionSink) -> [SafetyEvent] {
        tapHealthy = false
        sink.revoke()
        guard case .claiming(_, let key, let start) = phase else { return [] }
        phase = .capBlocked(key)
        return [.released(.tapFailure, durationNs: nowNs >= start ? nowNs - start : 0)]
    }
    public mutating func tapRecovered() { tapHealthy = true }

    public mutating func permissionLost(nowNs: UInt64, sink: some SuppressionSink) -> [SafetyEvent] {
        sink.revoke()
        guard case .claiming(_, let key, let start) = phase else { return [] }
        phase = .capBlocked(key)
        return [.released(.permissionLost, durationNs: nowNs >= start ? nowNs - start : 0)]
    }

    /// Invalid touch data cannot sustain a claim. (The model forgets the contacts; nothing to block.)
    public mutating func invalidInput(nowNs: UInt64, sink: some SuppressionSink) -> [SafetyEvent] {
        guard case .claiming(_, _, let start) = phase else { return [] }
        return [release(.invalidInput, startNs: start, nowNs: nowNs, to: .idle, sink: sink)]
    }

    /// Sleep, device removal, shutdown: everything is forgotten (cap blocks included: the fingers are forgotten too).
    public mutating func reset(nowNs: UInt64, sink: some SuppressionSink) -> [SafetyEvent] {
        sink.revoke()
        var out: [SafetyEvent] = []
        if case .claiming(_, _, let start) = phase { out.append(.released(.reset, durationNs: nowNs >= start ? nowNs - start : 0)) }
        phase = emergencyLatched ? .disabled : .idle
        return out
    }
}
