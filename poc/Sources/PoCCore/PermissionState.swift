import Foundation

public enum PermissionStatus: Sendable, Equatable { case unknown, granted, denied, revoked }

/// Pure permission model for the two permissions HoldPad's safety depends on.
///  * Input Monitoring (modifier tap, emergency monitor): preflight is authoritative.
///  * Accessibility (the future ACTIVE tap): "granted" ONLY after an active tap was successfully created. A preflight that says
///    "trusted" is not enough (a stale grant can look allowed and still do nothing); a preflight that says "not trusted" revokes.
/// During the dry-run no active tap exists, so Accessibility stays `.unknown` and `suppressionAllowed` is false.
public struct PermissionState: Sendable, Equatable {
    public private(set) var inputMonitoring: PermissionStatus = .unknown
    public private(set) var accessibility: PermissionStatus = .unknown
    public private(set) var activeTapVerified = false

    public init() {}

    public var inputMonitoringOK: Bool { inputMonitoring == .granted }
    public var suppressionAllowed: Bool { inputMonitoringOK && accessibility == .granted && activeTapVerified }

    /// Returns true if a permission that was granted is now lost (callers must end any claim).
    @discardableResult
    public mutating func preflight(inputMonitoring im: Bool, accessibilityTrusted ax: Bool) -> Bool {
        var lost = false
        if im { inputMonitoring = .granted } else { if inputMonitoring == .granted { lost = true; inputMonitoring = .revoked } else if inputMonitoring != .revoked { inputMonitoring = .denied } }
        if !ax {
            if accessibility == .granted { lost = true; accessibility = .revoked } else if accessibility != .revoked { accessibility = .denied }
            activeTapVerified = false
        }
        return lost
    }

    public mutating func activeTapCreated(success: Bool) {
        if success { accessibility = .granted; activeTapVerified = true }
        else { accessibility = (accessibility == .granted || accessibility == .revoked) ? .revoked : .denied; activeTapVerified = false }
    }

    /// The active tap was disabled by user input (macOS does this when the permission is withdrawn).
    @discardableResult
    public mutating func activeTapDisabledByUser() -> Bool {
        guard activeTapVerified else { return false }
        accessibility = .revoked; activeTapVerified = false
        return true
    }
}

/// Result of stopping something that owns a thread / callbacks. NEVER ignore `.timedOut`.
public enum StopResult: Sendable, Equatable {
    /// All callbacks drained and (if there is one) the thread joined: resources may be released.
    case clean
    /// Called from inside a callback: nothing can wait for itself; cleanup runs when the callback returns.
    case cleanupDeferred
    /// A callback or thread did not finish in time. Nothing it touches has been released; cleanup happens when it returns.
    case timedOut
}
