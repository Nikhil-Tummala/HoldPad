#if !HOLDPAD_MVP
import AppKit
import ApplicationServices
import PoCCore

@MainActor private func labHasFocus(_ window: NSWindow) -> Bool {
    CursorLabLease.acceptsFocus(caller: getpid(), frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                               active: NSApp.isActive, keyWindow: window.isKeyWindow)
}

@MainActor private func labWindow(_ title: String, _ detail: NSTextField, _ buttons: [NSButton]) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 190),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.title = title
    window.isReleasedWhenClosed = false
    let content = NSStackView(views: [detail] + buttons)
    content.orientation = .vertical
    content.alignment = .leading
    content.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
    detail.preferredMaxLayoutWidth = 500
    window.contentView = content
    window.center()
    return window
}

/// A pipe handler only transports bytes; the complete lines are consumed on the AppKit thread.
@MainActor private final class LabPipeReader {
    private let input: FileHandle
    private var buffer = Data()

    init(_ input: FileHandle, receive: @escaping @MainActor (String?) -> Void) {
        self.input = input
        input.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async {
                guard let self else { return }
                if data.isEmpty { receive(nil); return }
                self.buffer.append(data)
                while let newline = self.buffer.firstIndex(of: 10) {
                    let line = String(decoding: self.buffer[..<newline], as: UTF8.self)
                    self.buffer.removeSubrange(...newline)
                    receive(line)
                }
            }
        }
    }
}

@MainActor private final class CursorLab: NSObject, NSWindowDelegate {
    private enum Phase { case rehearsal, ready, waitingForClaim, waitingForRecovery, disconnected, measuring, done }
    private let approved: Bool
    private let unattended: Bool
    private let status = NSTextField(wrappingLabelWithString: "Checking foreground focus and existing permissions…")
    private let arm = NSButton(title: "Arm one pulse", target: nil, action: nil)
    private lazy var window = labWindow("HoldPad Cursor Lab", status, [arm])
    private let recovery = Process()
    private var writer: FileHandle?
    private var reader: LabPipeReader?
    private var phase = Phase.rehearsal
    private var rehearsalStarted = false
    private var prerequisiteDeadline = cursorClock() + 15_000_000_000
    private var rig: CursorProbeCapture?
    private let finish = FinishSignal()
    private var generation: UInt64 = 0
    private var lease: CursorLabLease?
    private var acknowledged = false
    private var disconnectedAt: UInt64 = 0
    private var reconnectStartedAt: UInt64 = 0
    private var restoredAt: UInt64 = 0
    private var baseline: CursorObservation?
    private var samples: [CursorObservation] = []

    init(approved: Bool, unattended: Bool) {
        self.approved = approved; self.unattended = unattended
        super.init()
        arm.target = self; arm.action = #selector(begin); arm.isEnabled = false
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        logRehearsalState("Starting read-only checks")
        installSignalHandlers { [finish] in finish.fire() }
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if phase == .disconnected { reconnect() }
        shutDown("Lab closed.")
        NSApp.terminate(nil)
    }

    private var permissionsOK: Bool { AXIsProcessTrusted() && CGPreflightListenEventAccess() }

    private func logRehearsalState(_ step: String) {
        print("\(step): lab PID=\(getpid()), frontmost PID=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1), active=\(NSApp.isActive), keyWindow=\(window.isKeyWindow), Accessibility=\(AXIsProcessTrusted()), Input Monitoring=\(CGPreflightListenEventAccess()).")
    }

    private func startRehearsal() {
        rehearsalStarted = true
        logRehearsalState("Lab focus verified")
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/HoldPad Cursor Recovery.app/Contents/MacOS/poc-touches")
        let commands = Pipe(), replies = Pipe()
        recovery.executableURL = helper
        recovery.arguments = ["cursor-lab-recovery"] + (approved ? ["--i-approve-cursor-lab"] : [])
        recovery.standardInput = commands; recovery.standardOutput = replies
        // A dead recovery process must not end the lab before its own reconnect attempt.
        var ignore = sigaction(); ignore.__sigaction_u.__sa_handler = SIG_IGN
        guard sigaction(SIGPIPE, &ignore, nil) == 0 else { shutDown("Cannot set up recovery pipe."); return }
        do { try recovery.run() } catch { shutDown("Cannot launch recovery: \(error)"); return }
        writer = commands.fileHandleForWriting
        reader = LabPipeReader(replies.fileHandleForReading) { [weak self] line in self?.receive(line) }
        status.stringValue = "Read-only rehearsal: select the HoldPad Cursor Recovery window if it does not come forward."
    }

    private func receive(_ line: String?) {
        switch line {
        case "READY" where phase == .rehearsal:
            // The helper emits READY only while its own PID, active state and key window are verified.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == recovery.processIdentifier else {
                shutDown("Recovery focus changed before acknowledgement. No pulse."); return
            }
            phase = .ready
            let usable = permissionsOK
            print("Read-only rehearsal: recovery focus and IPC verified (PID \(recovery.processIdentifier)); lab permissions ready=\(usable). No association calls.")
            status.stringValue = approved && usable
                ? "Recovery rehearsed. Select this Lab window and click Arm, then hold right ⌘ and slide one finger."
                : "Read-only rehearsal finished. \(usable ? "This launch cannot arm." : "Lab permissions are missing; cannot arm.")"
            if unattended { shutDown(status.stringValue, rehearsalCode: usable ? 0 : 4) }
        case "ARMED" where phase == .waitingForRecovery: acknowledged = true
        case nil where phase != .done:
            if phase == .disconnected { reconnect() }
            shutDown("Independent recovery exited. No further pulse.")
        default: break
        }
    }

    @objc private func begin() {
        guard approved, phase == .ready, labHasFocus(window), permissionsOK, recovery.isRunning else { return }
        arm.isEnabled = false
        let rig = CursorProbeCapture()
        self.rig = rig
        guard rig.start(finish: finish) else { shutDown("Touch capture or monitors could not start."); return }
        generation = rig.state.currentGeneration
        phase = .waitingForClaim
        prerequisiteDeadline = cursorClock() + 15_000_000_000
        status.stringValue = "Hold right ⌘, pause briefly, then slide one finger for about two seconds."
    }

    private func send(_ line: String) -> Bool {
        guard let writer else { return false }
        do { try writer.write(contentsOf: Data((line + "\n").utf8)); return true }
        catch { print("Recovery pipe write failed: \(error)"); return false }
    }

    private func tick() {
        guard phase != .done else { return }
        let tickTime = cursorClock()
        if phase == .rehearsal {
            if tickTime >= prerequisiteDeadline {
                logRehearsalState("Rehearsal timed out")
                shutDown("Read-only rehearsal could not prove both foreground processes. No pulse.")
            }
            else if !rehearsalStarted, labHasFocus(window) { startRehearsal() }
            return
        }
        if phase == .ready {
            arm.isEnabled = approved && labHasFocus(window) && permissionsOK && recovery.isRunning
            return
        }
        guard let rig else { return }
        if phase == .measuring {
            samples.append(cursorObservation(rig.touch))
            if tickTime - restoredAt >= 1_500_000_000 {
                if let baseline {
                    let motion = measureCursorPulse(samples, before: baseline, disconnectedAt: disconnectedAt,
                                                   reconnectStartedAt: reconnectStartedAt, restoredAt: restoredAt)
                    if let displacement = motion.cursorTravel, displacement > 1 {
                        shutDown("FAILED: cursor moved during the pulse.")
                    } else if motion.hasMotionEvidence {
                        shutDown("Screen samples within 1 point. Report what you saw; no automatic hardware pass.")
                    } else { shutDown("INCOMPLETE: not enough cursor and touch motion samples.") }
                }
            }
            return
        }
        let eligible = labHasFocus(window) && permissionsOK && !finish.isFired && recovery.isRunning && rig.state.monitorHealthy
        let now = cursorClock()
        let permit = rig.state.decideDetailed(nowNs: now)
        if phase == .waitingForClaim {
            if !eligible || now >= prerequisiteDeadline { shutDown("Arm expired or focus, permissions, or monitor lost. No pulse."); return }
            guard permit.0.drops, permit.gen != generation else { return }
            let hard = min(now + CursorAssociationPulse.maxDurationNs, permit.start + SuppressionState.hardCapNs)
            let soft = permit.heartbeat + SuppressionState.softWindowNs
            guard let initial = CursorLabLease(now: now, deadline: hard, softDeadline: soft), send("arm \(hard) \(soft)") else {
                shutDown("Recovery could not be armed. No pulse."); return
            }
            lease = initial; generation = permit.gen; phase = .waitingForRecovery
            return
        }
        guard let lease else { return }
        if !eligible || !permit.0.drops || generation != permit.gen || !lease.permits(at: now)
            || min(lease.deadline, lease.softDeadline) - now <= 25_000_000 {
            if phase == .disconnected { reconnect() }
            else { _ = send("released"); shutDown("Claim ended before disconnect. No pulse.") }
            return
        }
        let soft = permit.heartbeat + SuppressionState.softWindowNs
        if soft > lease.softDeadline {
            guard self.lease?.renew(now: now, until: soft) == true, send("beat \(soft)") else {
                if phase == .disconnected { reconnect() } else { shutDown("Recovery lease could not be renewed. No pulse.") }
                return
            }
        }
        if phase == .waitingForRecovery, acknowledged {
            baseline = cursorObservation(rig.touch)
            let frontmost = labHasFocus(window)
            let recheckedAt = cursorClock()
            let fresh = rig.state.decideDetailed(nowNs: recheckedAt)
            guard frontmost, self.lease?.permits(at: recheckedAt) == true,
                  fresh.0.drops, fresh.gen == generation, !finish.isFired else { _ = send("released"); shutDown("Focus or claim changed. No pulse."); return }
            phase = .disconnected
            let result = setCursorConnected(false)
            disconnectedAt = cursorClock()
            print("Lab PID \(getpid()) disassociate CGError=\(result).")
            if result != 0 { reconnect(); shutDown("Disassociation call failed; no pass.") }
        }
        if phase == .disconnected { samples.append(cursorObservation(rig.touch)) }
    }

    private func reconnect() {
        reconnectStartedAt = cursorClock()
        let frontmostBeforeCall = labHasFocus(window)
        let result = setCursorConnected(true)
        restoredAt = cursorClock()
        print("Lab reassociate CGError=\(result).")
        guard result == 0, frontmostBeforeCall, labHasFocus(window) else {
            shutDown("Foreground reconnect not confirmed. Select HoldPad Cursor Recovery by keyboard if needed."); return
        }
        if let rig { samples.append(cursorObservation(rig.touch)) }
        _ = send("released")
        phase = .measuring
        status.stringValue = "Move the pointer normally now."
    }

    private func shutDown(_ message: String, rehearsalCode: Int32 = 4) {
        phase = .done
        status.stringValue = message; arm.isEnabled = false
        print(message)
        if let writer { do { try writer.close() } catch { print("Close recovery pipe: \(error)") }; self.writer = nil }
        if let rig, !rig.stop() { print("Capture/monitor shutdown was not clean.") }
        rig = nil
        if unattended { exit(rehearsalCode) }
    }
}

/// Separate AppKit process. It never disconnects the pointer and only restores for an acknowledged live lease.
@MainActor private final class CursorLabRecovery {
    private let approved: Bool
    private let parent = getppid()
    private let status = NSTextField(wrappingLabelWithString: "Select this window to rehearse recovery focus. No cursor calls during rehearsal.")
    private lazy var window = labWindow("HoldPad Cursor Recovery", status, [])
    private var reader: LabPipeReader?
    private var ready = false
    private var consumed = false
    private var lease: CursorLabLease?
    private var recovering = false
    private var raisedAfterExit = false
    private var stoppedCaller = false

    init(approved: Bool) {
        self.approved = approved
        window.setFrameOrigin(NSPoint(x: window.frame.minX + 80, y: window.frame.minY - 70))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        reader = LabPipeReader(.standardInput) { [weak self] line in self?.receive(line) }
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func receive(_ line: String?) {
        guard !recovering else { return }
        guard let line else {
            if lease != nil { recover() } else { NSApp.terminate(nil) }
            return
        }
        let fields = line.split(separator: " ")
        switch fields.first {
        case "arm" where approved && ready && !consumed && getppid() == parent && fields.count == 3:
            guard AXIsProcessTrusted(), let hard = UInt64(fields[1]), let soft = UInt64(fields[2]),
                  let initial = CursorLabLease(now: cursorClock(), deadline: hard, softDeadline: soft) else { return }
            lease = initial; consumed = true
            print("ARMED")
        case "beat" where lease != nil && fields.count == 2:
            guard let soft = UInt64(fields[1]), lease?.renew(now: cursorClock(), until: soft) == true else { recover(); return }
        case "released" where fields.count == 1: lease = nil
        default: break
        }
    }

    private func tick() {
        if !ready, labHasFocus(window) {
            let ax = AXIsProcessTrusted()
            fputs("Recovery focus verified: caller=\(getpid()), active=true, keyWindow=true, Accessibility=\(ax).\n", stderr)
            // The API's TCC requirements are undocumented. A known recovery permission denial keeps the live control locked.
            if ax { ready = true; print("READY"); status.stringValue = "Recovery focus verified. Return to the Lab window." }
            else { status.stringValue = "Recovery Accessibility is missing. Live cursor control remains locked."; exit(4) }
        }
        if let lease, !lease.permits(at: cursorClock()) { recover() }
        // Confirm that the sole disconnector is no longer our parent before a recovery call.
        guard recovering, !stoppedCaller, getppid() != parent else { return }
        if !raisedAfterExit, !labHasFocus(window) {
            raisedAfterExit = true
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        guard labHasFocus(window) else { return }
        stoppedCaller = true
        let result = setCursorConnected(true)
        fputs("Independent recovery reassociate CGError=\(result), foreground PID=\(getpid()).\n", stderr)
        status.stringValue = "Reconnect returned \(result). Verify that the pointer moves."
    }

    private func recover() {
        guard approved, lease != nil, !recovering else { return }
        recovering = true; lease = nil
        if getppid() == parent, kill(parent, SIGKILL) != 0 {
            fputs("Recovery could not stop its caller (errno \(errno)). A late disconnect cannot be ruled out.\n", stderr)
        }
        status.stringValue = "Recovery requested. Select this window using the keyboard if it is not frontmost."
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

@MainActor func runCursorLab(approved: Bool, unattended: Bool, recovery: Bool) -> Never {
    let expectedBundleID = recovery ? "org.holdpad.cursor-lab.recovery" : "org.holdpad.cursor-lab"
    guard Bundle.main.bundleIdentifier == expectedBundleID else {
        print("NOT RUN: launch the native \(expectedBundleID) bundle (got \(Bundle.main.bundleIdentifier ?? "unbundled")).")
        exit(2)
    }
    guard !recovery || getppid() > 1 && isatty(STDIN_FILENO) == 0 else { exit(2) }
    let app = NSApplication.shared
    guard app.activationPolicy() == .regular || app.setActivationPolicy(.regular) else {
        print("NOT RUN: macOS refused regular AppKit activation policy in this GUI session.")
        exit(2)
    }
    if recovery {
        let app = CursorLabRecovery(approved: approved)
        withExtendedLifetime(app) { NSApp.run() }
    } else {
        // An unattended invocation is always read-only, even if the approval flag was supplied.
        let app = CursorLab(approved: approved && !unattended, unattended: unattended)
        withExtendedLifetime(app) { NSApp.run() }
    }
    exit(0)
}
#endif
