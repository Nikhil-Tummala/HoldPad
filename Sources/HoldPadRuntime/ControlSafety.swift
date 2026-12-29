import CSuppressionState

package protocol EmergencyInterlock: AnyObject, Sendable {
    func setMonitorHealthy(_ healthy: Bool)
    func latchEmergency()
}

/// Production uses the existing atomic latch and monitor-health flag, without a tap context or a
/// suppression claim. One instance is owned by the app for its lifetime and reused after clean stops.
package final class ControlSafety: EmergencyInterlock, @unchecked Sendable {
    private let raw = hps_create()!
    package init() {}
    package var monitorHealthy: Bool { hps_monitor_healthy(raw) }
    package var emergencyLatched: Bool { hps_emergency_latched(raw) }
    package func setMonitorHealthy(_ healthy: Bool) { hps_set_monitor_healthy(raw, healthy) }
    package func latchEmergency() { hps_emergency_latch(raw) }
    package func clearEmergency() { hps_emergency_clear(raw) }
}
