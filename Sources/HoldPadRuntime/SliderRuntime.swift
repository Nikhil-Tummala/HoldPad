import Foundation
import HoldPadCore

/// Shared by the attended diagnostic and the menu bar service. Start/stop are serial owner calls;
/// callbacks only enqueue input on ControlEngine or latch its state before notifying the owner.
package final class SliderRuntime {
    package let engine: ControlEngine
    private let state: ControlSafety
    private let capture = TouchCapture()
    private let modifiers: ModifierMonitor
    private let emergency: EmergencyMonitor
    private let interrupted: @Sendable (String) -> Void

    package init(trigger: Trigger, geometry: ZoneGeometry = ZoneGeometry(), session: SystemSliderSession, state: ControlSafety,
         interrupted: @escaping @Sendable (String) -> Void, onUpdate: (@Sendable (SliderUpdate) -> Void)? = nil,
         media: MediaActionSession? = nil, onMediaUpdate: (@Sendable (MediaUpdate) -> Void)? = nil) {
        self.state = state
        self.interrupted = interrupted
        let emergency = EmergencyMonitor(state: state,
            onTrigger: { _ in interrupted("Emergency stop pressed.") },
            onTapDisabled: { _ in state.latchEmergency(); interrupted("The emergency monitor stopped.") })
        self.emergency = emergency
        let engine = ControlEngine(trigger: trigger, geometry: geometry, session: session, safety: state,
                                   emergencyMonitorEnabled: { emergency.isEnabled }, onUpdate: onUpdate,
                                   media: media, onMediaUpdate: onMediaUpdate)
        self.engine = engine
        modifiers = ModifierMonitor(handler: { engine.modifier($0) },
            onTapDisabled: { _ in state.latchEmergency(); interrupted("The modifier monitor stopped.") },
            onReenabled: { engine.requestSnapshot() })
    }

    /// nil means all input sources started. The caller must stop even after partial startup failure.
    package func start() -> String? {
        let (rc, error) = capture.load()
        guard rc == 0 else { return "Touch framework unavailable (\(rc)): \(error)" }
        capture.onSleep = { [state, interrupted] in
            state.latchEmergency()
            interrupted("The Mac went to sleep.")
        }
        capture.installSleepWakeObservers()
        guard modifiers.start() == .ok, emergency.start() == .ok else { return "Could not start the listen-only monitors. Check Input Monitoring." }
        let started = capture.start(builtInOnly: true, log: { print("[capture] \($0)") },
                                    handler: { [engine] in engine.touch($0) })
        guard !started.isEmpty else { return "No supported built-in trackpad could be started." }
        engine.start()
        return nil
    }

    package func stop() -> Bool {
        state.latchEmergency() // block queued writes before draining callbacks
        var clean = reportStop("emergency monitor", emergency.stop())
        clean = reportStop("modifier monitor", modifiers.stop()) && clean
        clean = reportStop("touch capture", capture.shutdown()) && clean
        return engine.close() && clean
    }
}
