import Foundation

public struct CoordinatorLimits: Sendable, Equatable {
    /// A frame processed later than this after its callback is stale: its touch-downs are never eligible.
    public var maxFrameLagNs: UInt64 = 100_000_000
    /// No touch frame for this long while a claim exists → suppression denied (a touching finger produces ~134 frames/s).
    public var maxInputSilenceNs: UInt64 = 150_000_000
    /// Modifier verification older than this → suppression denied.
    public var maxVerificationAgeNs: UInt64 = 200_000_000
    /// A touch must be observed STRICTLY more than this long after the pad was armed (ambiguous ordering is denied).
    /// PROVISIONAL threshold, not a measured upper bound on touch-vs-modifier callback skew (that skew is unmeasured; latency-probe only showed the
    /// modifier path adds ≈0.3–1.8 ms). 50 ms is a floor chosen because intended key-then-touch gaps are ≥ 300 ms (user-approved 2026-12-28).
    public var activationGuardNs: UInt64 = CoordinatorLimits.provisionalActivationGuardNs
    public static let provisionalActivationGuardNs: UInt64 = 50_000_000
    /// Snapshot cadence while the pad is armed (only then; idle + verified = no timer).
    public var verifyIntervalArmedNs: UInt64 = 50_000_000
    /// Snapshot retry cadence while the modifier state is unverified.
    public var verifyRetryNs: UInt64 = 250_000_000
    public init() {}
}

public enum SuppressionDenial: Sendable, Equatable {
    case emergencyDisabled, notArmed, noCandidate
    case modifierUnverified(UnverifiedReason)
    case modifierStale, inputStale
}

extension SuppressionDenial {
    /// Denials about FRESHNESS / TRUST rather than about the finger: after one of these the same finger is still eligible and down.
    public var isLivenessDenial: Bool {
        switch self {
        case .modifierStale, .inputStale, .modifierUnverified: true
        case .emergencyDisabled, .notArmed, .noCandidate: false
        }
    }
}

public enum SuppressionPermit: Sendable, Equatable {
    case denied(SuppressionDenial)
    case allowed(Candidate)
}

/// Pure single-writer core for Phase 4C: the ONLY thing that may say "a claim may suppress input right now".
///
/// ## Event ordering policy (documented, tested in PadCoordinatorTests)
///  1. Every input (modifier event, modifier snapshot, touch frame, reset, emergency) is processed **one at a time, in
///     arrival order**, on one serial queue. There is no reordering by timestamp: a real-time system cannot know whether
///     an older-stamped item is still on its way.
///  2. Safety therefore never depends on the two sources (modifier tap thread, touch consumer thread) arriving in the order
///     the user acted. Instead:
///     * arming needs *verified* modifier state (snapshot-backed; see `ModifierSync`);
///     * a candidate needs a finger that touched down **while armed**; a finger whose down was processed before the
///       modifier press is simply never eligible (conservative: the worst case is a missed claim, never a spurious one);
///     * `permit` additionally requires the verification and the touch data to be **fresh**, so a late modifier release
///       can delay the end of a claim by at most `maxVerificationAgeNs`, and a stalled queue ends it by itself;
///     * a late *snapshot* showing the key released ends the claim immediately (`modifierReleased`).
///  3. The caller must read snapshots **inside** the serial queue at processing time (never carry an old one in).
///  4. A touch frame that waited longer than `maxFrameLagNs` before being processed is stale.
///  5. Every touch frame, including frames with no events, is fed in: frames are the heartbeat that detects stale input.
public struct PadCoordinator: Sendable {
    public enum Input: Sendable {
        case modifierEvent(raw: UInt64, keycode: Int, atNs: UInt64)
        case modifierSnapshot(raw: UInt64, atNs: UInt64)
        case modifierSourceLost(UnverifiedReason, atNs: UInt64)
        /// ONLY for frames that decoded and validated successfully. Renews that device's heartbeat.
        case touchFrame(device: Int, events: [TouchEvent], frameNs: UInt64, receivedNs: UInt64)
        /// A frame that failed to decode / validate. Never renews a heartbeat; revokes any claim and forgets all contacts.
        case touchFrameInvalid(device: Int, atNs: UInt64)
        /// Sleep, wake, device removal, shutdown: disarm, end any claim, forget contacts, distrust modifiers.
        case reset(UnverifiedReason, atNs: UInt64)
        case emergencyDisable(atNs: UInt64)
        case emergencyReenable(atNs: UInt64)
    }

    public private(set) var model: PadModel
    public private(set) var sync = ModifierSync()
    public private(set) var emergencyDisabled = false
    private var lastValidFrameNs: [Int: UInt64] = [:]
    public private(set) var invalidFrames = 0
    public var limits: CoordinatorLimits

    public init(trigger: Trigger = .rightCommand, geometry: ZoneGeometry = ZoneGeometry(), limits: CoordinatorLimits = CoordinatorLimits()) {
        model = PadModel(trigger: trigger, geometry: geometry); self.limits = limits
    }

    /// Change the trigger only between guided tests, from a verified state with no keys or contacts held.
    public mutating func setTriggerWhileIdle(_ trigger: Trigger) -> Bool {
        guard sync.isVerified, sync.state.down.isEmpty, !model.armed, model.touchingCount == 0 else { return false }
        model.trigger = trigger
        return true
    }

    @discardableResult
    /// Heartbeat of one device: the host time of its last VALID frame (nil = none yet).
    public func lastValidFrameNs(device: Int) -> UInt64? { lastValidFrameNs[device] }

    @discardableResult
    public mutating func handle(_ input: Input) -> [PadEvent] {
        switch input {
        case .modifierEvent(let raw, let code, let at):
            sync.observeEvent(rawFlags: raw, keycode: code, atNs: at); return applyModifiers(atNs: at)
        case .modifierSnapshot(let raw, let at):
            sync.observeSnapshot(rawFlags: raw, atNs: at); return applyModifiers(atNs: at)
        case .modifierSourceLost(let reason, let at):
            sync.sourceLost(reason); return applyModifiers(atNs: at)
        case .touchFrame(let device, let events, let frameNs, let receivedNs):
            lastValidFrameNs[device] = max(lastValidFrameNs[device] ?? 0, frameNs)
            let lag = receivedNs >= frameNs ? receivedNs - frameNs : 0
            return model.frame(events, context: FrameContext(forceIneligible: lag > limits.maxFrameLagNs, frameNs: frameNs, activationGuardNs: limits.activationGuardNs))
        case .touchFrameInvalid(let device, _):
            invalidFrames += 1
            lastValidFrameNs[device] = nil                      // its heartbeat is gone: nothing may be sustained by this device
            return model.forgetTouches(.invalidInput)
        case .reset(let reason, _):
            let out = model.reset(.reset)
            sync.sourceLost(reason)
            return out
        case .emergencyDisable:
            emergencyDisabled = true
            let out = model.reset(.reset)
            sync.sourceLost(.emergency)
            return out
        case .emergencyReenable(let at):
            guard emergencyDisabled else { return [] }      // re-enabling something that was never disabled changes nothing
            emergencyDisabled = false
            sync.sourceLost(.reenabled)       // must be re-verified by a snapshot before the pad can arm again
            return applyModifiers(atNs: at)   // (model is already disarmed; keeps "unverified => disarmed" by construction)
        }
    }

    private mutating func applyModifiers(atNs: UInt64) -> [PadEvent] {
        if emergencyDisabled { return model.disarm(.reset) }
        if sync.isVerified { return model.modifiers(sync.state, atNs: atNs) }
        return model.disarm(.modifierUnverified)
    }

    /// May a claim suppress pointer input at `nowNs`? Every condition must hold; anything else is a denial.
    public func permit(nowNs: UInt64) -> SuppressionPermit {
        if emergencyDisabled { return .denied(.emergencyDisabled) }
        guard model.armed else { return .denied(.notArmed) }
        guard let c = model.candidate else { return .denied(.noCandidate) }
        if case .unverified(let r) = sync.trust { return .denied(.modifierUnverified(r)) }
        if sync.verificationAge(nowNs: nowNs) > limits.maxVerificationAgeNs { return .denied(.modifierStale) }
        // The heartbeat that counts is the CLAIMING device's last VALID frame; other devices' frames and invalid frames never count.
        guard let last = lastValidFrameNs[c.key.device], last != 0 else { return .denied(.inputStale) }
        let silence = nowNs >= last ? nowNs - last : 0
        if silence > limits.maxInputSilenceNs { return .denied(.inputStale) }
        return .allowed(c)
    }

    /// Interval at which the caller should feed a fresh modifier snapshot, or nil when none is needed
    /// (verified and idle: no polling).
    public var verificationTickIntervalNs: UInt64? {
        if emergencyDisabled { return nil }
        if !sync.isVerified { return limits.verifyRetryNs }
        return model.armed ? limits.verifyIntervalArmedNs : nil
    }
}
