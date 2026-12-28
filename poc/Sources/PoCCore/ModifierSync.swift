import Foundation

/// Why the modifier state is not trusted.
public enum UnverifiedReason: Sendable, Equatable {
    case startup, sleep, wake, tapDisabled, monitorStopped, deviceChange, emergency, reenabled, permissionLost
    /// Device-dependent side bits missing from, or contradicting, the generic masks.
    case inconsistentFlags
    /// Decoding from the flag bits and tracking from key codes produced different states.
    case sourcesDisagree
}

public enum ModifierTrust: Sendable, Equatable {
    case verified
    case unverified(UnverifiedReason)
}

/// Pure trust state machine for the modifier state.
///
/// * The state starts **unverified** (`startup`). A pad can only arm from a *verified* state.
/// * Trust is lost on: sleep, wake, event-tap disablement, monitor stop, device change, emergency, inconsistent flags,
///   or disagreement between the two independent decodings.
/// * **Only a consistent snapshot** (`CGEventSource.flagsState`, read by the caller at the moment it is fed in) restores
///   trust. Events never promote the state to verified, because after a lost source the events themselves may be the
///   thing that is wrong or missing.
/// * A snapshot that differs from the event-derived state while verified means an event was missed: the snapshot wins
///   (state is resynchronised) and `snapshotCorrections` counts it.
/// * `verifiedAtNs` is the time of the last observation (event or snapshot) made while verified; callers use its age to
///   reject stale state (a held key produces no events, so verification must be refreshed by snapshots).
public struct ModifierSync: Sendable {
    public private(set) var state = ModifierState()
    public private(set) var trust: ModifierTrust = .unverified(.startup)
    public private(set) var verifiedAtNs: UInt64 = 0
    public private(set) var snapshotCorrections = 0
    /// Newest observation (event or snapshot) applied so far. Anything stamped earlier is OUTDATED and is dropped.
    public private(set) var newestObservationNs: UInt64 = 0
    public private(set) var staleObservationsDropped = 0
    private var tracker = KeycodeModifierTracker()
    private var trackerSynced = false

    public init() {}

    public var isVerified: Bool { trust == .verified }

    public mutating func sourceLost(_ reason: UnverifiedReason) {
        trust = .unverified(reason)
        trackerSynced = false
    }

    public mutating func observeEvent(rawFlags: UInt64, keycode: Int, atNs: UInt64) {
        // A delayed event that was stamped before a newer snapshot/event describes state the snapshot has already superseded
        // (the snapshot was read AFTER the event was delivered): applying it would restore outdated modifier state.
        guard atNs >= newestObservationNs else { staleObservationsDropped += 1; return }
        newestObservationNs = atNs
        let decoded = ModifierDecoder.state(fromFlags: rawFlags)
        guard ModifierDecoder.isConsistent(rawFlags) else {
            state = decoded; trust = .unverified(.inconsistentFlags); trackerSynced = false; return
        }
        if trackerSynced {
            if tracker.apply(keycode: keycode, rawFlags: rawFlags).down != decoded.down {
                state = decoded; trust = .unverified(.sourcesDisagree); trackerSynced = false; return
            }
        } else {
            tracker.resync(to: decoded); trackerSynced = true      // nothing to cross-check against yet
        }
        state = decoded
        if trust == .verified { verifiedAtNs = max(verifiedAtNs, atNs) }   // never moves backwards on a late-stamped input
    }

    /// `atNs` must be taken BEFORE the flags are read (stamp, then read): then every event stamped earlier than `atNs` is already
    /// reflected in `rawFlags`, so dropping such events can never lose a newer change.
    public mutating func observeSnapshot(rawFlags: UInt64, atNs: UInt64) {
        guard atNs >= newestObservationNs else { staleObservationsDropped += 1; return }
        newestObservationNs = atNs
        let decoded = ModifierDecoder.state(fromFlags: rawFlags)
        guard ModifierDecoder.isConsistent(rawFlags) else {
            state = decoded; trust = .unverified(.inconsistentFlags); trackerSynced = false; return
        }
        if trust == .verified, decoded.down != state.down { snapshotCorrections += 1 }
        state = decoded
        tracker.resync(to: decoded); trackerSynced = true
        trust = .verified
        verifiedAtNs = max(verifiedAtNs, atNs)
    }

    public func verificationAge(nowNs: UInt64) -> UInt64 { nowNs >= verifiedAtNs ? nowNs - verifiedAtNs : 0 }
}
