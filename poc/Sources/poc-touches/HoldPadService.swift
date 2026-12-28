import AppKit
import ApplicationServices
import PoCCore
import ServiceManagement
import SwiftUI

private struct ServiceStart: Sendable {
    var levels: [SystemSlider: Double] = [:]
    var unavailable: [SystemSlider: String] = [:]
    var error: String?
    var clean = true
}

/// Owns the system adapters and runtime on a serial queue. UI callbacks deliver only value types.
private final class HoldPadService: @unchecked Sendable {
    private let queue = DispatchQueue(label: "holdpad.controls-service", qos: .userInitiated)
    private var runtime: SliderRuntime?

    func start(_ preferences: HoldPadPreferences, state: SuppressionState, restoreOnStop: Bool,
               interrupted: @escaping @Sendable (String) -> Void, update: @escaping @Sendable (SliderUpdate) -> Void,
               completion: @escaping @Sendable (ServiceStart) -> Void) {
        queue.async { [self] in
            guard !state.emergencyLatched else { completion(ServiceStart(error: "Enable cancelled.")); return }
            let prefs = preferences.normalized
            let actions = NativeSystemActions(writesApproved: true) // only reached after explicitly enabling controls
            var result = ServiceStart()
            for slider in prefs.enabledSliders {
                do { result.levels[slider] = try actions.level(slider) }
                catch { result.unavailable[slider] = String(describing: error) }
            }
            guard !result.levels.isEmpty else {
                result.error = "None of the selected controls is available on this hardware."
                completion(result); return
            }
            if restoreOnStop {
                for slider in SystemSlider.allCases {
                    if let level = result.levels[slider] {
                        print("Attended test original \(slider.rawValue): \(String(format: "%.2f", level * 100))%")
                    }
                }
            }
            guard let volume = SliderTuning(sensitivity: prefs.volume.sensitivity, reversed: prefs.volume.reversed),
                  let brightness = SliderTuning(sensitivity: prefs.brightness.sensitivity, reversed: prefs.brightness.reversed) else {
                result.error = "Slider settings are invalid."
                completion(result); return
            }
            guard !state.emergencyLatched else { completion(ServiceStart(error: "Enable cancelled.")); return }
            let session = SystemSliderSession(driver: actions, tuning: volume, originals: result.levels,
                                              brightnessTuning: brightness, restoreOnFinish: restoreOnStop)
            let options = EngineOptions(echo: false, simulateAccessibility: false,
                                        trigger: Trigger(keys: [prefs.activation.key]), geometry: prefs.geometry)
            let rig = SliderRuntime(options: options, session: session, state: state,
                                    interrupted: interrupted, onUpdate: update)
            if let error = rig.start() {
                result.error = error
                result.clean = rig.stop()
            } else { runtime = rig }
            completion(result)
        }
    }

    func stop(completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            let clean = runtime?.stop() ?? true
            runtime = nil
            completion(clean)
        }
    }
}

@MainActor final class HoldPadModel: ObservableObject {
    enum Phase { case off, starting, on, stopping }

    @Published private(set) var preferences: HoldPadPreferences
    @Published private(set) var phase: Phase = .off
    @Published private(set) var monitoringAllowed = false
    @Published private(set) var levels: [SystemSlider: Double] = [:]
    @Published private(set) var unavailable: [SystemSlider: String] = [:]
    @Published private(set) var notice = "Controls are off. Enable them when you’re ready."
    @Published private(set) var restartRequired = false
    @Published private(set) var loginStatus: SMAppService.Status = .notRegistered
    @Published private(set) var loginNotice: String?

    private let store: UserDefaults
    let restoreOnStop: Bool
    private let service = HoldPadService()
    private let state = SuppressionState()
    private var runID = UUID()
    private var onStopped: (() -> Void)?
    private var permissionTimer: Timer?

    var busy: Bool { phase == .starting || phase == .stopping }
    var canEnable: Bool { phase == .off && monitoringAllowed && !restartRequired && !preferences.enabledSliders.isEmpty }

    init(store: UserDefaults = .standard, restoreOnStop: Bool = false) {
        self.store = store
        self.restoreOnStop = restoreOnStop
        preferences = HoldPadPreferences.load(from: store)
        refreshSystemStatus()
    }

    private func watchActivePermissions() {
        guard permissionTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermissions() }
        }
        timer.tolerance = 0.5
        permissionTimer = timer
    }

    func refreshSystemStatus() {
        refreshPermissions()
        let current = SMAppService.mainApp.status
        if loginStatus != current { loginStatus = current }
    }

    /// Called only from the login-item controls. No registration on launch, restore, or settings apply.
    func setLaunchAtLogin(_ enabled: Bool) {
        let item = SMAppService.mainApp
        loginNotice = nil
        do {
            if enabled { try item.register() } else { try item.unregister() }
        } catch { loginNotice = "Could not update the login item: \(error.localizedDescription)" }
        refreshSystemStatus()
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func refreshPermissions() {
        let current = CGPreflightListenEventAccess()
        if monitoringAllowed != current { monitoringAllowed = current }
        if !current, phase == .on || phase == .starting {
            disable(reason: "Input Monitoring was removed. Controls are off.")
        }
    }

    func openInputMonitoring() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
        if !NSWorkspace.shared.open(url) { notice = "Open System Settings → Privacy & Security → Input Monitoring." }
    }

    func apply(_ draft: HoldPadPreferences) -> Bool {
        let next = draft.normalized
        do { try next.save(to: store) }
        catch { notice = "Could not save your settings."; return false }
        preferences = next
        levels = [:]
        unavailable = [:]
        if phase != .off { disable(reason: "Settings saved. Enable controls to use the new layout.") }
        else { notice = "Settings saved. Controls are off." }
        return true
    }

    func enable() {
        refreshPermissions()
        guard canEnable else { return }
        phase = .starting
        notice = "Connecting to the trackpad…"
        levels = [:]
        unavailable = [:]
        state.clearEmergency()
        runID = UUID()
        let id = runID
        service.start(preferences, state: state, restoreOnStop: restoreOnStop, interrupted: { [weak self] reason in
            DispatchQueue.main.async {
                guard let self, self.runID == id, self.phase != .off else { return }
                self.disable(reason: reason)
            }
        }, update: { [weak self] update in
            DispatchQueue.main.async {
                guard let self, self.runID == id, self.phase == .on else { return }
                switch update {
                case .level(let slider, let level):
                    // Hardware keeps its continuous updates; the UI only displays whole percentages.
                    if self.levels[slider].map({ ($0 * 100).rounded() }) != (level * 100).rounded() {
                        self.levels[slider] = level
                    }
                    if self.unavailable[slider] != nil { self.unavailable.removeValue(forKey: slider) }
                case .failed(let slider, let reason):
                    if self.unavailable[slider] != reason { self.unavailable[slider] = reason }
                default: break
                }
            }
        }, completion: { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.runID == id else { return }
                if !result.clean { self.restartRequired = true }
                guard self.phase == .starting else { return }
                self.levels = result.levels
                self.unavailable = result.unavailable
                self.phase = result.error == nil ? .on : .off
                self.notice = result.error ?? "Controls are on. Your pointer stays free."
                if self.phase == .on {
                    self.refreshPermissions()
                    if self.phase == .on { self.watchActivePermissions() }
                }
            }
        })
    }

    func disable(reason: String = "Controls are off.", completion: (() -> Void)? = nil) {
        if let completion { onStopped = completion }
        if phase == .off { finishStopping(); return }
        guard phase != .stopping else { return }
        state.latchEmergency() // block queued writes immediately, before the service drains input
        permissionTimer?.invalidate()
        permissionTimer = nil
        phase = .stopping
        notice = "Stopping controls…"
        service.stop { [weak self] clean in
            DispatchQueue.main.async {
                guard let self else { return }
                if !clean { self.restartRequired = true }
                self.phase = .off
                self.notice = self.restartRequired
                    ? "Stop reported a warning. Check the log before restarting; it includes any unverified restoration."
                    : reason
                self.finishStopping()
            }
        }
    }

    private func finishStopping() {
        let callback = onStopped
        onStopped = nil
        callback?()
    }
}
