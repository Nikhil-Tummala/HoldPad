import AppKit
import CMultitouchShim
import Foundation
import HoldPadCore

package struct DeviceDescription: Sendable {
    package var index: Int
    package var isBuiltIn: Bool?
    package var deviceID: UInt64?
    package var familyID: Int?
    package var surface: (Int, Int)?
    package var sensors: (rows: Int, cols: Int)?
    package var isRunning: Bool?
}

/// One frame after decoding and tracking, delivered on the consumer thread.
package struct CaptureUpdate: Sendable {
    package var frame: RawFrame
    package var decode: Result<DecodedFrame, DecodeFailure>
    package var events: [TouchEvent]
    package var touchingNow: Int          // fingers touching on this device after this frame
    package var newAnomalies: Int
    /// ONLY a `.valid` frame may renew a heartbeat or sustain a claim.
    package var validity: FrameValidity
}

/// ABI evidence gathered the first time each contact count is seen.
package struct AbiSample: Sendable {
    package var contacts: Int
    package var boundBytes: Int
    package var boundKind: Int
    package var copiedBytes: Int
    package var decodedStride: Int?
    package var strideEstablished: Bool
    package var failure: String?
}

/// Wraps the C shim: owns the consumer thread, tracker and stride knowledge.
///
/// Thread ownership:
///  * Controlling thread (the command thread): load / enumerate / start / pause / resume / shutdown.
///  * Consumer thread (`consume`): pops frames, decodes, tracks, calls `handler`. Owns `tracker` and `stride`.
///  * Sleep/wake notifications arrive on the main thread and call pause/resume, serialised by `controlLock`.
package final class TouchCapture: @unchecked Sendable {
    package init() {}
    private let controlLock = NSLock()
    private let stateLock = NSLock()           // guards values read from other threads (report data)
    private var tracker = TouchTracker()       // consumer thread only
    private var stride: Int?                   // consumer thread only
    private var consumer: Thread?
    private var running = false
    private var handler: (@Sendable (CaptureUpdate) -> Void)?
    private var selectedIndices: [Int] = []
    private var builtInOnly = true
    private var sleeping = false
    private var everStarted = false
    private var _shutdownResult: StopResult?
    private var workspaceObservers: [NSObjectProtocol] = []
    private let gate = CallbackGate()             // consumer-thread handler calls run inside this; shutdown waits on it
    private let consumerDone = DispatchSemaphore(value: 0)
    /// Set once before `start`; invoked on the main thread after devices were stopped for sleep / restarted after wake.
    package var onSleep: (@Sendable () -> Void)?
    package var onWake: (@Sendable () -> Void)?

    private var _abi: [Int: AbiSample] = [:]
    private var _decodeFailures = 0
    private var _lastFailure: String?
    private var _framesDecoded = 0
    private var _establishedStride: Int?
    private var _touchingByDevice: [Int: Int] = [:]
    private var _log: (@Sendable (String) -> Void)?
    private var _resetRequested = false

    // MARK: control

    package func load() -> (code: Int32, error: String) {
        let rc = hp_mt_load()
        return (rc, String(cString: hp_mt_load_error()))
    }

    package func symbolReport() -> [(name: String, present: Bool, required: Bool)] {
        (0..<hp_mt_symbol_count()).map { i in
            (String(cString: hp_mt_symbol_name(i)), hp_mt_symbol_present(i) == 1, hp_mt_symbol_required(i) == 1)
        }
    }

    package func enumerate() -> [DeviceDescription] {
        var infos = [HPDeviceInfo](repeating: HPDeviceInfo(), count: Int(HP_MAX_DEVICES))
        let n = Int(hp_mt_enumerate(&infos, Int32(HP_MAX_DEVICES)))
        guard n > 0 else { return [] }
        return infos.prefix(n).map { d in
            DeviceDescription(
                index: Int(d.index),
                isBuiltIn: d.isBuiltIn < 0 ? nil : d.isBuiltIn == 1,
                deviceID: d.hasDeviceID == 1 ? d.deviceID : nil,
                familyID: d.familyID < 0 ? nil : Int(d.familyID),
                surface: d.surfaceWidth < 0 ? nil : (Int(d.surfaceWidth), Int(d.surfaceHeight)),
                sensors: d.sensorRows < 0 ? nil : (Int(d.sensorRows), Int(d.sensorCols)),
                isRunning: d.isRunning < 0 ? nil : d.isRunning == 1)
        }
    }

    /// Starts capture on the built-in device (default) or all devices. Returns the started indices.
    @discardableResult
    package func start(builtInOnly: Bool, log: @escaping @Sendable (String) -> Void,
               handler: @escaping @Sendable (CaptureUpdate) -> Void) -> [Int] {
        controlLock.lock(); defer { controlLock.unlock() }
        guard !everStarted, hp_mt_prepare_stream() else { return [] } // one consumer for this instance
        everStarted = true
        self.handler = handler
        self._log = log
        self.builtInOnly = builtInOnly
        let started = startLocked()
        if !running {
            running = true
            let t = Thread { [weak self] in self?.consume(); self?.consumerDone.signal() }
            t.name = "holdpad.touch-consumer"
            t.qualityOfService = .userInteractive
            consumer = t
            t.start()
        }
        return started
    }

    private func startLocked() -> [Int] {
        let devices = enumerate()
        var started: [Int] = []
        for d in devices where !builtInOnly || d.isBuiltIn == true {
            if hp_mt_start(Int32(d.index)) == 0 { started.append(d.index) }
        }
        selectedIndices = started
        return started
    }

    package func installSleepWakeObservers() {
        controlLock.lock(); defer { controlLock.unlock() }
        guard workspaceObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.pauseForSleep() },
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.resumeAfterWake() }
        ]
    }

    func pauseForSleep() {
        controlLock.lock(); defer { controlLock.unlock() }
        guard running, !sleeping else { return }
        sleeping = true
        let drained = hp_mt_stop_all(1000)
        _log?("SLEEP: stopped devices (callbacks drained: \(drained))")
        onSleep?()
    }

    func resumeAfterWake() {
        controlLock.lock(); defer { controlLock.unlock() }
        guard running, sleeping else { return }
        sleeping = false
        stateLock.lock(); _resetRequested = true; stateLock.unlock()   // tracker is consumer-owned: ask it to reset
        let started = startLocked()
        _log?("WAKE: restarted devices \(started)")
        onWake?()
    }

    /// Idempotent. Stops delivery, tears down the device callbacks, joins the consumer thread. The RESULT MUST BE CHECKED: `.timedOut`
    /// means the handler is still running; nothing it touches has been released (the C shim leaks its device list rather than free
    /// it under a running callback).
    @discardableResult
    package func shutdown() -> StopResult {
        controlLock.lock()
        let observers = workspaceObservers
        workspaceObservers.removeAll()
        defer {
            controlLock.unlock()
            if !observers.isEmpty { observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) } }
        }
        guard running else {
            if let r = _shutdownResult { return r }
            let result: StopResult = hp_mt_shutdown() ? .clean : .timedOut
            _shutdownResult = result
            return result
        }
        running = false
        let onConsumer = Thread.current === consumer
        // 1) stop delivering to the handler and wait for a call in flight; 2) tear down the device callbacks;
        // 3) wait for the consumer thread to exit. `handler` itself is never mutated after start (no data race).
        let drained = gate.closeAndWait()
        let callbacksStopped = hp_mt_shutdown()      // also wakes the consumer with -1
        let joined = onConsumer ? false : consumerDone.wait(timeout: .now() + 2) == .success
        let result: StopResult = onConsumer ? .cleanupDeferred : ((drained && joined && callbacksStopped) ? .clean : .timedOut)
        _shutdownResult = result
        return result
    }

    // MARK: consumer

    private func consume() {
        var frame = HPFrame()
        while true {
            let rc = hp_mt_pop_frame(&frame, -1) // sleep until a frame or shutdown; no idle polling
            if rc < 0 { return }
            if rc == 0 { continue }
            stateLock.lock(); let reset = _resetRequested; _resetRequested = false; stateLock.unlock()
            if reset { tracker.reset() }
            let raw = RawFrame(
                deviceID: frame.deviceID, deviceIndex: Int(frame.deviceIndex), numTouches: Int(frame.numTouches),
                frameNumber: frame.frameNumber, timestamp: frame.timestamp, hostTimeNs: frame.hostTimeNs,
                boundBytes: Int(frame.boundBytes), boundKind: Int(frame.boundKind), flags: frame.flags,
                raw: withUnsafeBytes(of: &frame.raw) { Array($0.prefix(Int(frame.copiedBytes))) })
            let decode = TouchDecoder.decode(raw, strideHint: stride)

            var events: [TouchEvent] = []
            var newAnomalies = 0
            var trackerAnomalies = 0
            var touching = 0
            if case .success(let d) = decode {
                if d.strideEstablished, stride == nil {
                    stride = d.stride
                    stateLock.lock(); _establishedStride = d.stride; stateLock.unlock()
                }
                let before = tracker.anomalies.count
                events = tracker.update(device: raw.deviceIndex, timestamp: raw.timestamp, contacts: d.contacts)
                trackerAnomalies = tracker.anomalies.count - before
                newAnomalies = trackerAnomalies + d.issues.count
                touching = tracker.touchingCount(device: raw.deviceIndex)
            }
            let validity = FrameValidity.evaluate(decode: decode, trackerAnomalies: trackerAnomalies)
            if !validity.isValid {
                // Contact data cannot be trusted: forget the tracker state (fingers still down re-appear as mid-touch joins) and
                // hand over NO events, so nothing derived from this frame can reach the model.
                tracker.reset()
                events = []
                touching = 0
            }
            record(raw: raw, decode: decode, touching: touching)
            let update = CaptureUpdate(frame: raw, decode: decode, events: events, touchingNow: touching, newAnomalies: newAnomalies, validity: validity)
            if let h = handler { gate.run { h(update) } }
        }
    }

    private func record(raw: RawFrame, decode: Result<DecodedFrame, DecodeFailure>, touching: Int) {
        stateLock.lock(); defer { stateLock.unlock() }
        _touchingByDevice[raw.deviceIndex] = touching
        switch decode {
        case .success(let d):
            _framesDecoded += 1
            if raw.numTouches > 0, _abi[raw.numTouches] == nil {
                _abi[raw.numTouches] = AbiSample(contacts: raw.numTouches, boundBytes: raw.boundBytes, boundKind: raw.boundKind,
                                                 copiedBytes: raw.raw.count, decodedStride: d.stride,
                                                 strideEstablished: d.strideEstablished, failure: nil)
            }
        case .failure(let f):
            _decodeFailures += 1
            _lastFailure = "\(f)"
            if raw.numTouches > 0, _abi[raw.numTouches] == nil {
                _abi[raw.numTouches] = AbiSample(contacts: raw.numTouches, boundBytes: raw.boundBytes, boundKind: raw.boundKind,
                                                 copiedBytes: raw.raw.count, decodedStride: nil, strideEstablished: false, failure: "\(f)")
            }
        }
    }

    // MARK: report data

    package var abiSamples: [AbiSample] { stateLock.lock(); defer { stateLock.unlock() }; return _abi.values.sorted { $0.contacts < $1.contacts } }
    package var decodeFailures: Int { stateLock.lock(); defer { stateLock.unlock() }; return _decodeFailures }
    package var lastFailure: String? { stateLock.lock(); defer { stateLock.unlock() }; return _lastFailure }
    package var framesDecoded: Int { stateLock.lock(); defer { stateLock.unlock() }; return _framesDecoded }
    package var establishedStride: Int? { stateLock.lock(); defer { stateLock.unlock() }; return _establishedStride }
    package var totalTouchingNow: Int { stateLock.lock(); defer { stateLock.unlock() }; return _touchingByDevice.values.reduce(0, +) }

    package func counters() -> HPCounters { var c = HPCounters(); hp_mt_counters(&c); return c }
}
