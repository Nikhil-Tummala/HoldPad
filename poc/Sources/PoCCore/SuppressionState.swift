import CSuppressionState
import Foundation

/// What the (future) tap callback would do with a pointer-motion event.
public enum SuppressionDecision: Sendable, Equatable {
    case drop
    case passNoClaim, passEmergency, passHardExpired, passSoftExpired, passRace, passClock

    init(_ d: hps_decision) {
        switch d {
        case HPS_DROP: self = .drop
        case HPS_PASS_EMERGENCY: self = .passEmergency
        case HPS_PASS_HARD_EXPIRED: self = .passHardExpired
        case HPS_PASS_SOFT_EXPIRED: self = .passSoftExpired
        case HPS_PASS_RACE: self = .passRace
        case HPS_PASS_CLOCK: self = .passClock
        default: self = .passNoClaim
        }
    }
    public var drops: Bool { self == .drop }
}

/// The engine-side view of the suppression state (what `SafetyCore` drives).
public protocol SuppressionSink: AnyObject {
    func epoch() -> UInt64
    func begin(expectedEpoch: UInt64, startNs: UInt64) -> UInt64
    func heartbeat(gen: UInt64, nowNs: UInt64) -> Bool
    func revoke()
    func clearEmergency()
    func engineBeat(nowNs: UInt64)
}

/// Swift face of the C state. Instances are deliberately never freed (a tap callback may run at any time).
public final class SuppressionState: SuppressionSink, @unchecked Sendable {
    public static let hardCapNs: UInt64 = HPS_HARD_CAP_NS
    public static let softWindowNs: UInt64 = HPS_SOFT_WINDOW_NS
    /// Process-lifetime instance for the real app.
    public static let shared = SuppressionState()

    public let raw: OpaquePointer

    /// `monitorHealthy` defaults to FALSE (fail-safe): no claim can begin until the emergency monitor has proven it is alive.
    public init(monitorHealthy: Bool = false) {
        raw = hps_create()
        if monitorHealthy { hps_set_monitor_healthy(raw, true) }
    }

    /// Emergency-monitor health. `false` immediately revokes the current claim and refuses new ones until it is set to `true` again.
    public func setMonitorHealthy(_ healthy: Bool) { hps_set_monitor_healthy(raw, healthy) }
    public var monitorHealthy: Bool { hps_monitor_healthy(raw) }

    /// Live authorisation can only be granted with a `LiveAuthorization` token (never from simulated permissions).
    public func authorizeLive(_ token: LiveAuthorization) { _ = token; hps_live_authorize(raw) }
    /// Clears the authorisation AND revokes the current claim: the tap passes everything from this instant.
    public func deauthorizeLive() { hps_live_deauthorize(raw) }
    public var liveAuthorized: Bool { hps_live_authorized(raw) }
    /// How many times anything asked to authorise live suppression (S0/S1 require 0).
    public var authorizeAttempts: UInt64 { hps_live_authorize_attempts(raw) }

    /// The wait-free context the active tap callback uses. Process-lifetime; never freed.
    public func makeTapContext() -> TapContextHandle { TapContextHandle(hps_tap_context_create(raw)!) }
    /// A context whose callback can never drop anything (Phase 4C-1 S0).
    public func makePassThroughTapContext() -> TapContextHandle { TapContextHandle(hps_tap_context_create_passthrough(raw)!) }

    public func epoch() -> UInt64 { hps_epoch(raw) }
    public var currentGeneration: UInt64 { hps_current_gen(raw) }
    public func begin(expectedEpoch: UInt64, startNs: UInt64) -> UInt64 { hps_begin(raw, expectedEpoch, startNs) }
    public func heartbeat(gen: UInt64, nowNs: UInt64) -> Bool { hps_heartbeat(raw, gen, nowNs) }
    public func revoke() { hps_revoke(raw) }
    public func engineBeat(nowNs: UInt64) { hps_engine_beat(raw, nowNs) }

    /// Any thread (emergency monitor). Latches and revokes; stays latched until `clearEmergency`.
    public func latchEmergency() { hps_emergency_latch(raw) }
    public func clearEmergency() { hps_emergency_clear(raw) }
    public var emergencyLatched: Bool { hps_emergency_latched(raw) }

    /// Watchdog thread. True if it revoked a claim because the engine stopped beating.
    @discardableResult
    public func watchdogCheck(nowNs: UInt64, maxSilenceNs: UInt64) -> Bool { hps_watchdog_check(raw, nowNs, maxSilenceNs) }

    /// Exactly what the tap callback calls. Wait-free.
    public func decide(nowNs: UInt64) -> SuppressionDecision { SuppressionDecision(hps_decide(raw, nowNs, nil, nil, nil)) }

    /// Test hook: the decision plus the (generation, start, heartbeat) triple it was based on.
    public func decideDetailed(nowNs: UInt64) -> (SuppressionDecision, gen: UInt64, start: UInt64, heartbeat: UInt64) {
        var g: UInt64 = 0, s: UInt64 = 0, h: UInt64 = 0
        let d = hps_decide(raw, nowNs, &g, &s, &h)
        return (SuppressionDecision(d), g, s, h)
    }
}
