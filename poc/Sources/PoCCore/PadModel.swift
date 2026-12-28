import Foundation

public struct ContactKey: Hashable, Sendable { public var device: Int; public var id: Int32
    public init(device: Int, id: Int32) { self.device = device; self.id = id } }

public struct Candidate: Sendable, Equatable { public var key: ContactKey; public var zone: Zone
    public init(key: ContactKey, zone: Zone) { self.key = key; self.zone = zone } }

public enum CandidateEndReason: Sendable, Equatable {
    case modifierReleased
    case secondFinger
    case lifted
    /// The modifier state could not be trusted (startup, sleep/wake, tap disabled, inconsistent flags).
    case modifierUnverified
    /// Explicit reset (sleep, wake, device removal, emergency disable, shutdown).
    case reset
    /// Touch data became invalid (decode failure, non-finite coordinates, tracker anomaly): contacts are forgotten.
    case invalidInput
}

public enum PadEvent: Sendable, Equatable {
    case activated(fingersAlreadyDown: Int)
    case deactivated(hadCandidate: Bool)
    case touchDown(ContactKey, zone: Zone, eligible: Bool)
    case zoneCrossed(ContactKey, from: Zone, to: Zone, eligible: Bool)
    case touchUp(ContactKey, startZone: Zone, endZone: Zone, eligible: Bool)
    /// "Would claim" — in Phase 4B nothing is suppressed; this only reports what a claim *would* be.
    case candidateStarted(Candidate)
    case candidateEnded(Candidate, CandidateEndReason)
}

/// Per-frame context supplied by the caller.
public struct FrameContext: Sendable, Equatable {
    /// True if the frame is older than the staleness limit: its touch-downs can never become eligible.
    public var forceIneligible: Bool
    /// Monotonic time (CLOCK_UPTIME_RAW at the callback's entry) at which the frame was OBSERVED, not processed. A touch-down
    /// is eligible only if it was observed strictly after the pad was armed, whatever order the inputs were processed in.
    /// nil = no timing check (unit tests of the bare model).
    public var frameNs: UInt64?
    /// Ambiguity margin: callbacks on different threads have unknown, unequal delivery latency, so "observed after activation" is only
    /// trusted when the touch was observed at least this much AFTER the arming observation. Anything inside the margin is ambiguous
    /// and is DENIED. (A human cannot press a key and land a finger within the margin, so legitimate use is unaffected. The value is a
    /// conservative placeholder, not a measured latency bound — see docs/PHASE4C0_RESULTS.md.)
    public var activationGuardNs: UInt64
    public init(forceIneligible: Bool = false, frameNs: UInt64? = nil, activationGuardNs: UInt64 = 0) {
        self.forceIneligible = forceIneligible; self.frameNs = frameNs; self.activationGuardNs = activationGuardNs
    }
}

/// Pure activation + zone model. No system side effects; fed modifier state and tracker touch events.
///
/// Rules (all original design decisions, documented in docs/ARCHITECTURE.md):
///  1. The pad is *armed* exactly while the trigger is active (see `Trigger`) AND the caller says the modifier state is
///     trustworthy (the model itself never judges trust: `PadCoordinator` calls `disarm` when trust is lost).
///  2. A finger is **eligible** only if it touched down while armed, did not join mid-touch (a finger already on the pad
///     when tracking started shows up first in the "touching" state, never "make"), and was not in a stale frame.
///  3. A **candidate** exists only when armed and exactly one finger is on the pad (across all devices) and it is eligible.
///  4. Its zone is the zone at touch-down (`startZone`); crossing a boundary later never re-routes it.
///  5. **Frames are atomic.** All events of one multitouch frame are applied before any candidate decision. If the number of
///     fingers present *at any point of the frame* (fingers before the frame + all touch-downs in it, i.e. ignoring the
///     lifts in the same frame) reaches 2 while armed, every finger present becomes permanently ineligible — so two
///     fingers landing in the same frame never produce even a momentary candidate.
///  6. Releasing the trigger, or losing trust in the modifier state, ends the candidate immediately and makes every
///     finger ineligible.
///  8. Eligibility is decided by when a touch was OBSERVED (monotonic stamp taken at the callback's entry), not by when it was
///     processed: a touch-down observed before (or at the same instant as) the arming observation is never eligible.
///  7. `reset` disarms the pad, ends any candidate and forgets every contact. Re-arming needs a fresh, verified modifier
///     observation; fingers still on the pad after a reset re-appear as mid-touch joins (never eligible).
public struct PadModel: Sendable {
    struct Info: Sendable { var eligible: Bool; var startZone: Zone; var currentZone: Zone }

    public var trigger: Trigger
    public var geometry: ZoneGeometry
    public private(set) var armed = false
    /// Monotonic time of the observation that armed the pad (a modifier event's stamp, or a snapshot's stamp).
    public private(set) var armedAtNs: UInt64?
    public private(set) var candidate: Candidate?
    private var contacts: [ContactKey: Info] = [:]

    public init(trigger: Trigger = .rightCommand, geometry: ZoneGeometry = ZoneGeometry()) {
        self.trigger = trigger; self.geometry = geometry
    }

    public var touchingCount: Int { contacts.count }

    public mutating func modifiers(_ s: ModifierState, atNs: UInt64? = nil) -> [PadEvent] {
        let active = trigger.isActive(s)
        guard active != armed else { return [] }
        armed = active
        armedAtNs = active ? atNs : nil
        for k in contacts.keys { contacts[k]?.eligible = false }   // rules 2 and 6
        var out: [PadEvent] = []
        if active {
            out.append(.activated(fingersAlreadyDown: contacts.count))
        } else {
            let had = candidate != nil
            out += recompute()
            out.append(.deactivated(hadCandidate: had))
        }
        return out
    }

    /// Explicitly disarms the pad (modifier state no longer trusted, emergency, shutdown). Ends any candidate with `reason`,
    /// makes every present finger ineligible, keeps contact bookkeeping. Idempotent.
    public mutating func disarm(_ reason: CandidateEndReason) -> [PadEvent] {
        for k in contacts.keys { contacts[k]?.eligible = false }
        let wasArmed = armed
        armed = false
        armedAtNs = nil
        var out: [PadEvent] = []
        let had = candidate != nil
        if let old = candidate { out.append(.candidateEnded(old, reason)); candidate = nil }
        if wasArmed { out.append(.deactivated(hadCandidate: had)) }
        return out
    }

    /// Disarms (see `disarm`), then forgets every contact. After this: `armed == false`, `candidate == nil`, no contacts.
    public mutating func reset(_ reason: CandidateEndReason = .reset) -> [PadEvent] {
        let out = disarm(reason)
        contacts = [:]
        return out
    }

    /// Touch data is no longer trustworthy (invalid frame): end any claim and forget every contact. The pad stays armed; fingers
    /// that are still down re-appear later as mid-touch joins and are never eligible. Idempotent.
    public mutating func forgetTouches(_ reason: CandidateEndReason = .invalidInput) -> [PadEvent] {
        var out: [PadEvent] = []
        if let old = candidate { out.append(.candidateEnded(old, reason)); candidate = nil }
        contacts = [:]
        return out
    }

    /// Applies ONE multitouch frame (all its events) atomically, then makes the candidate decision once.
    public mutating func frame(_ events: [TouchEvent], context: FrameContext = FrameContext()) -> [PadEvent] {
        var out: [PadEvent] = []
        let valid = events.filter { geometry.zone(x: $0.x, y: $0.y) != nil }
        let downs = valid.reduce(0) { if case .down = $1.kind { $0 + 1 } else { $0 } }
        let multi = armed && contacts.count + downs >= 2          // rule 5: peak count, lifts in this frame do not help
        // rule 8: a touch OBSERVED before the pad was armed is never eligible, whatever order the inputs were processed in
        var afterActivation = true
        if let f = context.frameNs, let a = armedAtNs { afterActivation = f > a &+ context.activationGuardNs }
        for e in valid {
            guard let z = geometry.zone(x: e.x, y: e.y) else { continue }
            let key = ContactKey(device: e.deviceIndex, id: e.identifier)
            switch e.kind {
            case .down:
                let eligible = armed && !multi && !e.joinedMidTouch && !context.forceIneligible && afterActivation
                contacts[key] = Info(eligible: eligible, startZone: z, currentZone: z)
                out.append(.touchDown(key, zone: z, eligible: eligible))
            case .move:
                guard var info = contacts[key] else { continue }
                if info.currentZone != z {
                    out.append(.zoneCrossed(key, from: info.currentZone, to: z, eligible: info.eligible))
                    info.currentZone = z
                    contacts[key] = info
                }
            case .up:
                guard let info = contacts.removeValue(forKey: key) else { continue }
                out.append(.touchUp(key, startZone: info.startZone, endZone: z, eligible: info.eligible))
            }
        }
        if multi { for k in contacts.keys { contacts[k]?.eligible = false } }
        out += recompute()
        return out
    }

    /// Single-event convenience (= a frame containing exactly that event). Tests only; the engine uses `frame`.
    public mutating func touch(_ e: TouchEvent) -> [PadEvent] { frame([e]) }

    private mutating func recompute() -> [PadEvent] {
        var new: Candidate?
        if armed, contacts.count == 1, let (k, info) = contacts.first, info.eligible { new = Candidate(key: k, zone: info.startZone) }
        guard new != candidate else { return [] }
        var out: [PadEvent] = []
        if let old = candidate {
            let reason: CandidateEndReason = !armed ? .modifierReleased : (contacts.count >= 2 ? .secondFinger : .lifted)
            out.append(.candidateEnded(old, reason))
        }
        if let n = new { out.append(.candidateStarted(n)) }
        candidate = new
        return out
    }
}
