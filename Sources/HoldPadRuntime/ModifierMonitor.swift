import ApplicationServices
import CoreGraphics
import Foundation
import HoldPadCore

/// One modifier-change observation.
package struct ModifierSample: Sendable {
    package var rawFlags: UInt64
    package var keycode: Int
    package var bitsState: ModifierState          // from device-dependent bits
    package var keycodeState: ModifierState       // from which key changed (independent derivation, diagnostic only)
    package var consistent: Bool                  // device bits agree with generic masks
    package var sourcesAgree: Bool                // bitsState == keycodeState
    package var sessionFlags: UInt64              // CGEventSource.flagsState snapshot taken just after
    /// CLOCK_UPTIME_RAW at the VERY FIRST instruction of the tap callback: the moment the event was OBSERVED by this process.
    /// It is NOT the physical time of the key press (delivery latency is unknown — see docs/PHASE4C0_RESULTS.md).
    package var hostTimeNs: UInt64
    /// The event's own timestamp, raw and unconverted. DIAGNOSTIC ONLY (latency probe): its clock base is unverified, never used in logic.
    package var rawEventTimestamp: UInt64
}

package enum MonitorStart { case ok, permissionMissing, tapCreationFailed }

/// Listen-only event tap restricted to `flagsChanged` events (never key-down/up: it cannot see typed characters). It cannot
/// alter, delay or drop any event. Nothing is stored or written to disk.
///
/// ## Threading, lifetime and shutdown (audited in Phase 4C-0)
///  * The tap lives on a `RunLoopWorker` thread; every callback body runs inside the worker's `CallbackGate`.
///  * `stop()` returns a `StopResult` that callers MUST act on: `.clean` = no callback is running or will run; `.timedOut` =
///    a callback is still running — NOTHING it touches has been released (the worker thread releases the port and the retained
///    `userInfo` itself, exactly once, after the callback returns).
///  * The tap's `userInfo` holds a retained reference to this object for the tap's whole life, so a callback can never see a
///    freed monitor.
///  * Tap disablement (timeout / user input) means events may have been MISSED: `onTapDisabled` is called first (owner:
///    distrust modifier state), the tap is re-enabled, then `onReenabled` (owner: resync from a snapshot).
package final class ModifierMonitor: @unchecked Sendable {
    private let handler: @Sendable (ModifierSample) -> Void
    private let onTapDisabled: @Sendable (String) -> Void
    private let onReenabled: @Sendable () -> Void
    private let lock = NSLock()                         // guards tap, retained, disabledCount
    private var tap: CFMachPort?
    private var retained = false
    private var _disabledCount = 0
    private var tracker = KeycodeModifierTracker()      // tap thread only (diagnostic cross-check)
    private var worker: RunLoopWorker!

    package init(handler: @escaping @Sendable (ModifierSample) -> Void,
         onTapDisabled: @escaping @Sendable (String) -> Void,
         onReenabled: @escaping @Sendable () -> Void = {}) {
        self.handler = handler; self.onTapDisabled = onTapDisabled; self.onReenabled = onReenabled
        worker = RunLoopWorker(name: "holdpad.modifier-tap",
                               setup: { [unowned self] rl in self.setup(rl) },
                               teardown: { [unowned self] in self.teardown() })
    }

    package var tapDisabledCount: Int { lock.lock(); defer { lock.unlock() }; return _disabledCount }

    /// Current modifier flags as the session sees them right now (independent of the tap).
    package static func sessionFlagsSnapshot() -> UInt64 { CGEventSource.flagsState(.combinedSessionState).rawValue }

    /// Never prompts. If Input Monitoring is not granted the tap is not even attempted.
    package func start() -> MonitorStart {
        guard CGPreflightListenEventAccess() else { return .permissionMissing }
        return worker.start() ? .ok : .tapCreationFailed
    }

    @discardableResult
    package func stop() -> StopResult { worker.stop() }

    // MARK: worker thread

    private func setup(_ rl: CFRunLoop) -> Bool {
        let mask = CGEventMask(1) << CGEventType.flagsChanged.rawValue
        let cb: CGEventTapCallBack = { _, type, event, info in
            let entry = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)          // FIRST thing: observation time
            if let info { Unmanaged<ModifierMonitor>.fromOpaque(info).takeUnretainedValue().handle(type, event, entry: entry) }
            return Unmanaged.passUnretained(event)                       // listen-only: always pass through untouched
        }
        let userInfo = Unmanaged.passRetained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: cb, userInfo: userInfo) else {
            Unmanaged<ModifierMonitor>.fromOpaque(userInfo).release()
            return false
        }
        lock.lock(); tap = port; retained = true; lock.unlock()
        CFRunLoopAddSource(rl, CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    /// Runs on the worker thread after the run loop stopped: no callback can be running.
    private func teardown() {
        lock.lock(); let port = tap; tap = nil; let release = retained; retained = false; lock.unlock()
        if let port { CGEvent.tapEnable(tap: port, enable: false); CFMachPortInvalidate(port) }
        if release { Unmanaged.passUnretained(self).release() }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent, entry: UInt64) {
        worker.gate.run {
            switch type {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                lock.lock(); _disabledCount += 1; let port = tap; lock.unlock()
                onTapDisabled(type == .tapDisabledByTimeout ? "timeout" : "user input")   // owner: distrust modifier state
                if let port { CGEvent.tapEnable(tap: port, enable: true) }
                onReenabled()                                                             // owner: resync from a snapshot
            case .flagsChanged:
                let raw = event.flags.rawValue
                let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
                let bits = ModifierDecoder.state(fromFlags: raw)
                let kc = tracker.apply(keycode: code, rawFlags: raw)
                handler(ModifierSample(rawFlags: raw, keycode: code, bitsState: bits, keycodeState: kc,
                                       consistent: ModifierDecoder.isConsistent(raw), sourcesAgree: bits.down == kc.down,
                                       sessionFlags: Self.sessionFlagsSnapshot(), hostTimeNs: entry,
                                       rawEventTimestamp: event.timestamp))
            default: break
            }
        }
    }
}

package func permissionHelp() -> String {
    """
    Input Monitoring is NOT granted to the app that launched this tool (macOS attributes a command-line tool to its
    "responsible" app — normally your terminal). The tool never requests the permission itself.
    To proceed (your choice): System Settings ▸ Privacy & Security ▸ Input Monitoring ▸ enable your terminal app,
    then QUIT that terminal app completely and reopen it, and run the command again.
    What the tool reads with it: only modifier-key CHANGES (⌘ ⌥ ⌃ ⇧ fn, left/right) — never typed characters.
    """
}

/// Prints a loud warning when something did not stop cleanly. Returns true if it is safe to treat the resource as released.
@discardableResult
package func reportStop(_ what: String, _ result: StopResult) -> Bool {
    switch result {
    case .clean: return true
    case .cleanupDeferred: print("[note] \(what): stop requested from inside a callback; cleanup runs when it returns"); return true
    case .timedOut:
        print("WARNING: \(what) did NOT stop within the timeout. A callback is still running; nothing it uses has been released (it cleans up itself when it returns).")
        return false
    }
}
