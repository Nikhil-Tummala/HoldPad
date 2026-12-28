#if !HOLDPAD_MVP
import AppKit
import ApplicationServices
import Foundation
import PoCCore

func cursorClock() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

func setCursorConnected(_ connected: Bool) -> Int32 {
    CGAssociateMouseAndMouseCursorPosition(connected ? 1 : 0).rawValue
}

/// Also usable from a second Terminal. No permission prompts, disassociation, tap or injection.
func restoreCursorAssociation(approved: Bool) -> Int32 {
    guard approved else { print("NOT RUN: cursor-restore needs --i-approve-cursor-restore"); return 2 }
    let status = setCursorConnected(true)
    print("Cursor reassociation CGError=\(status). Check that the pointer moves normally.")
    return status == 0 ? 0 : 1
}

private enum PipeReadiness { case readable, waiting, closed }

private func pollLease(fd: Int32, timeoutMs: Int32) -> PipeReadiness {
    var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    let result = poll(&pollFD, 1, timeoutMs)
    if result == 0 { return .waiting }
    // EOF and errors take priority over any buffered heartbeats.
    return result == 1 && pollFD.revents == POLLIN ? .readable : .closed
}

private func sendLease(_ values: [UInt64], to writer: FileHandle) throws {
    // At most 16 bytes in a single pipe write, well below PIPE_BUF. Same executable and host byte order.
    try writer.write(contentsOf: values.withUnsafeBytes { Data($0) })
}

private func readLease(count: Int) -> [UInt64]? {
    var words = [UInt64](repeating: 0, count: count)
    let received = words.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
    return received == count * MemoryLayout<UInt64>.stride ? words : nil
}

private func ignoreSignal(_ number: Int32) -> Bool {
    var action = sigaction()
    action.__sigaction_u.__sa_handler = SIG_IGN
    return sigaction(number, &action, nil) == 0
}

/// Disposable subprocess. Only this process can disconnect. The pipe is also an early-release signal:
/// normal stop, closing the supervisor, or losing it to a crash closes the sole writer.
func runCursorAssociationWorker(approved: Bool) -> Int32 {
    var input = stat()
    guard approved, fstat(STDIN_FILENO, &input) == 0, input.st_mode & S_IFMT == S_IFIFO else { return 2 }
    guard AXIsProcessTrusted(), CGPreflightListenEventAccess() else { return 4 }
    // The supervisor handles terminal interrupts. Stay alive to restore on lease EOF, including when
    // the terminal signals the whole process group. SIGKILL is handled by the supervisor instead.
    guard ignoreSignal(SIGINT), ignoreSignal(SIGTERM), ignoreSignal(SIGHUP) else { return 5 }
    print("READY")
    guard let lease = readLease(count: 2) else { return 3 }
    let deadline = lease[0]
    var softEnd = lease[1]
    let result = CursorAssociationPulse.run(deadline: deadline, now: cursorClock,
        cancelled: {
            guard cursorClock() < softEnd else { return true }
            switch pollLease(fd: STDIN_FILENO, timeoutMs: 0) {
            case .closed: return true
            case .waiting: return false
            case .readable:
                guard let update = readLease(count: 1) else { return true }
                softEnd = update[0]
                return cursorClock() >= softEnd
            }
        }, setConnected: setCursorConnected,
        waitForRelease: { end in
            while cursorClock() < min(end, softEnd) {
                let ready = pollLease(fd: STDIN_FILENO, timeoutMs: 5)
                if ready == .waiting { continue }
                guard ready == .readable, cursorClock() < softEnd, let update = readLease(count: 1) else { break }
                softEnd = update[0]
            }
        })
    guard let disconnect = result.disconnectStatus, let before = result.disconnectedAt,
          let after = result.reconnectStartedAt, let restored = result.reconnectedAt,
          let reconnect = result.reconnectStatus else { return 3 }
    print("RESULT \(disconnect) \(before) \(after) \(restored) \(reconnect)")
    return disconnect == 0 && reconnect == 0 ? 0 : 1
}

struct CursorObservation {
    let time: UInt64
    let point: CGPoint
    let touch: CGPoint?
}

final class LatestTrackpadPoint: @unchecked Sendable {
    private let lock = NSLock()
    private var sample: (time: UInt64, point: CGPoint)?

    func observe(_ update: CaptureUpdate) {
        lock.lock(); defer { lock.unlock() }
        guard update.validity == .valid, update.touchingNow == 1,
              case .success(let frame) = update.decode, frame.contacts.count == 1,
              let contact = frame.contacts.first else { sample = nil; return }
        sample = (update.frame.hostTimeNs, CGPoint(x: Double(contact.x), y: Double(contact.y)))
    }

    func freshPoint(at time: UInt64) -> CGPoint? {
        lock.lock(); defer { lock.unlock() }
        guard let sample, time >= sample.time, time - sample.time <= 40_000_000 else { return nil }
        return sample.point
    }
}

func cursorObservation(_ touch: LatestTrackpadPoint) -> CursorObservation {
    let time = cursorClock()
    return CursorObservation(time: time, point: NSEvent.mouseLocation, touch: touch.freshPoint(at: time))
}

struct CursorMeasuredMotion {
    let inPulseSamples: Int
    let rawTravel: CGFloat
    let cursorTravel: CGFloat?
    let postPulseTravel: CGFloat?

    var hasMotionEvidence: Bool { inPulseSamples > 1 && rawTravel > 0 && (postPulseTravel ?? 0) > 0 }
}

func measureCursorPulse(_ observations: [CursorObservation], before: CursorObservation,
                        disconnectedAt: UInt64, reconnectStartedAt: UInt64, restoredAt: UInt64) -> CursorMeasuredMotion {
    let during = observations.filter { $0.time >= disconnectedAt && $0.time < reconnectStartedAt }
    let after = observations.filter { $0.time >= restoredAt }
    let points = during.compactMap(\.touch)
    let pointDistance = { (a: CGPoint, b: CGPoint) in hypot(a.x - b.x, a.y - b.y) }
    let displacement = during.map { pointDistance($0.point, before.point) }.max()
    let duringTravel = during.first.flatMap { first in during.map { pointDistance($0.point, first.point) }.max() }
    let rawTravel = zip(points, points.dropFirst()).reduce(0.0) { $0 + pointDistance($1.0, $1.1) }
    let resumedMotion = after.first.flatMap { first in after.map { pointDistance($0.point, first.point) }.max() }
    func describe(_ value: CGFloat?) -> String { value.map { String(format: "%.3f", $0) } ?? "unmeasured" }
    print("Cursor before lease (global AppKit points): \(before.point)")
    print("While disassociated: \(during.count) samples; max displacement from before lease \(describe(displacement)) pt, from first in-pulse sample \(describe(duringTravel)) pt.")
    print("  \(points.count) fresh trackpad samples, \(describe(points.count > 1 ? rawTravel : nil)) normalized units of movement.")
    if let first = after.first {
        print("First cursor sample after reconnect: \(first.point), \(Double(first.time - restoredAt) / 1e6) ms after the call returned.")
    }
    print("Cursor displacement after reconnect: \(describe(resumedMotion)) pt. Report whether the arrow stayed still and then moved normally.")
    return CursorMeasuredMotion(inPulseSamples: during.count, rawTravel: rawTravel,
                                cursorTravel: duringTravel, postPulseTravel: resumedMotion)
}

/// Shared by the terminal probe and the native lab; neither creates an active event tap.
final class CursorProbeCapture {
    let touch = LatestTrackpadPoint()
    private let capture = TouchCapture()
    private let engine = PadEngine(options: EngineOptions(echo: false, safetyEnabled: true,
        cursorAssociationProbe: true, simulateAccessibility: false))
    private let modifiers: ModifierMonitor
    private let emergency: EmergencyMonitor
    var state: SuppressionState { engine.suppression }

    init() {
        let engine = engine
        modifiers = ModifierMonitor(handler: { engine.modifier($0) },
            onTapDisabled: { _ in engine.sourceLost(.tapDisabled) }, onReenabled: { engine.requestSnapshot() })
        emergency = EmergencyMonitor(state: engine.suppression,
            onTrigger: { engine.emergencyTriggered($0) }, onTapDisabled: { _ in })
    }

    func start(finish: FinishSignal) -> Bool {
        let (rc, error) = capture.load()
        guard rc == 0 else { print("Touch framework failed (\(rc)): \(error)"); return false }
        engine.emergencyHealthProbe = { [emergency] in emergency.isEnabled }
        capture.onSleep = { [engine] in finish.fire(); engine.sleeping() }
        capture.onWake = { [engine] in engine.woke() }
        capture.installSleepWakeObservers()
        guard modifiers.start() == .ok, emergency.start() == .ok,
              !capture.start(builtInOnly: true, log: { print("[capture] \($0)") },
                  handler: { [touch, engine] in touch.observe($0); engine.touch($0) }).isEmpty else { return false }
        engine.start()
        return true
    }

    func stop() -> Bool {
        var clean = reportStop("emergency monitor", emergency.stop())
        clean = reportStop("modifier monitor", modifiers.stop()) && clean
        clean = reportStop("touch capture", capture.shutdown()) && clean
        return engine.close() && clean
    }
}

/// Owns the child handle. Wait only a short grace period for the child's reconnect; if necessary,
/// stop the sole disconnector before attempting a reconnect from this separately scheduled process.
private func stopAssociationWorker(_ worker: Process, finished: DispatchSemaphore, lease: FileHandle) -> Bool {
    do { try lease.close() } catch { print("Closing recovery pipe failed: \(error)") }
    if finished.wait(timeout: .now() + .milliseconds(75)) == .timedOut {
        if worker.isRunning, kill(worker.processIdentifier, SIGKILL) != 0 {
            let error = errno
            if error != ESRCH { print("Recovery: stopping the worker failed (errno \(error)).") }
        }
        guard finished.wait(timeout: .now() + .milliseconds(250)) == .success else {
            print("Recovery: worker exit not confirmed; a reconnect cannot rule out a late disconnect.")
            return false
        }
    }
    return true
}

func runCursorAssociationProbe(approved: Bool) -> Int32 {
    guard approved else { print("NOT RUN: cursor-association-probe needs --i-approve-cursor-association"); return 2 }
    hostEnvironment()
    guard isatty(STDIN_FILENO) == 1, AXIsProcessTrusted(), CGPreflightListenEventAccess(),
          let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
        print("NOT RUN: needs an attended foreground terminal, Accessibility and Input Monitoring. No prompts.")
        return 4
    }
    let rig = CursorProbeCapture()
    let finish = FinishSignal()
    installSignalHandlers { finish.fire() }
    let result: Int32
    if rig.start(finish: finish) {
        result = superviseCursorPulse(state: rig.state, touch: rig.touch, finish: finish, foregroundPID: front)
    } else {
        print("NOT RUN: modifiers, independent emergency monitor, or built-in touch capture could not start.")
        result = 5
    }
    return rig.stop() ? result : 1
}

private func superviseCursorPulse(state: SuppressionState, touch: LatestTrackpadPoint,
                                  finish: FinishSignal, foregroundPID: pid_t) -> Int32 {
    let worker = Process(), lease = Pipe(), output = Pipe()
    let finished = DispatchSemaphore(value: 0)
    guard let executable = Bundle.main.executableURL, ignoreSignal(SIGPIPE) else {
        print("NOT RUN: could not locate the worker or configure recovery signalling.")
        return 5
    }
    worker.executableURL = executable
    worker.arguments = ["cursor-association-worker", "--i-approve-cursor-association"]
    worker.standardInput = lease; worker.standardOutput = output
    worker.terminationHandler = { _ in finished.signal() }
    // A worker exiting while the lease is written must not terminate the recovery supervisor.
    do { try worker.run() } catch { print("NOT RUN: recovery worker could not launch: \(error)"); return 5 }

    let reader = output.fileHandleForReading, writer = lease.fileHandleForWriting
    guard pollLease(fd: reader.fileDescriptor, timeoutMs: 1_000) == .readable,
          String(decoding: reader.availableData, as: UTF8.self) == "READY\n" else {
        print("NOT RUN: worker did not report readiness. No disconnect was requested.")
        return stopAssociationWorker(worker, finished: finished, lease: writer) ? 5 : 1
    }
    let restorePreflight = setCursorConnected(true)
    print("Supervisor reconnect preflight CGError=\(restorePreflight); worker PID=\(worker.processIdentifier)")
    guard restorePreflight == 0 else {
        print("NOT RUN: supervisor could not confirm a successful reconnect call.")
        return stopAssociationWorker(worker, finished: finished, lease: writer) ? 5 : 1
    }

    print("READY — within 15 s, hold right ⌘, wait a beat, slide one finger continuously for about 2 s, then lift. One pulse only.")
    let waitUntil = cursorClock() + 15_000_000_000
    let previousGeneration = state.currentGeneration
    var generation: UInt64 = 0
    func stillAttended() -> Bool {
        !finish.isFired && !state.emergencyLatched && state.monitorHealthy &&
        NSWorkspace.shared.frontmostApplication?.processIdentifier == foregroundPID
    }
    while cursorClock() < waitUntil, stillAttended(), worker.isRunning {
        let permit = state.decideDetailed(nowNs: cursorClock())
        if permit.0.drops, permit.gen != previousGeneration { generation = permit.gen; break }
        Thread.sleep(forTimeInterval: 0.01)
    }
    guard generation != 0, stillAttended(), AXIsProcessTrusted(), CGPreflightListenEventAccess() else {
        print("INCOMPLETE: no eligible, attended claim. No disconnect was requested.")
        return stopAssociationWorker(worker, finished: finished, lease: writer) ? 3 : 1
    }

    let before = cursorObservation(touch)
    let permit = state.decideDetailed(nowNs: cursorClock())
    guard permit.0.drops, permit.gen == generation else {
        print("INCOMPLETE: claim expired before the worker could be authorised.")
        return stopAssociationWorker(worker, finished: finished, lease: writer) ? 3 : 1
    }
    let deadline = min(cursorClock() + CursorAssociationPulse.maxDurationNs, permit.start + SuppressionState.hardCapNs)
    var observations: [CursorObservation] = []
    var sentHeartbeat = permit.heartbeat
    do { try sendLease([deadline, sentHeartbeat + SuppressionState.softWindowNs], to: writer) }
    catch { print("Lease write failed: \(error)") }
    while cursorClock() < deadline, stillAttended(), worker.isRunning {
        let current = state.decideDetailed(nowNs: cursorClock())
        guard current.0.drops, current.gen == generation else { break }
        if current.heartbeat > sentHeartbeat {
            do { try sendLease([current.heartbeat + SuppressionState.softWindowNs], to: writer) }
            catch { print("Heartbeat write failed: \(error)"); break }
            sentHeartbeat = current.heartbeat
        }
        observations.append(cursorObservation(touch))
        Thread.sleep(forTimeInterval: 0.01)
    }

    let stopped = stopAssociationWorker(worker, finished: finished, lease: writer)
    let fields = stopped ? String(decoding: reader.readDataToEndOfFile(), as: UTF8.self).split(whereSeparator: \.isWhitespace) : []
    if fields.count != 6 || fields[0] != "RESULT" || fields[5] != "0" || !stopped {
        let fallback = setCursorConnected(true)
        print("Recovery: worker reconnect not confirmed (\(fields)); supervisor reconnect CGError=\(fallback).")
        print("No further pulses. If the cursor is stuck, use the prepared cursor-restore command in a second Terminal.")
        return 1
    }
    print("Worker disassociate CGError=\(fields[1]), reassociate CGError=\(fields[5]).")
    guard worker.terminationReason == .exit, worker.terminationStatus == 0, fields[1] == "0",
          let disconnected = UInt64(fields[2]), let restoring = UInt64(fields[3]),
          let restoredAt = UInt64(fields[4]), disconnected <= restoring, restoring <= restoredAt, restoredAt <= cursorClock() else { return 1 }
    observations.append(cursorObservation(touch))
    print("Reassociated — move the pointer normally now.")
    while !finish.isFired, cursorClock() - restoredAt < 1_500_000_000 {
        observations.append(cursorObservation(touch))
        Thread.sleep(forTimeInterval: 0.01)
    }
    guard measureCursorPulse(observations, before: before, disconnectedAt: disconnected,
                             reconnectStartedAt: restoring, restoredAt: restoredAt).hasMotionEvidence else {
        print("INCOMPLETE: need cursor samples, trackpad motion during the pulse, and cursor motion after reconnect.")
        return 3
    }
    print("Measurements collected. No hardware verdict without your observation of the arrow during and after the pulse.")
    return 0
}
#endif
