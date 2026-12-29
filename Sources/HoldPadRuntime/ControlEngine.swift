import ApplicationServices
import Foundation
import HoldPadCore

/// Production half of the pad engine: the same coordinator, verification ticker and slider session,
/// with no suppression bridge, probe timer or experimental options. Owns coordination on one queue.
package final class ControlEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "holdpad.controls.engine", qos: .userInteractive)
    private let trigger: Trigger
    private let safety: ControlSafety
    private let snapshot: @Sendable () -> UInt64
    private let emergencyMonitorEnabled: @Sendable () -> Bool
    private let onUpdate: (@Sendable (SliderUpdate) -> Void)?
    private let onMediaUpdate: (@Sendable (MediaUpdate) -> Void)?
    private var coordinator: PadCoordinator
    private var sliders: SystemSliderSession
    private var media: MediaActionSession?
    private var ticker: DispatchSourceTimer?
    private var tickerInterval: UInt64?
    private var monitoringAllowed = false
    private var lastPermissionPoll: UInt64 = 0
    private var closed = false
    private var restoreClean = true
    private var writes: [SystemSlider: Int] = [:]
    private var failures = 0

    init(trigger: Trigger, geometry: ZoneGeometry, session: SystemSliderSession, safety: ControlSafety,
         emergencyMonitorEnabled: @escaping @Sendable () -> Bool, onUpdate: (@Sendable (SliderUpdate) -> Void)? = nil,
         media: MediaActionSession? = nil, onMediaUpdate: (@Sendable (MediaUpdate) -> Void)? = nil,
         snapshot: @escaping @Sendable () -> UInt64 = { ModifierMonitor.sessionFlagsSnapshot() }) {
        self.trigger = trigger; self.safety = safety; self.onUpdate = onUpdate; self.snapshot = snapshot
        self.emergencyMonitorEnabled = emergencyMonitorEnabled
        self.media = media
        self.onMediaUpdate = onMediaUpdate
        coordinator = PadCoordinator(trigger: trigger, geometry: geometry)
        sliders = session
    }

    private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    func modifier(_ sample: ModifierSample) {
        queue.async { [self] in process(.modifierEvent(raw: sample.rawFlags, keycode: sample.keycode, atNs: sample.hostTimeNs)) }
    }

    func touch(_ capture: CaptureUpdate) {
        queue.async { [self] in
            let frame = capture.frame
            switch capture.validity {
            case .valid: process(.touchFrame(device: frame.deviceIndex, events: capture.events,
                                             frameNs: frame.hostTimeNs, receivedNs: now()))
            case .invalid: process(.touchFrameInvalid(device: frame.deviceIndex, atNs: frame.hostTimeNs))
            }
        }
    }

    func requestSnapshot() { queue.async { [self] in takeSnapshot() } }
    func start() { queue.async { [self] in pollPermissions(at: now()); takeSnapshot() } }

    private func takeSnapshot() {
        guard !closed else { return }
        let at = now()
        process(.modifierSnapshot(raw: snapshot(), atNs: at))
    }

    private func pollPermissions(at time: UInt64) {
        lastPermissionPoll = time
        if safety.monitorHealthy && !emergencyMonitorEnabled() { safety.setMonitorHealthy(false) }
        let allowed = CGPreflightListenEventAccess()
        if monitoringAllowed && !allowed { coordinator.handle(.modifierSourceLost(.permissionLost, atNs: time)) }
        monitoringAllowed = allowed
    }

    private func process(_ input: PadCoordinator.Input) {
        guard !closed else { return }
        let before: SuppressionPermit = media == nil ? .denied(.noCandidate) : coordinator.permit(nowNs: now())
        coordinator.handle(input) // Commit the whole frame before the slider can act.
        let time = now()
        if coordinator.model.armed && time - lastPermissionPoll > 250_000_000 { pollPermissions(at: time) }
        let maxLag = coordinator.limits.maxFrameLagNs
        let canAct = monitoringAllowed && safety.monitorHealthy && !safety.emergencyLatched
        let after = coordinator.permit(nowNs: now())
        if let result = sliders.update(permit: after, input: input, canAct: canAct,
                                        maxFrameLagNs: maxLag, mayWrite: { [self] frameAt in
            writeAllowed(frameAt: frameAt, maxLag: maxLag)
        }) { report(result) }
        if let result = media?.update(before: before, after: after, input: input, canAct: canAct,
                                       maxFrameLagNs: maxLag, authorize: { [self] frameAt in
            writeAllowed(frameAt: frameAt, maxLag: maxLag)
        }) { onMediaUpdate?(result) }
        updateTicker()
    }

    private func writeAllowed(frameAt: UInt64, maxLag: UInt64) -> Bool {
        guard CGPreflightListenEventAccess() else { return false }
        let flags = snapshot()
        let checkedAt = now()
        return checkedAt >= frameAt && checkedAt - frameAt <= maxLag && !safety.emergencyLatched
            && safety.monitorHealthy && ModifierDecoder.isConsistent(flags)
            && trigger.isActive(ModifierDecoder.state(fromFlags: flags))
    }

    private func updateTicker() {
        let want = coordinator.verificationTickIntervalNs
        guard want != tickerInterval else { return }
        ticker?.cancel(); ticker = nil; tickerInterval = want
        guard let interval = want else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .nanoseconds(Int(interval)), repeating: .nanoseconds(Int(interval)))
        timer.setEventHandler { [weak self] in self?.takeSnapshot() }
        timer.resume()
        ticker = timer
    }

    private func report(_ result: SliderUpdate) {
        onUpdate?(result)
        switch result {
        case .level(let slider, let level):
            writes[slider, default: 0] += 1
            if onUpdate == nil { print("\(slider.rawValue): \(Int((level * 100).rounded()))% requested") }
        case .failed(let slider, let reason):
            failures += 1
            if onUpdate == nil { print("\(slider.rawValue): gesture cancelled — \(reason)") }
        case .restored(let slider, let level): print("\(slider.rawValue): restored to \(String(format: "%.2f", level * 100))%")
        case .restoreFailed(let slider, let initial, let reason):
            restoreClean = false
            print("WARNING: \(slider.rawValue) restoration not verified: \(reason). Original level: \(String(format: "%.2f", initial * 100))%. Restore it manually on the original device.")
        }
    }

    package func close() -> Bool {
        queue.sync {
            guard !closed else { return restoreClean }
            closed = true
            media = nil
            ticker?.cancel(); ticker = nil; tickerInterval = nil
            coordinator.handle(.reset(.monitorStopped, atNs: now()))
            for result in sliders.finish() { report(result) }
            return restoreClean
        }
    }

    package func sliderSummary() -> (writes: [SystemSlider: Int], failures: Int) { queue.sync { (writes, failures) } }
}
