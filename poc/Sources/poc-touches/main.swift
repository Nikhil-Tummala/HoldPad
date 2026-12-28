// poc-touches — Phase 4A read-only multitouch diagnostic.
//
// Does NOT: suppress input, post synthetic events, change volume/brightness, record keystrokes, touch the network,
// or write touch data to disk. Prints only: device id, timestamp, contact id, normalized x/y, state.
//
//   poc-touches probe                     load framework, check symbols, list devices (no callbacks)
//   poc-touches capture [--seconds N] [--verbose] [--hexdump N] [--all-devices]
//   poc-touches guided  [--all-devices]   scripted hardware validation with automatic checks

import AppKit
import ApplicationServices
import CMultitouchShim
import Foundation
import PoCCore

setvbuf(stdout, nil, _IOLBF, 0)

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? (Bundle.main.bundleIdentifier == "org.holdpad.cursor-lab" ? "cursor-lab" : "help")
let flags = Set(args.dropFirst().filter { $0.hasPrefix("--") })
func value(after flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func usage() -> Never {
    print("""
    usage: poc-touches probe
           poc-touches capture [--seconds N] [--verbose] [--hexdump N] [--all-devices]
           poc-touches suppress-dry [--seconds N] [--no-emergency] [--stall-after-claim MS]   (4C-0) DRY RUN of the safety stack: NO tap, NO suppression
           poc-touches suppress-dry --guided [--only id1,id2]                                (4C-0) GUIDED dry run: Return to start / Return to stop each step
           poc-touches suppress-dry --self-test                                              (4C-0) real-time self-test; needs no permission or input
           poc-touches latency-probe [--seconds N]                                            READ-ONLY callback-delivery measurements (see docs)
           poc-touches active-tap-s0 --i-approve-s0 [--hold-seconds N]                       (4C-1) S0 lifecycle test; creates an ACTIVE tap DISABLED, never enables it
           poc-touches active-tap-s1 --i-approve-s1 [--cycles N]                             (4C-1) S1: ENABLES the active tap with a pass-through-only callback (cannot drop/modify/inject)
           poc-touches suppress-live --i-approve-s2 [--guided] [--seconds N]                 (4C-1) S2…S7: REAL SUPPRESSION of pointer motion (full safety stack)
           poc-touches cursor-association-probe --i-approve-cursor-association              (4C) One attended cursor-disassociation pulse (at most one second requested)
           poc-touches cursor-restore --i-approve-cursor-restore                            (4C) Reassociate the cursor, for recovery only
           poc-touches tap-compare --i-approve-tap-compare                                   (4C-1) diagnostic with LISTEN-ONLY taps only (cannot drop or change input)
           poc-touches monitor-stress [--cycles N] [--emergency]                             start/stop stress of the listen-only taps
           poc-touches mods    [--seconds N]                      (4B) modifier-key diagnostic (needs Input Monitoring)
           poc-touches pad     [--bottom] [--seconds N]           (4B) live trigger+zone view, read-only
           poc-touches padtest [--bottom] [--only id1,id2]        (4B) guided modifier/zone validation
           poc-touches controls-status                          (4D) read-only volume and brightness capability check
           poc-touches controls --i-approve-4d [--seconds N] [--sensitivity N] [--reverse] [--trigger right-command|left-command]
           poc-touches guided  [--all-devices] [--only id1,id2]   (ids: baseline center-wander edge-left edge-right edge-top edge-bottom
                               center-horizontal center-vertical two-fingers three-fingers four-fingers five-fingers tap-cycles pressure-probe)
    Read-only diagnostic. Press Ctrl-C to stop at any time; it releases the multitouch devices cleanly.
    """)
    exit(2)
}

func hostEnvironment() {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    print("host: macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)  (\(ProcessInfo.processInfo.operatingSystemVersionString))")
    var sz = 0; sysctlbyname("hw.machine", nil, &sz, nil, 0)
    var m = [CChar](repeating: 0, count: max(sz, 1)); sysctlbyname("hw.machine", &m, &sz, nil, 0)
    let arch = String(decoding: m.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    print("arch: \(arch)   pid: \(getpid())")
}

func printDevices(_ devices: [DeviceDescription]) {
    if devices.isEmpty { print("devices: none reported") }
    for d in devices {
        let id = d.deviceID.map { String($0) } ?? "?"
        let s = d.surface.map { "\($0.0)x\($0.1)" } ?? "?"
        let g = d.sensors.map { "\($0.rows)x\($0.cols)" } ?? "?"
        print("device[\(d.index)] builtIn=\(d.isBuiltIn.map(String.init) ?? "?") id=\(id) family=\(d.familyID.map(String.init) ?? "?") surface=\(s) sensorGrid=\(g) running=\(d.isRunning.map(String.init) ?? "?")")
    }
}

func printAbiSummary(_ capture: TouchCapture) {
    print("--- ABI evidence (first frame seen for each contact count)")
    let samples = capture.abiSamples
    if samples.isEmpty { print("  no frames with contacts were seen") }
    for s in samples {
        let kind = ["none", "malloc_size", "vm_region"][min(s.boundKind, 2)]
        let stride = s.decodedStride.map(String.init) ?? "—"
        let est = s.strideEstablished ? "ESTABLISHED" : "provisional"
        print("  contacts=\(s.contacts) bound=\(s.boundBytes)B(\(kind)) copied=\(s.copiedBytes)B stride=\(stride) \(est)\(s.failure.map { " FAILURE: \($0)" } ?? "")")
    }
    print("  established record stride: \(capture.establishedStride.map(String.init) ?? "NOT ESTABLISHED (need a frame with ≥2 contacts)")")
}

func printCounters(_ capture: TouchCapture) {
    let c = capture.counters()
    print("--- counters: callbacks=\(c.received) ringDropped=\(c.dropped) oversize=\(c.oversize) unbounded=\(c.unbounded) unknownDevice=\(c.unknownDevice) maxInFlight=\(c.maxInFlight) decoded=\(capture.framesDecoded) decodeFailures=\(capture.decodeFailures)")
    if let f = capture.lastFailure { print("    last decode failure: \(f)") }
}

// MARK: - probe

func runProbe() -> Int32 {
    hostEnvironment()
    // Read-only permission state. For a CLI this reflects the *responsible process* (the terminal), not this binary.
    print("permission state as seen by this process (prompts suppressed): accessibility=\(AXIsProcessTrusted()) inputMonitoring=\(CGPreflightListenEventAccess()) postEvent=\(CGPreflightPostEventAccess())")
    let capture = TouchCapture()
    let (rc, err) = capture.load()
    print("framework load: \(rc == 0 ? "OK" : "FAILED (\(rc)): \(err)")")
    for s in capture.symbolReport() {
        print("  symbol \(s.name): \(s.present ? "present" : "MISSING")\(s.required ? " (required)" : " (optional)")")
    }
    guard rc == 0 else { return 1 }
    let devices = capture.enumerate()
    printDevices(devices)
    reportStop("touch capture", capture.shutdown())
    print("probe finished: no callbacks were registered, nothing was started.")
    return devices.contains { $0.isBuiltIn == true } ? 0 : 3
}

// MARK: - capture

func runCapture(seconds: Double?, verbose: Bool, hexdump: Int, allDevices: Bool) -> Int32 {
    hostEnvironment()
    let capture = TouchCapture()
    let (rc, err) = capture.load()
    guard rc == 0 else { print("framework load FAILED (\(rc)): \(err)"); return 1 }

    let startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    let t: @Sendable (UInt64) -> String = { ns in String(format: "%8.3f", Double(ns &- startNs) / 1e9) }
    let log: @Sendable (String) -> Void = { print("[note] \($0)") }

    let hexBudget = HexBudget(hexdump)
    let lastMovePrint = LastPrint()
    capture.installSleepWakeObservers()
    let started = capture.start(builtInOnly: !allDevices, log: log) { u in
        let tt = t(u.frame.hostTimeNs)
        switch u.decode {
        case .failure(let f):
            print("[\(tt)] dev\(u.frame.deviceIndex) DECODE FAILURE n=\(u.frame.numTouches) bound=\(u.frame.boundBytes) \(f)")
        case .success(let d):
            if verbose {
                let cs = d.contacts.map { "id\($0.identifier)/s\($0.stateRaw)/(\(String(format: "%.3f", $0.x)),\(String(format: "%.3f", $0.y)))" }.joined(separator: " ")
                print("[\(tt)] dev\(u.frame.deviceIndex) frame=\(u.frame.frameNumber) n=\(d.contacts.count) touching=\(u.touchingNow) \(cs)")
            }
            if hexBudget.take(), !d.contacts.isEmpty {
                let bytes = u.frame.raw.prefix(d.stride * d.contacts.count)
                print("[hexdump] n=\(d.contacts.count) stride=\(d.stride) established=\(d.strideEstablished) bytes=\(bytes.count)")
                print(hex(Array(bytes), stride: d.stride))
            }
            for e in u.events {
                switch e.kind {
                case .down: print("[\(tt)] dev\(e.deviceIndex) DOWN id=\(e.identifier) x=\(String(format: "%.3f", e.x)) y=\(String(format: "%.3f", e.y))  touching=\(u.touchingNow)")
                case .up(let r): print("[\(tt)] dev\(e.deviceIndex) UP   id=\(e.identifier) x=\(String(format: "%.3f", e.x)) y=\(String(format: "%.3f", e.y))  touching=\(u.touchingNow)\(r == .vanished ? " (vanished)" : "")")
                case .move:
                    if !verbose, lastMovePrint.shouldPrint(key: Int(e.identifier) &+ e.deviceIndex &* 1000, now: u.frame.hostTimeNs) {
                        print("[\(tt)] dev\(e.deviceIndex) move id=\(e.identifier) x=\(String(format: "%.3f", e.x)) y=\(String(format: "%.3f", e.y))")
                    }
                }
            }
            if u.newAnomalies > 0 { print("[\(tt)] ANOMALY ×\(u.newAnomalies) issues=\(d.issues)") }
        }
    }
    print("capturing on device indices \(started) — read-only. Ctrl-C to stop\(seconds.map { " (auto-stop after \($0) s)" } ?? "").")
    if started.isEmpty { print("no device started"); reportStop("touch capture", capture.shutdown()); return 3 }

    let finish = FinishSignal()
    installSignalHandlers { finish.fire() }
    if let seconds { DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish.fire() } }
    finish.wait()

    let stopped = reportStop("touch capture", capture.shutdown())
    print("\n=== capture ended; devices \(stopped ? "released" : "NOT confirmed released (see warning)") ===")
    printCounters(capture)
    printAbiSummary(capture)
    return stopped ? 0 : 6
}

// MARK: - dispatch

#if HOLDPAD_MVP
HoldPadApp.main()
#else
switch command {
case "probe":
    exit(runProbe())

case "controls-status":
    exit(runSliderStatus())

case "controls":
    guard let seconds = Double(value(after: "--seconds") ?? "120"),
          let sensitivity = Double(value(after: "--sensitivity") ?? "1.5"),
          let tuning = SliderTuning(sensitivity: sensitivity, reversed: flags.contains("--reverse")),
          (!flags.contains("--seconds") || value(after: "--seconds") != nil),
          (!flags.contains("--sensitivity") || value(after: "--sensitivity") != nil),
          (!flags.contains("--trigger") || value(after: "--trigger") != nil) else {
        print("Use --seconds 10…180, --sensitivity 0.25…4, or --trigger right-command|left-command."); exit(2)
    }
    let trigger: ModifierKey
    switch value(after: "--trigger") ?? "right-command" {
    case "right-command": trigger = .rightCommand
    case "left-command": trigger = .leftCommand
    default: print("Use --trigger right-command or left-command."); exit(2)
    }
    Thread.detachNewThread { exit(runSliders(approved: flags.contains("--i-approve-4d"), tuning: tuning, trigger: trigger, seconds: seconds)) }
    RunLoop.main.run()

case "suppress-dry":
    if flags.contains("--self-test") { exit(runSuppressSelfTest()) }
    if flags.contains("--guided") {
        Thread.detachNewThread {
            exit(runSuppressDryGuided(withBottom: flags.contains("--bottom"), allDevices: flags.contains("--all-devices"),
                                      only: value(after: "--only").map { $0.split(separator: ",").map(String.init) }))
        }
        RunLoop.main.run()
    }
    Thread.detachNewThread {
        exit(runSuppressDry(seconds: value(after: "--seconds").flatMap(Double.init), withBottom: flags.contains("--bottom"),
                            emergency: !flags.contains("--no-emergency"), stallMs: value(after: "--stall-after-claim").flatMap(Int.init) ?? 0,
                            allDevices: flags.contains("--all-devices")))
    }
    RunLoop.main.run()

case "active-tap-s0":
    // Phase 4C-1 test S0. Creates the active tap DISABLED, never enables it, never suppresses anything. Needs `--i-approve-s0`.
    Thread.detachNewThread { exit(runActiveTapS0(approved: flags.contains("--i-approve-s0"), holdSeconds: value(after: "--hold-seconds").flatMap(Double.init) ?? 10)) }
    RunLoop.main.run()

case "suppress-live":
    // Phase 4C-1 S2…S7: REAL suppression of pointer motion with the full safety stack. Needs `--i-approve-s2`.
    Thread.detachNewThread {
        let guided = flags.contains("--guided")
        exit(runSuppressLive(approved: flags.contains("--i-approve-s2"), seconds: value(after: "--seconds").flatMap(Double.init) ?? (guided ? 180 : 90), guided: guided))
    }
    RunLoop.main.run()

case "cursor-association-probe":
    Thread.detachNewThread { exit(runCursorAssociationProbe(approved: flags.contains("--i-approve-cursor-association"))) }
    RunLoop.main.run()

case "cursor-association-worker":
    exit(runCursorAssociationWorker(approved: flags.contains("--i-approve-cursor-association")))

case "cursor-restore":
    exit(restoreCursorAssociation(approved: flags.contains("--i-approve-cursor-restore")))

case "cursor-lab", "cursor-lab-recovery":
    runCursorLab(approved: flags.contains("--i-approve-cursor-lab"), unattended: flags.contains("--quit-after-rehearsal"),
                 recovery: command == "cursor-lab-recovery")

case "active-tap-s1":
    // Phase 4C-1 test S1. ENABLES the active tap for short windows with a pass-through-only context (cannot drop, modify or inject). Needs `--i-approve-s1`.
    Thread.detachNewThread { exit(runActiveTapS1(approved: flags.contains("--i-approve-s1"), cycles: value(after: "--cycles").flatMap(Int.init) ?? 3)) }
    RunLoop.main.run()

case "tap-compare":
    // Diagnostic: LISTEN-ONLY taps only (cannot drop or change input). Needs `--i-approve-tap-compare`.
    Thread.detachNewThread { exit(runTapCompare(approved: flags.contains("--i-approve-tap-compare"))) }
    RunLoop.main.run()

case "latency-probe":
    Thread.detachNewThread { exit(runLatencyProbe(seconds: value(after: "--seconds").flatMap(Double.init) ?? 20)) }
    RunLoop.main.run()

case "monitor-stress":
    exit(runMonitorStress(cycles: value(after: "--cycles").flatMap(Int.init) ?? 300, includeEmergency: flags.contains("--emergency")))

case "capture", "guided", "mods", "pad", "padtest":
    // Worker thread runs the command; the main thread runs the run loop so NSWorkspace sleep/wake
    // notifications and signal sources are delivered.
    Thread.detachNewThread {
        let code: Int32
        if command == "capture" {
            code = runCapture(seconds: value(after: "--seconds").flatMap(Double.init), verbose: flags.contains("--verbose"),
                              hexdump: value(after: "--hexdump").flatMap(Int.init) ?? 0, allDevices: flags.contains("--all-devices"))
        } else if command == "mods" {
            code = runMods(seconds: value(after: "--seconds").flatMap(Double.init))
        } else if command == "pad" {
            code = runPad(seconds: value(after: "--seconds").flatMap(Double.init), withBottom: flags.contains("--bottom"), allDevices: flags.contains("--all-devices"))
        } else if command == "padtest" {
            code = runPadGuided(withBottom: flags.contains("--bottom"), allDevices: flags.contains("--all-devices"),
                                only: value(after: "--only").map { $0.split(separator: ",").map(String.init) })
        } else {
            code = runGuided(allDevices: flags.contains("--all-devices"), only: value(after: "--only").map { $0.split(separator: ",").map(String.init) })
        }
        exit(code)
    }
    RunLoop.main.run()

default:
    usage()
}
#endif
