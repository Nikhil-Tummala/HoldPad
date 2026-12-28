import CoreGraphics
import Foundation
import PoCCore

private final class Samples: @unchecked Sendable {
    private let l = NSLock()
    private(set) var frameHost: [UInt64] = []
    private(set) var frameOffset: [Double] = []            // hostNs - deviceTimestamp*1e9, in ns (device clock origin UNVERIFIED: only its spread means anything)
    private(set) var mods: [(entry: UInt64, raw: UInt64)] = []
    func frame(host: UInt64, deviceTs: Double) { l.lock(); frameHost.append(host); frameOffset.append(Double(host) - deviceTs * 1e9); l.unlock() }
    func mod(entry: UInt64, raw: UInt64) { l.lock(); mods.append((entry, raw)); l.unlock() }
    func snapshot() -> ([UInt64], [Double], [(entry: UInt64, raw: UInt64)]) { l.lock(); defer { l.unlock() }; return (frameHost, frameOffset, mods) }
}

private func pct(_ v: [Double], _ p: Double) -> Double { guard !v.isEmpty else { return .nan }; let s = v.sorted(); return s[min(s.count - 1, Int(Double(s.count - 1) * p))] }
private func ms(_ ns: Double) -> String { String(format: "%.3f ms", ns / 1e6) }

/// `latency-probe` — READ-ONLY measurement of callback delivery behaviour. Generates no input. Needs Input Monitoring (modifier tap).
/// It does NOT establish physical event order: it measures (a) the jitter of the touch callback relative to the device's own frame
/// timestamp and the frame inter-arrival times, (b) how a modifier event's own timestamp relates to the callback entry time under
/// two hypotheses about its units. Its conclusions are limited to "what the numbers show on this Mac".
func runLatencyProbe(seconds: Double) -> Int32 {
    hostEnvironment()
    let samples = Samples()
    let capture = TouchCapture()
    let (rc, err) = capture.load()
    guard rc == 0 else { print("framework load FAILED (\(rc)): \(err)"); return 1 }
    let monitor = ModifierMonitor(handler: { samples.mod(entry: $0.hostTimeNs, raw: $0.rawEventTimestamp) }, onTapDisabled: { print("[note] tap disabled: \($0)") })
    switch monitor.start() {
    case .permissionMissing: print(permissionHelp()); reportStop("touch capture", capture.shutdown()); return 4
    case .tapCreationFailed: print("modifier tap creation FAILED"); reportStop("touch capture", capture.shutdown()); return 5
    case .ok: break
    }
    let started = capture.start(builtInOnly: true, log: { print("[note] \($0)") }, handler: { u in
        if u.validity.isValid, !u.frame.raw.isEmpty || u.frame.numTouches == 0 { samples.frame(host: u.frame.hostTimeNs, deviceTs: u.frame.timestamp) }
    })
    guard !started.isEmpty else { print("no touch device started"); reportStop("modifier monitor", monitor.stop()); reportStop("touch capture", capture.shutdown()); return 3 }
    print("""
    latency-probe: READ-ONLY, \(Int(seconds)) s. During this time: slide ONE finger around for ~5 s (any place), and press/release a few modifier keys
    (⌘ ⌥ ⌃ ⇧, both sides) one at a time with pauses. Nothing is suppressed, injected or changed. Ctrl-C ends early.
    """)
    let finish = FinishSignal(); installSignalHandlers { finish.fire() }
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish.fire() }
    finish.wait()
    var clean = reportStop("modifier monitor", monitor.stop())
    clean = reportStop("touch capture", capture.shutdown()) && clean

    let (hosts, offsets, mods) = samples.snapshot()
    print("\n--- touch frames: \(hosts.count)")
    if hosts.count > 20 {
        let gaps = zip(hosts.dropFirst(), hosts).map { Double($0 &- $1) }.filter { $0 < 200e6 }         // ignore gaps between separate touches
        let base = pct(offsets, 0.5)
        let dev = offsets.map { $0 - base }
        print("inter-arrival (within a touch): p50 \(ms(pct(gaps, 0.5)))  p99 \(ms(pct(gaps, 0.99)))  max \(ms(gaps.max() ?? .nan))  (n=\(gaps.count))")
        print("callback timing vs the device's own frame timestamp, relative to the median (ONLY the spread is meaningful; the clock origin is unverified):")
        print("  p1 \(ms(pct(dev, 0.01)))  p50 \(ms(0))  p99 \(ms(pct(dev, 0.99)))  p99.9 \(ms(pct(dev, 0.999)))  max \(ms(dev.max() ?? .nan))  (a LATE callback shows as a positive offset)")
    } else { print("too few frames to report (touch the pad during the probe)") }
    print("\n--- modifier events: \(mods.count)")
    if mods.isEmpty { print("none (press modifier keys during the probe)") }
    for (i, m) in mods.prefix(12).enumerated() {
        let asNs = Int64(bitPattern: m.entry &- m.raw)
        let asMach = Int64(bitPattern: m.entry &- UInt64(Double(m.raw) * 125.0 / 3.0))
        print(String(format: "  #%2d entry=%llu raw=%llu   entry-raw = %lld ns   entry-(raw×125/3) = %lld ns", i + 1, m.entry, m.raw, asNs, asMach))
    }
    print("""

    How to read this: if one of the two hypotheses gives small positive, stable differences (microseconds to a few ms) the event timestamp
    shares our clock under that interpretation; if both give huge or negative numbers, the event timestamp is on a different origin and
    stays UNUSED. Either way this does not measure PHYSICAL key-press time: the keyboard-to-callback delay remains unknown.
    """)
    return clean ? 0 : 6
}
