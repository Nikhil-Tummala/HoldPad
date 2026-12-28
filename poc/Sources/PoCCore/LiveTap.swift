import CSuppressionState
import Foundation

// MARK: - what the tap may touch

/// Pointer-motion event types are the ONLY events the active tap is ever allowed to drop, and the only ones its mask subscribes to.
/// (CGEventType raw values: mouseMoved 5, leftMouseDragged 6, rightMouseDragged 7, otherMouseDragged 27.) Keyboard (10/11/12), mouse clicks
/// (1–4, 25, 26), scroll (22), gesture/swipe/magnify (29–32) and everything else are never in the mask and are passed by the callback anyway.
public enum TapEventFilter {
    public static let pointerMotionTypes: [UInt32] = [5, 6, 7, 27]
    /// The CGEventMask of the active tap: exactly the pointer-motion bits.
    public static var mask: UInt64 { pointerMotionTypes.reduce(0) { $0 | (UInt64(1) << UInt64($1)) } }
    public static func isPointerMotion(_ raw: UInt32) -> Bool { hps_is_pointer_motion_type(raw) }
}

/// Wait-free handle used INSIDE the tap callback: a bare pointer to a C struct. No Swift object, no reference counting, no lock, no
/// allocation, no logging, no dispatch.
public struct TapContextHandle: @unchecked Sendable {
    public let raw: OpaquePointer
    public init(_ raw: OpaquePointer) { self.raw = raw }
    @inline(__always) public func shouldDrop(typeRaw: UInt32, nowNs: UInt64) -> Bool { hps_tap_callback(raw, typeRaw, nowNs) != 0 }
    public var pseudoEventCount: UInt32 { hps_tap_pseudo_count(raw) }
    /// The first (up to 8) tap-disabled pseudo-events in arrival order, with their observation stamps (diagnostics only).
    public var pseudoEvents: [(type: UInt32, atNs: UInt64)] { (0..<min(pseudoEventCount, 8)).map { (hps_tap_pseudo_type_at(raw, $0), hps_tap_pseudo_ns_at(raw, $0)) } }
    public var firstPseudoEvent: (type: UInt32, atNs: UInt64)? { let t = hps_tap_first_pseudo_type(raw); return t == 0 ? nil : (t, hps_tap_first_pseudo_ns(raw)) }
    // expected-notification accounting
    public var explainedCount: UInt32 { hps_tap_explained_count(raw) }
    public var unexplainedCount: UInt32 { hps_tap_unexplained_count(raw) }
    public var timeoutCount: UInt32 { hps_tap_timeout_count(raw) }
    public var expiredExpectations: UInt32 { hps_tap_expired_count(raw) }
    /// Ordinary (non-pseudo) events received.
    public var ordinaryEvents: UInt64 { let s = eventsSeen, p = UInt64(pseudoEventCount); return s > p ? s - p : 0 }
    public func registerOwnerDisable(nowNs: UInt64) -> UInt64 { hps_tap_expect_register(raw, nowNs) }
    public func cancelOwnerDisable(token: UInt64) { hps_tap_expect_cancel(raw, token) }
    /// True while the previous owner-initiated disable has neither produced its notification nor expired: the tap must not be re-enabled.
    public func disableTransitionUnresolved(nowNs: UInt64) -> Bool { hps_tap_expect_pending(raw, nowNs) }
    public var isPassThroughOnly: Bool { hps_tap_context_is_passthrough(raw) }
    public var failureFlags: UInt32 { hps_tap_failure_flags(raw) }
    public func clearFailure() { hps_tap_clear_failure(raw) }
    public var eventsSeen: UInt64 { hps_tap_events_seen(raw) }
    public var eventsDropped: UInt64 { hps_tap_events_dropped(raw) }
    public static let failTimeout: UInt32 = HPS_FAIL_TIMEOUT
    public static let failUserInput: UInt32 = HPS_FAIL_USER_INPUT
    public static let disabledByTimeoutType: UInt32 = HPS_TAP_DISABLED_BY_TIMEOUT
    public static let disabledByUserInputType: UInt32 = HPS_TAP_DISABLED_BY_USER_INPUT
}

public enum OwnerDisableOutcome: Sendable, Equatable { case alreadyDisabled, disabled, stillEnabled }

extension TapContextHandle {
    /// THE way the owner disables a tap. Registers the expectation BEFORE the call (so a notification delivered during or immediately after
    /// the call cannot beat it), performs the disable, then confirms by observation: if the tap is still enabled the expectation is cancelled
    /// and `.stillEnabled` is returned. A disable is never blocked by the accounting (disabling is the safe direction): if the previous
    /// transition is still unresolved the disable proceeds WITHOUT a new expectation, so any extra notification counts as a duplicate failure.
    /// `skipEnabledCheck` is for the very first disable of a freshly created tap, which macOS hands back enabled.
    public func performOwnerDisable(skipEnabledCheck: Bool = false, isEnabled: () -> Bool, disable: () -> Void, now: () -> UInt64) -> OwnerDisableOutcome {
        if !skipEnabledCheck, !isEnabled() { return .alreadyDisabled }
        let token = registerOwnerDisable(nowNs: now())
        disable()
        if isEnabled() { cancelOwnerDisable(token: token); return .stillEnabled }
        return .disabled
    }
}

// MARK: - authority

/// Proof that real suppression may happen. It can ONLY be made by `make`, which refuses simulated permissions, a missing
/// verified-active-tap Accessibility grant, an unhealthy emergency monitor or a tap that is not ready. `SuppressionState.authorizeLive`
/// requires one, so simulated or unverified permissions can never authorise the tap to drop an event.
public struct LiveAuthorization: Sendable {
    fileprivate init() {}
    public static func make(permission: PermissionState, monitorHealthy: Bool, simulatedAccessibility: Bool, tapReady: Bool) -> LiveAuthorization? {
        guard !simulatedAccessibility, permission.suppressionAllowed, monitorHealthy, tapReady else { return nil }
        return LiveAuthorization()
    }
}

// MARK: - lifecycle (pure)

public enum TapFailure: Sendable, Equatable {
    case creationFailed, accessibilityMissing
    case timeout, disabledByUser, unexpectedlyDisabled
    case enableFailed, disableFailed
    case permissionRevoked
}

public enum ActiveTapPhase: Sendable, Equatable {
    case notCreated
    /// Created and DISABLED (decision C: created once, kept disabled while idle).
    case ready
    /// Enabled for the duration of ONE claim.
    case enabled
    case failed(TapFailure)
    case shutDown
}

/// Pure lifecycle of the active tap: create once → ready (disabled) → enabled for one claim → ready again; any failure ⇒ `failed`, and
/// only an explicit `recover()` (engine, when idle, after fresh verification) leaves it. `shutDown` is terminal.
public struct ActiveTapController: Sendable {
    public private(set) var phase: ActiveTapPhase = .notCreated
    public private(set) var tapExists = false
    public init() {}

    public mutating func created(success: Bool, accessibilityTrusted: Bool) {
        guard phase == .notCreated else { return }
        if success { tapExists = true; phase = .ready }
        else { phase = .failed(accessibilityTrusted ? .creationFailed : .accessibilityMissing) }
    }
    public mutating func enabledOK() { if phase == .ready { phase = .enabled } }
    public mutating func claimEnded(disableSucceeded: Bool) {
        guard phase == .enabled else { return }
        phase = disableSucceeded ? .ready : .failed(.disableFailed)
    }
    public mutating func fail(_ f: TapFailure) { if phase != .shutDown { phase = .failed(f) } }
    /// The emergency monitor was lost while a claim existed: the tap goes back to disabled; nothing is broken in the tap itself.
    public mutating func backToReady() { if phase == .enabled { phase = .ready } }
    @discardableResult
    public mutating func recover() -> Bool {
        guard case .failed = phase else { return false }
        phase = tapExists ? .ready : .notCreated
        return true
    }
    public mutating func shutdown() { phase = .shutDown }
}

// MARK: - the executable's driver, abstracted so the whole policy is testable with a fake

public protocol ActiveTapDriving: AnyObject {
    var context: TapContextHandle { get }
    func enableTap() -> Bool
    func disableTap() -> Bool
    func tapIsEnabled() -> Bool
    func stopTap() -> StopResult
}

/// Executes the lifecycle against a driver and the suppression state. Order rules (fail open):
///  * on every end of a claim and on every failure: first de-authorise + revoke in the C state (the tap passes everything at once),
///    only THEN touch the tap;
///  * a claim may only start through `claimBegan`, which refuses unless a `LiveAuthorization` can be made (no simulated permissions) AND
///    the previous owner-initiated disable has resolved (its notification arrived or its expectation expired);
///  * the DRIVER performs every owner-initiated disable through `TapContextHandle.performOwnerDisable` (expectation registered before the call);
///  * failures are detected from monotonically increasing C counters and each is acted on EXACTLY ONCE (an already-handled failure is never
///    re-handled by later polls), and a notification is never "ignored": unexplained ones and every timeout stay failures.
public final class LiveTapBridge {
    public let state: SuppressionState
    private let driver: ActiveTapDriving
    public private(set) var controller = ActiveTapController()
    public private(set) var failures: [TapFailure] = []
    private var handledTimeouts: UInt32 = 0
    private var handledUnexplained: UInt32 = 0
    private let now: () -> UInt64

    /// `now` must be the same clock the driver uses for its owner-disable registrations (CLOCK_UPTIME_RAW in production).
    public init(driver: ActiveTapDriving, state: SuppressionState, now: @escaping () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }) {
        self.driver = driver; self.state = state; self.now = now
    }

    public func tapWasCreated(success: Bool, accessibilityTrusted: Bool) { controller.created(success: success, accessibilityTrusted: accessibilityTrusted) }

    /// True while the previous owner-initiated disable is unresolved: a claim must not (re-)enable the tap yet. NOT a failure.
    public var disableUnresolved: Bool { driver.context.disableTransitionUnresolved(nowNs: now()) }

    /// Returns true only if the tap is now enabled and authorised for this claim. A refusal because the previous disable is unresolved
    /// records no failure (`disableUnresolved` tells the caller why); any other refusal either records one or means "not ready".
    public func claimBegan(permission: PermissionState, monitorHealthy: Bool, simulatedAccessibility: Bool) -> Bool {
        guard controller.phase == .ready, !disableUnresolved,
              let token = LiveAuthorization.make(permission: permission, monitorHealthy: monitorHealthy,
                                                 simulatedAccessibility: simulatedAccessibility, tapReady: true) else { return false }
        state.authorizeLive(token)
        guard driver.enableTap() else {
            state.deauthorizeLive(); record(.enableFailed); return false
        }
        controller.enabledOK()
        return true
    }

    public func claimEnded() {
        state.deauthorizeLive()                               // 1) pass everything NOW
        guard controller.phase == .enabled else { return }
        controller.claimEnded(disableSucceeded: driver.disableTap())   // 2) then disable the tap (result checked)
        if case .failed(let f) = controller.phase { failures.append(f) }
    }

    /// Call periodically while armed/claiming. Detects timeouts, UNEXPLAINED user-input disables, unexpected disablement, lost permission and an
    /// unhealthy emergency monitor. Returns the failures newly detected by this call (each failure is reported once).
    @discardableResult
    public func poll(permission: PermissionState, monitorHealthy: Bool) -> [TapFailure] {
        var found: [TapFailure] = []
        let ctx = driver.context
        let timeouts = ctx.timeoutCount, unexplained = ctx.unexplainedCount
        if timeouts > handledTimeouts { found.append(.timeout) }
        if unexplained > handledUnexplained { found.append(.disabledByUser) }
        handledTimeouts = timeouts; handledUnexplained = unexplained
        if found.isEmpty, controller.phase == .enabled, !driver.tapIsEnabled() { found.append(.unexpectedlyDisabled) }
        if found.isEmpty, controller.tapExists, !permission.suppressionAllowed, controller.phase == .enabled || controller.phase == .ready { found.append(.permissionRevoked) }
        if let first = found.first {
            state.deauthorizeLive()
            if driver.tapIsEnabled(), !driver.disableTap() { found.append(.disableFailed) }       // only if there is something to disable; result checked
            controller.fail(first)
            failures.append(contentsOf: found)
        } else if !monitorHealthy {
            state.deauthorizeLive()                           // no claim without the emergency monitor (C state already revoked/refuses)
            if controller.phase == .enabled {
                if driver.disableTap() { controller.backToReady() } else { record(.disableFailed); found.append(.disableFailed) }
            }
        }
        return found
    }

    /// Only from a quiet state and only when the CALLER has just re-verified permission and the emergency monitor (the values passed in must
    /// be fresh): no claim, tap disabled (disabled here if needed, result checked), the previous disable transition resolved, a healthy monitor
    /// and a real permission. Acknowledges the failures seen so far; they are never re-handled.
    @discardableResult
    public func recover(permission: PermissionState, monitorHealthy: Bool) -> Bool {
        guard case .failed = controller.phase, monitorHealthy, permission.suppressionAllowed, state.currentGeneration == 0, !state.liveAuthorized else { return false }
        if driver.tapIsEnabled(), !driver.disableTap() { return false }
        guard !disableUnresolved else { return false }
        handledTimeouts = driver.context.timeoutCount; handledUnexplained = driver.context.unexplainedCount
        driver.context.clearFailure()
        return controller.recover()
    }

    /// Ordered, result-checked shutdown: authorisation off + claim revoked, tap disabled, worker stopped and joined. A failed disable is recorded.
    public func shutdown() -> StopResult {
        state.deauthorizeLive()
        if driver.tapIsEnabled(), !driver.disableTap() { failures.append(.disableFailed) }
        let r = driver.stopTap()
        controller.shutdown()
        return r
    }

    private func record(_ f: TapFailure) { failures.append(f); controller.fail(f) }
}
