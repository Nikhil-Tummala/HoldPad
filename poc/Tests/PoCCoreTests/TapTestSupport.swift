import Foundation
@testable import PoCCore

// Shared FAKE owner for the active tap: no event tap exists anywhere in the test process. It models what hardware showed (tap-compare):
// an owner-initiated disable is followed by one tapDisabledByUserInput, during or right after the call — or sometimes not at all.

let userInputType = TapContextHandle.disabledByUserInputType
let timeoutType = TapContextHandle.disabledByTimeoutType
let msNs: UInt64 = 1_000_000

func realPermission() -> PermissionState {
    var p = PermissionState(); p.preflight(inputMonitoring: true, accessibilityTrusted: true); p.activeTapCreated(success: true); return p
}

enum NotifyMode: Equatable { case none, duringCall, afterCall, twice, timeoutAfter }

final class FakeOwnerTap: S0TapDriving, @unchecked Sendable {
    let state: SuppressionState
    let context: TapContextHandle
    /// The fake clock used for registrations, callbacks and (via `LiveTapBridge(now:)`) the bridge.
    var clock: UInt64 = 1_000_000 * msNs
    var createResult: ActiveTapCreateResult = .created
    var stopResult: StopResult = .clean
    var enabled = false
    var failEnable = false, failDisable = false
    var notifyOnInitialDisable: NotifyMode = .afterCall
    var notifyOnDisable: NotifyMode = .afterCall
    private(set) var createCalls = 0, enableCalls = 0, disableCalls = 0, stopCalls = 0
    private(set) var creationReport: TapCreationReport?
    /// What the world looked like at each disable call: (authorised, generation).
    private(set) var worldAtDisable: [(Bool, UInt64)] = []

    init(state: SuppressionState = SuppressionState(), passThrough: Bool = true, monitor: Bool = false) {
        self.state = state
        context = passThrough ? state.makePassThroughTapContext() : state.makeTapContext()
        if monitor { state.setMonitorHealthy(true) }
    }
    func now() -> UInt64 { clock }
    func advance(ms: Int) { clock += UInt64(ms) * msNs }
    func emit(_ type: UInt32 = userInputType) { _ = context.shouldDrop(typeRaw: type, nowNs: clock) }

    private func deliver(_ mode: NotifyMode, during: Bool) {
        switch mode {
        case .none: break
        case .duringCall: if during { emit() }
        case .afterCall: if !during { emit() }
        case .twice: if !during { emit(); emit() }
        case .timeoutAfter: if !during { emit(timeoutType) }
        }
    }

    func create() -> ActiveTapCreateResult {
        createCalls += 1
        guard createResult == .created else { return createResult }
        enabled = true
        let at = clock
        let out = context.performOwnerDisable(skipEnabledCheck: true, isEnabled: { self.enabled },
                                              disable: { if !self.failDisable { self.enabled = false; self.deliver(self.notifyOnInitialDisable, during: true) } }, now: { self.clock })
        deliver(notifyOnInitialDisable, during: false)
        creationReport = TapCreationReport(enabledAtCreation: true, enabledAfterDisable: out == .stillEnabled, createdAtNs: at, disabledAtNs: clock, sourceAddedAtNs: clock)
        return .created
    }
    func enableTap() -> Bool {
        enableCalls += 1
        if context.disableTransitionUnresolved(nowNs: clock) { return false }
        if failEnable { return false }
        enabled = true; return true
    }
    func disableTap() -> Bool {
        disableCalls += 1
        worldAtDisable.append((state.liveAuthorized, state.currentGeneration))
        let out = context.performOwnerDisable(isEnabled: { self.enabled },
                                              disable: { if !self.failDisable { self.enabled = false; self.deliver(self.notifyOnDisable, during: true) } }, now: { self.clock })
        if out == .disabled { deliver(notifyOnDisable, during: false) }
        return out != .stillEnabled
    }
    func tapIsEnabled() -> Bool { enabled }
    func stopTap() -> StopResult { stopCalls += 1; enabled = false; return stopResult }
}
