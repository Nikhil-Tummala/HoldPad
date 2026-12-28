import CoreGraphics
import Foundation
import PoCCore

/// Diagnostic tap for `tap-compare`. LISTEN-ONLY: macOS ignores the callback's return value for such a tap, so it can never drop, alter or delay
/// an event (and its context is pass-through-only anyway). Its mask is `TapEventFilter.mask` (pointer motion only). It exists only to follow the
/// create / disable / add-source sequence of the S0 active tap with a tap that cannot affect input. Nothing instantiates it except `tap-compare`
/// behind `--i-approve-tap-compare`.
private let compareCallback: CGEventTapCallBack = { _, type, event, info in
    guard let info else { return Unmanaged.passUnretained(event) }
    _ = TapContextHandle(OpaquePointer(info)).shouldDrop(typeRaw: type.rawValue, nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
    return Unmanaged.passUnretained(event)
}

final class ListenOnlyCompareTap: CompareTapDriving, @unchecked Sendable {
    let context: TapContextHandle
    private let lock = NSLock()                       // guards the fields below; never taken in the callback
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var observer: CFRunLoopObserver?
    private var _stamps = CompareStamps()
    private let steps: [CompareStep]
    private var worker: RunLoopWorker!

    var stamps: CompareStamps { lock.lock(); defer { lock.unlock() }; return _stamps }

    init(state: SuppressionState, setup steps: [CompareStep]) {
        self.steps = steps
        context = state.makePassThroughTapContext()
        worker = RunLoopWorker(name: "poc.tap-compare", setup: { [unowned self] rl in self.setup(rl) }, teardown: { [unowned self] in self.teardown() })
    }

    func start() -> Bool { worker.start() }
    func stopTap() -> StopResult { worker.stop() }

    func tapIsEnabled() -> Bool {
        lock.lock(); let p = port; lock.unlock()
        return p.map { CGEvent.tapIsEnabled(tap: $0) } ?? false
    }

    func perform(_ step: CompareLaterStep) -> Bool {
        lock.lock(); let p = port; lock.unlock()
        guard let p else { return false }
        switch step {
        case .disable: record(disable: true); CGEvent.tapEnable(tap: p, enable: false); return !CGEvent.tapIsEnabled(tap: p)     // true = now disabled, as requested
        case .enable: record(disable: false); CGEvent.tapEnable(tap: p, enable: true); return CGEvent.tapIsEnabled(tap: p)      // true = now enabled, as requested
        case .waitMs: return true
        }
    }

    private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    private func fail(_ what: String) { lock.lock(); _stamps.failedTransitions.append(what); lock.unlock() }
    private func record(disable: Bool) { let t = now(); lock.lock(); if disable { _stamps.disableCallsNs.append(t) } else { _stamps.enableCallsNs.append(t) }; lock.unlock() }

    // MARK: worker thread

    private func setup(_ rl: CFRunLoop) -> Bool {
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.entry.rawValue, false, 0) { [weak self] _, _ in
            guard let self else { return }
            let t = self.now(); self.lock.lock(); if self._stamps.runLoopEnteredAtNs == 0 { self._stamps.runLoopEnteredAtNs = t }; self.lock.unlock()
        }
        CFRunLoopAddObserver(rl, obs, .commonModes)
        lock.lock(); observer = obs; lock.unlock()
        for step in steps {
            switch step {
            case .create:
                guard let p = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly,
                                                eventsOfInterest: TapEventFilter.mask, callback: compareCallback, userInfo: UnsafeMutableRawPointer(context.raw)) else {
                    CFRunLoopRemoveObserver(rl, obs, .commonModes); return false
                }
                let t = now(), en = CGEvent.tapIsEnabled(tap: p)
                lock.lock(); port = p; _stamps.createdAtNs = t; _stamps.enabledAtCreation = en; lock.unlock()
            case .disable:
                lock.lock(); let p = port; lock.unlock()
                if let p {
                    record(disable: true); CGEvent.tapEnable(tap: p, enable: false)
                    if CGEvent.tapIsEnabled(tap: p) { fail("disable (setup) left the tap enabled") }
                }
            case .enable:
                lock.lock(); let p = port; lock.unlock()
                if let p {
                    record(disable: false); CGEvent.tapEnable(tap: p, enable: true)
                    if !CGEvent.tapIsEnabled(tap: p) { fail("enable (setup) left the tap disabled") }
                }
            case .addSource:
                lock.lock(); let p = port; lock.unlock()
                guard let p, let src = CFMachPortCreateRunLoopSource(nil, p, 0) else { return false }
                CFRunLoopAddSource(rl, src, .commonModes)
                let t = now(); lock.lock(); source = src; _stamps.sourceAddedAtNs = t; lock.unlock()
            case .waitMs(let ms):
                Thread.sleep(forTimeInterval: Double(ms) / 1000)
            }
        }
        return true
    }

    /// Runs on the worker thread after the run loop stopped: no callback can be running.
    private func teardown() {
        lock.lock(); let p = port, o = observer; port = nil; source = nil; observer = nil; lock.unlock()
        if let p { CGEvent.tapEnable(tap: p, enable: false); CFMachPortInvalidate(p) }
        if let o { CFRunLoopObserverInvalidate(o) }
    }
}
