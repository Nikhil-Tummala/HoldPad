import Foundation
import PoCCore

/// Shared by the attended diagnostic and the menu bar service. Start/stop are serial owner calls;
/// callbacks only enqueue input on PadEngine or latch its state before notifying the owner.
final class SliderRuntime {
    let engine: PadEngine
    private let state: SuppressionState
    private let capture = TouchCapture()
    private let modifiers: ModifierMonitor
    private let emergency: EmergencyMonitor
    private let interrupted: @Sendable (String) -> Void

    init(options: EngineOptions, session: SystemSliderSession, state: SuppressionState,
         interrupted: @escaping @Sendable (String) -> Void, onUpdate: (@Sendable (SliderUpdate) -> Void)? = nil) {
        self.state = state
        self.interrupted = interrupted
        let engine = PadEngine(options: options, suppression: state, sliders: session, onSliderUpdate: onUpdate)
        self.engine = engine
        modifiers = ModifierMonitor(handler: { engine.modifier($0) },
            onTapDisabled: { _ in state.latchEmergency(); interrupted("The modifier monitor stopped.") },
            onReenabled: { engine.requestSnapshot() })
        emergency = EmergencyMonitor(state: state,
            onTrigger: { _ in interrupted("Emergency stop pressed.") },
            onTapDisabled: { _ in state.latchEmergency(); interrupted("The emergency monitor stopped.") })
        engine.emergencyHealthProbe = { [emergency] in emergency.isEnabled }
    }

    /// nil means all input sources started. The caller must stop even after partial startup failure.
    func start() -> String? {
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

    func stop() -> Bool {
        state.latchEmergency() // block queued writes before draining callbacks
        var clean = reportStop("emergency monitor", emergency.stop())
        clean = reportStop("modifier monitor", modifiers.stop()) && clean
        clean = reportStop("touch capture", capture.shutdown()) && clean
        return engine.close() && clean
    }
}
