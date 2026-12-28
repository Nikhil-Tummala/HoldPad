import Darwin
import Foundation
import PoCCore

/// `suppress-dry --self-test` — REAL-TIME exercise of the safety mechanism with real threads and the real C state. Needs no
/// permission, no trackpad, no keyboard and creates no tap: it measures how fast and how reliably claims end. The numbers are
/// measurements of THIS process on THIS Mac, not guarantees.
@Sendable private func upNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

func runSuppressSelfTest() -> Int32 {
    func ms(_ ns: UInt64) -> String { String(format: "%.3f ms", Double(ns) / 1e6) }
    var failures = 0
    func check(_ name: String, _ ok: Bool, _ detail: String) { if !ok { failures += 1 }; print("\(ok ? "[ok]  " : "[FAIL]") \(name): \(detail)") }
    /// Polls `decide` every ~100 µs until it stops dropping; returns elapsed ns since `from` and the final decision.
    func waitForPass(_ s: SuppressionState, from: UInt64, timeoutNs: UInt64 = 8_000_000_000) -> (UInt64, SuppressionDecision)? {
        while upNs() &- from < timeoutNs {
            let n = upNs(); let d = s.decide(nowNs: n)
            if !d.drops { return (n &- from, d) }
            usleep(100)
        }
        return nil
    }
    let cand = Candidate(key: ContactKey(device: 0, id: 1), zone: .left)
    print("===== suppress-dry --self-test (real time, real threads, real C state; no tap, no input, no permission) =====")

    // S1: the cost of the tap callback's decision function
    do {
        let s = SuppressionState(monitorHealthy: true); let e = s.epoch(); let g = s.begin(expectedEpoch: e, startNs: upNs())
        let n = 2_000_000; var sink = 0; let t0 = upNs()
        for _ in 0..<n { if s.decide(nowNs: upNs()).drops { sink += 1 } }
        let per = Double(upNs() - t0) / Double(n)
        check("decision cost (includes one clock read)", per < 2_000, String(format: "%.0f ns per call over %d calls (claim gen %llu, %d drops)", per, n, g, sink))
    }
    // S2: hard cap with heartbeats continuing every 8 ms
    do {
        let s = SuppressionState(monitorHealthy: true); let box = CoreBox(); let start = upNs()
        _ = box.core.step(permit: .allowed(cand), permissionOK: true, nowNs: start, epochAtDecision: s.epoch(), sink: s)
        let hb = DispatchQueue(label: "selftest.hb"); let stop = Flag()
        hb.async { while !stop.get() { let n = upNs(); _ = box.core.step(permit: .allowed(cand), permissionOK: true, nowNs: n, epochAtDecision: s.epoch(), sink: s); usleep(8_000) } }
        let r = waitForPass(s, from: start)
        usleep(40_000)                       // the tap fails open at once; give the engine thread a few more steps to record the release
        stop.set(); hb.sync {}
        let capNs = SuppressionState.hardCapNs
        var capOK = false
        var capDetail = "never released"
        if let (elapsed, decision) = r {
            capOK = decision == .passHardExpired && elapsed >= capNs && elapsed < capNs + 50_000_000
            capDetail = "tap decision turned to \(decision) after \(ms(elapsed))"
        }
        check("hard cap 5 s holds while heartbeats continue every 8 ms", capOK, capDetail)
        var blocked = false
        if case .capBlocked = box.core.phase { blocked = box.core.hardCapReleases == 1 }
        check("same finger cannot re-claim after the cap", blocked, "phase=\(box.core.phase)")
    }
    // S3: soft lapse
    do {
        let s = SuppressionState(monitorHealthy: true); let start = upNs()
        _ = s.begin(expectedEpoch: s.epoch(), startNs: start)
        let r = waitForPass(s, from: start)
        var softOK = false
        var softDetail = "never"
        if let (elapsed, decision) = r {
            softOK = decision == .passSoftExpired && elapsed >= 150_000_000 && elapsed < 200_000_000
            softDetail = "\(decision) after \(ms(elapsed))"
        }
        check("claim lapses by itself without heartbeats (soft window 150 ms)", softOK, softDetail)
    }
    // S4: a late heartbeat never revives
    do {
        let s = SuppressionState(monitorHealthy: true); let start = upNs(); let g = s.begin(expectedEpoch: s.epoch(), startNs: start)
        usleep(250_000)
        let revived = s.heartbeat(gen: g, nowNs: upNs())
        let afterLate = s.decide(nowNs: upNs())
        check("late heartbeat revokes instead of reviving", !revived && afterLate == .passNoClaim && s.currentGeneration == 0, "heartbeat accepted=\(revived), decision=\(afterLate)")
    }
    // S5: emergency from another thread while the engine keeps heartbeating
    do {
        let s = SuppressionState(monitorHealthy: true); let start = upNs(); let g = s.begin(expectedEpoch: s.epoch(), startNs: start)
        let staleEpoch = s.epoch()
        let latchAt = Box(); let t = Thread { usleep(100_000); latchAt.set(upNs()); s.latchEmergency() }; t.start()
        var passedAt: UInt64?; var lateHeartbeat = true
        while upNs() &- start < 1_000_000_000 {
            _ = s.heartbeat(gen: g, nowNs: upNs())
            if !s.decide(nowNs: upNs()).drops { passedAt = upNs(); break }
            usleep(100)
        }
        lateHeartbeat = s.heartbeat(gen: g, nowNs: upNs())
        let latch = latchAt.get()
        var emOK = false
        var emDetail = "never"
        if let p = passedAt, latch != 0, p >= latch {
            emOK = p - latch < 5_000_000
            emDetail = "pass \(ms(p - latch)) after the latch"
        }
        check("emergency latch stops dropping at once (other thread, engine still heartbeating)", emOK, emDetail)
        let refusedFresh = s.begin(expectedEpoch: s.epoch(), startNs: upNs()) == 0
        let refusedStale = s.begin(expectedEpoch: staleEpoch, startNs: upNs()) == 0
        check("after emergency: heartbeat refused, begin refused (latched), stale-epoch begin refused", !lateHeartbeat && refusedFresh && refusedStale, "latched=\(s.emergencyLatched)")
        s.clearEmergency()
        let staleAfterClear = s.begin(expectedEpoch: staleEpoch, startNs: upNs()) == 0
        let freshAfterClear = s.begin(expectedEpoch: s.epoch(), startNs: upNs()) != 0
        check("explicit re-enable allows a NEW claim only under the new epoch", staleAfterClear && freshAfterClear, "")
    }
    // S6: watchdog cancels when the engine goes silent (soft expiry would also end it; both are measured)
    do {
        let s = SuppressionState(monitorHealthy: true); let start = upNs()
        s.engineBeat(nowNs: start)
        _ = s.begin(expectedEpoch: s.epoch(), startNs: start)
        let cancelled = Box(); let stop = Flag()
        let w = Thread { while !stop.get() { if s.watchdogCheck(nowNs: upNs(), maxSilenceNs: 200_000_000) { cancelled.set(upNs()); return }; usleep(10_000) } }; w.start()
        let r = waitForPass(s, from: start)
        usleep(300_000); stop.set()
        let wd = cancelled.get()
        var softFirst = false
        var softText = "never"
        if let (elapsed, decision) = r { softFirst = decision == .passSoftExpired && elapsed < 200_000_000; softText = "\(decision) at \(ms(elapsed))" }
        let wdOK = wd != 0 && wd - start >= 200_000_000 && wd - start < 260_000_000
        let wdText = wd == 0 ? "never" : ms(wd - start)
        check("engine silent: the claim ends by SOFT expiry first, the WATCHDOG still revokes it", softFirst && wdOK,
              "tap decision \(softText); watchdog revoked at \(wdText); claim generation now \(s.currentGeneration)")
    }
    // S7: tap failure terminates the claim and blocks new ones
    do {
        let s = SuppressionState(monitorHealthy: true); var core = SafetyCore(); let n0 = upNs()
        _ = core.step(permit: .allowed(cand), permissionOK: true, nowNs: n0, epochAtDecision: s.epoch(), sink: s)
        let ev = core.tapFailed(nowNs: upNs(), sink: s)
        _ = core.step(permit: .allowed(cand), permissionOK: true, nowNs: upNs(), epochAtDecision: s.epoch(), sink: s)
        let passes = s.decide(nowNs: upNs()) == .passNoClaim
        var released = false
        for e in ev { if case .released(.tapFailure, _) = e { released = true } }
        check("tap failure ends the claim immediately; heartbeats/permits cannot restart it", passes && released && s.currentGeneration == 0, "phase=\(core.phase)")
    }
    print(failures == 0 ? "\nself-test: ALL PASSED" : "\nself-test: \(failures) FAILED")
    return failures == 0 ? 0 : 1
}

private final class Flag: @unchecked Sendable { private let l = NSLock(); private var v = false
    func set() { l.lock(); v = true; l.unlock() }; func get() -> Bool { l.lock(); defer { l.unlock() }; return v } }
private final class Box: @unchecked Sendable { private let l = NSLock(); private var v: UInt64 = 0
    func set(_ x: UInt64) { l.lock(); v = x; l.unlock() }; func get() -> UInt64 { l.lock(); defer { l.unlock() }; return v } }

private final class CoreBox: @unchecked Sendable { var core = SafetyCore() }
