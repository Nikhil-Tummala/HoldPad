/// Engine-side permission and claim transitions, testable without system taps.
public enum LiveGlue {
    public struct PollOutcome: Sendable, Equatable {
        public var permissionLost: Bool
        public var tapFailures: [TapFailure]
    }

    /// Apply both current permission observations before polling the bridge. Otherwise its first poll sees
    /// Input Monitoring as unknown and latches `permissionRevoked` even when both permissions are granted.
    public static func poll(permission: inout PermissionState, inputMonitoring: Bool, accessibilityTrusted: Bool,
                            bridge: LiveTapBridge?, monitorHealthy: Bool) -> PollOutcome {
        let lost = permission.preflight(inputMonitoring: inputMonitoring, accessibilityTrusted: accessibilityTrusted)
        let failures = bridge?.poll(permission: permission, monitorHealthy: monitorHealthy) ?? []
        return PollOutcome(permissionLost: lost, tapFailures: failures)
    }

    public enum ClaimStart: Sendable, Equatable {
        /// The tap is enabled and authorised for this claim.
        case started
        /// The previous owner-initiated disable has not resolved: this claim is ended (revoked), NOT a tap failure.
        case deferredUnresolved
        /// Refused for any other reason (a failure may have been recorded by the bridge): the caller must fail open and latch the tap failure.
        case refused
    }

    public static func beginClaim(bridge: LiveTapBridge, permission: PermissionState, monitorHealthy: Bool,
                                  simulatedAccessibility: Bool) -> ClaimStart {
        // Check before attempting to enable: the callback can resolve this transition at any time.
        if bridge.controller.phase == .ready, bridge.disableUnresolved {
            bridge.state.revoke()
            return .deferredUnresolved
        }
        return bridge.claimBegan(permission: permission, monitorHealthy: monitorHealthy, simulatedAccessibility: simulatedAccessibility)
            ? .started : .refused
    }
}
