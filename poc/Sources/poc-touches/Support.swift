import Foundation

/// Limits how many frames get hex-dumped.
final class HexBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    init(_ n: Int) { remaining = n }
    func take() -> Bool { lock.lock(); defer { lock.unlock() }; if remaining > 0 { remaining -= 1; return true }; return false }
}

/// Throttles move printing to ~10 Hz per contact.
final class LastPrint: @unchecked Sendable {
    private let lock = NSLock()
    private var last: [Int: UInt64] = [:]
    func shouldPrint(key: Int, now: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let l = last[key], now &- l < 100_000_000 { return false }
        last[key] = now
        return true
    }
}

/// One-shot latch used to end a capture from a signal handler, a timer or the end of a guided script.
final class FinishSignal: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var fired = false
    func fire() { lock.lock(); let first = !fired; fired = true; lock.unlock(); if first { sem.signal() } }
    func wait() { sem.wait() }
    var isFired: Bool { lock.lock(); defer { lock.unlock() }; return fired }
}

nonisolated(unsafe) private var signalSources: [DispatchSourceSignal] = []

/// Ctrl-C / SIGTERM request a clean stop (devices are released by the caller afterwards).
func installSignalHandlers(_ onStop: @escaping @Sendable () -> Void) {
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler(handler: onStop)
        src.resume()
        signalSources.append(src)
    }
}

func hex(_ bytes: [UInt8], stride: Int) -> String {
    var out = ""
    for (i, b) in bytes.enumerated() {
        if i % stride == 0 { out += (i == 0 ? "" : "\n") + String(format: "  rec%d @%04d: ", i / stride, i) }
        else if i % 4 == 0 { out += " " }
        out += String(format: "%02x", b)
    }
    return out
}
