#if !HOLDPAD_MVP
import ApplicationServices
import CoreGraphics
import Foundation
import PoCCore

/// THE ONLY FILE ALLOWED TO CREATE AN ACTIVE EVENT TAP (`SourceGateTests` enforce this, and that the ONLY instantiation is the S0 command
/// with `passThroughOnly: true`; every further live test needs the user's separate, explicit approval).
///
/// `passThroughOnly: true` (S0 and S1): the callback context can never drop an event (C-level flag, no setter). With `allowEnable: false`
/// (S0) `enableTap()` also refuses, so the tap is never enabled after it was disabled at creation; S1 passes `allowEnable: true` to exercise
/// serviced enable/disable transitions with that same non-dropping context.
/// EVERY owner-initiated disable (the one right after creation and every `disableTap()`) goes through `TapContextHandle.performOwnerDisable`,
/// which registers the expected `tapDisabledByUserInput` BEFORE the call (hardware: tap-compare, 2026-12-28).
///
/// Design (all of it fail-open):
///  * The tap's mask is `TapEventFilter.mask` = pointer-motion events ONLY (mouseMoved, left/right/otherMouseDragged). Keyboard, clicks,
///    scrolling, gestures and everything else are never delivered to the callback at all.
///  * The callback is ONE C call (`hps_tap_callback` via `TapContextHandle`): wait-free, no Swift objects (no reference counting), no
///    locks, no allocation, no logging, no dispatch. It drops an event only while the C state says: live-authorised ∧ emergency monitor
///    healthy ∧ a claim is current ∧ now < start + 5 s ∧ now ≤ heartbeat + 150 ms ∧ no emergency latch. Everything else passes.
///  * `tapDisabledByTimeout/UserInput` are handled inside that same C call: failure flag set, claim REVOKED, authorisation cleared.
///    The tap is NOT re-enabled from the callback; recovery is an explicit, verified decision of the engine when idle.
///  * Created DISABLED, enabled only for the duration of one claim, disabled again after it (decision C). Created with
///    `AXIsProcessTrusted()` preflight (never prompts); a missing grant = no tap, pass-through.
///  * The context is a process-lifetime C allocation: a late callback can never touch freed memory. The worker thread owns the port and
///    invalidates it in `teardown`, after the run loop stopped, so no callback can be running then.
final class ActiveTapAdapter: S0TapDriving, @unchecked Sendable {
    let context: TapContextHandle
    private let lock = NSLock()                       // guards `tap` for the control calls from other threads (never taken in the callback)
    private var tap: CFMachPort?
    private var report: TapCreationReport?
    private let passThroughOnly: Bool
    private let allowEnable: Bool
    private var worker: RunLoopWorker!

    var creationReport: TapCreationReport? { lock.lock(); defer { lock.unlock() }; return report }

    init(state: SuppressionState, passThroughOnly: Bool = false, allowEnable: Bool = false) {
        self.passThroughOnly = passThroughOnly
        self.allowEnable = allowEnable
        context = passThroughOnly ? state.makePassThroughTapContext() : state.makeTapContext()
        worker = RunLoopWorker(name: "poc.active-tap",
                               setup: { [unowned self] rl in self.setup(rl) },
                               teardown: { [unowned self] in self.teardown() })
    }

    /// Never prompts for permission. Creates the tap DISABLED.
    func create() -> ActiveTapCreateResult {
        guard AXIsProcessTrusted() else { return .accessibilityMissing }
        return worker.start() ? .created : .failed
    }

    func enableTap() -> Bool {
        guard !passThroughOnly || allowEnable else { return false }          // S0 adapters can never be enabled
        guard !context.disableTransitionUnresolved(nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) else { return false }   // previous disable unresolved
        lock.lock(); let port = tap; lock.unlock()
        guard let port else { return false }
        CGEvent.tapEnable(tap: port, enable: true)
        return CGEvent.tapIsEnabled(tap: port)
    }

    func disableTap() -> Bool {
        lock.lock(); let port = tap; lock.unlock()
        guard let port else { return true }           // no tap: nothing to disable
        return context.performOwnerDisable(isEnabled: { CGEvent.tapIsEnabled(tap: port) }, disable: { CGEvent.tapEnable(tap: port, enable: false) },
                                           now: { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }) != .stillEnabled
    }

    func tapIsEnabled() -> Bool {
        lock.lock(); let port = tap; lock.unlock()
        return port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false
    }

    @discardableResult
    func stopTap() -> StopResult { worker.stop() }

    // MARK: worker thread

    private func setup(_ rl: CFRunLoop) -> Bool {
        let callback: CGEventTapCallBack = { _, type, event, info in
            // HOT PATH. One clock read and one wait-free C call. Nothing else may ever be added here.
            guard let info else { return Unmanaged.passUnretained(event) }
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            return TapContextHandle(OpaquePointer(info)).shouldDrop(typeRaw: type.rawValue, nowNs: now) ? nil : Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: TapEventFilter.mask, callback: callback,
                                           userInfo: UnsafeMutableRawPointer(context.raw)) else { return false }
        let createdAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let enabledAtCreation = CGEvent.tapIsEnabled(tap: port)
        // DISABLED immediately, BEFORE the run-loop source exists (so no callback can run in between). The expected notification is registered first.
        let first = context.performOwnerDisable(skipEnabledCheck: true, isEnabled: { CGEvent.tapIsEnabled(tap: port) },
                                                disable: { CGEvent.tapEnable(tap: port, enable: false) }, now: { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) })
        let disabledAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let enabledAfterDisable = first == .stillEnabled
        lock.lock(); tap = port; report = TapCreationReport(enabledAtCreation: enabledAtCreation, enabledAfterDisable: enabledAfterDisable, createdAtNs: createdAt, disabledAtNs: disabledAt); lock.unlock()
        CFRunLoopAddSource(rl, CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        let sourceAdded = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        lock.lock(); report?.sourceAddedAtNs = sourceAdded; lock.unlock()
        return true
    }

    /// Runs on the worker thread after the run loop stopped: no callback can be running.
    private func teardown() {
        lock.lock(); let port = tap; tap = nil; lock.unlock()
        if let port { CGEvent.tapEnable(tap: port, enable: false); CFMachPortInvalidate(port) }
    }
}
#endif
