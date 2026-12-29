import ApplicationServices
import CoreGraphics
import Foundation
import HoldPadCore

/// Independent emergency-disable monitor: Esc ×3, or ⌃⌥⌘ + Esc. LISTEN-ONLY (it can never consume or alter a keyboard event).
///
/// Independence from the touch pipeline: it has its own tap + thread (`RunLoopWorker`). On a trigger it FIRST latches the shared
/// `SuppressionState` directly (atomics; no queue hop, so it works even if the engine queue is wedged) and THEN tells the engine.
///
/// Privacy: the tap mask contains key-down events only. For each event the callback reads exactly three fields — the key code, the
/// auto-repeat flag and the modifier flags — maps the key code to `escape`/`other` IMMEDIATELY and discards it. Only Escape has
/// any effect; no other key code is stored, counted, compared or logged, and no character is ever read.
package final class EmergencyMonitor: @unchecked Sendable {
    private let state: any EmergencyInterlock
    private let onTrigger: @Sendable (EmergencyTrigger) -> Void
    private let onTapDisabled: @Sendable (String) -> Void
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var retained = false
    private var detector = EmergencyDetector()        // tap thread only
    private var worker: RunLoopWorker!
    private static let escapeKeyCode: Int64 = 53      // kVK_Escape

    package init(state: any EmergencyInterlock, onTrigger: @escaping @Sendable (EmergencyTrigger) -> Void, onTapDisabled: @escaping @Sendable (String) -> Void) {
        self.state = state; self.onTrigger = onTrigger; self.onTapDisabled = onTapDisabled
        worker = RunLoopWorker(name: "holdpad.emergency-tap",
                               setup: { [unowned self] rl in self.setup(rl) },
                               teardown: { [unowned self] in self.teardown() })
    }

    package func start() -> MonitorStart {
        guard CGPreflightListenEventAccess() else { return .permissionMissing }
        guard worker.start() else { return .tapCreationFailed }
        state.setMonitorHealthy(true)                       // alive: claims may now exist
        return .ok
    }

    /// Health probe for the engine's periodic check: is the emergency tap still enabled? (A disabled tap cannot see Esc.)
    package var isEnabled: Bool { lock.lock(); let port = tap; lock.unlock(); return port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    @discardableResult
    package func stop() -> StopResult {
        state.setMonitorHealthy(false)                      // FIRST: revoke any claim and refuse new ones, then tear down
        return worker.stop()
    }

    private func setup(_ rl: CFRunLoop) -> Bool {
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        let cb: CGEventTapCallBack = { _, type, event, info in
            let entry = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            if let info { Unmanaged<EmergencyMonitor>.fromOpaque(info).takeUnretainedValue().handle(type, event, entry: entry) }
            return Unmanaged.passUnretained(event)                       // listen-only: never consumes anything
        }
        let userInfo = Unmanaged.passRetained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: cb, userInfo: userInfo) else {
            Unmanaged<EmergencyMonitor>.fromOpaque(userInfo).release()
            return false
        }
        lock.lock(); tap = port; retained = true; lock.unlock()
        CFRunLoopAddSource(rl, CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    private func teardown() {
        lock.lock(); let port = tap; tap = nil; let release = retained; retained = false; lock.unlock()
        if let port { CGEvent.tapEnable(tap: port, enable: false); CFMachPortInvalidate(port) }
        if release { Unmanaged.passUnretained(self).release() }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent, entry: UInt64) {
        worker.gate.run {
            switch type {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                lock.lock(); let port = tap; lock.unlock()
                state.setMonitorHealthy(false)              // the emergency gestures can no longer be seen: revoke + refuse new claims NOW
                onTapDisabled(type == .tapDisabledByTimeout ? "timeout" : "user input")
                if let port {
                    CGEvent.tapEnable(tap: port, enable: true)
                    if CGEvent.tapIsEnabled(tap: port) { state.setMonitorHealthy(true) }   // health re-established only if it really came back
                }
            case .keyDown:
                let key: EmergencyKey = event.getIntegerValueField(.keyboardEventKeycode) == Self.escapeKeyCode ? .escape : .other
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if let trigger = detector.keyDown(key, isRepeat: isRepeat, flags: event.flags.rawValue, atNs: entry) {
                    state.latchEmergency()          // 1) independent path: atomics, immediately
                    onTrigger(trigger)              // 2) then the engine
                }
            default: break
            }
        }
    }
}
