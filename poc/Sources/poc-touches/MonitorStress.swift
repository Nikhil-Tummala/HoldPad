import CoreGraphics
import Darwin
import Foundation
import PoCCore

private final class Tally: @unchecked Sendable {
    private let l = NSLock(); private var n = 0
    func inc() { l.lock(); n += 1; l.unlock() }
    var value: Int { l.lock(); defer { l.unlock() }; return n }
}

/// Number of live threads in this process whose name is exactly `name` (tap threads are named; GCD pool threads are not).
private func namedThreadCount(_ name: String) -> Int {
    var list: thread_act_array_t?; var count: mach_msg_type_number_t = 0
    guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
    var n = 0
    for i in 0..<Int(count) {
        if let p = pthread_from_mach_thread_np(list[i]) {
            var buf = [CChar](repeating: 0, count: 64)
            if pthread_getname_np(p, &buf, buf.count) == 0,
               String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == name { n += 1 }
        }
        mach_port_deallocate(mach_task_self_, list[i])
    }
    vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.size))
    return n
}

/// Lifecycle stress for ModifierMonitor (Phase 4C preparation, item 5). Creates and destroys the LISTEN-ONLY, flagsChanged-only
/// tap repeatedly. Generates no input and reads nothing but modifier changes (if any happen to occur); needs Input Monitoring.
func runMonitorStress(cycles: Int, includeEmergency: Bool = false) -> Int32 {
    guard CGPreflightListenEventAccess() else { print(permissionHelp()); return 4 }
    hostEnvironment()
    let callbacks = Tally()
    var failures = 0, leaks = 0, notDrained = 0
    let tapThreadName = "poc.modifier-tap"
    let tapThreadsBefore = namedThreadCount(tapThreadName)
    // Positive control: the counter must actually see a running tap thread, otherwise "0 after" proves nothing.
    var controlSees = -1
    autoreleasepool {
        let m = ModifierMonitor(handler: { _ in }, onTapDisabled: { _ in })
        if m.start() == .ok { controlSees = namedThreadCount(tapThreadName) - tapThreadsBefore }
        _ = m.stop()
    }
    print("positive control: tap threads visible while a monitor runs = \(controlSees) (must be 1)")
    if controlSees != 1 { print("thread counter is not trustworthy; aborting"); return 1 }
    let emergencyName = "poc.emergency-tap"
    let emergencyBefore = namedThreadCount(emergencyName)
    if includeEmergency {
        var emSees = -1
        autoreleasepool {
            let em = EmergencyMonitor(state: SuppressionState(), onTrigger: { _ in }, onTapDisabled: { _ in })
            if em.start() == .ok { emSees = namedThreadCount(emergencyName) - emergencyBefore }
            _ = em.stop()
        }
        print("positive control: emergency tap threads visible while its monitor runs = \(emSees) (must be 1)")
        if emSees != 1 { print("emergency thread counter is not trustworthy; aborting"); return 1 }
    }

    for i in 0..<cycles {
        weak var weakMonitor: ModifierMonitor?
        autoreleasepool {
            let m = ModifierMonitor(handler: { _ in callbacks.inc() }, onTapDisabled: { _ in })
            weakMonitor = m
            guard m.start() == .ok else { failures += 1; print("cycle \(i): start failed"); return }
            switch i % 5 {
            case 0: break                                                    // stop immediately (races with run-loop start)
            case 1: usleep(UInt32.random(in: 0...3000))
            case 2: usleep(20_000)
            case 3:                                                          // two threads stop concurrently
                let g = DispatchGroup()
                for _ in 0..<2 { DispatchQueue.global().async(group: g) { m.stop() } }
                g.wait()
            default: _ = m.stop()                                            // double stop
            }
            if m.stop() != .clean { notDrained += 1 }
            _ = m.stop()                                                     // idempotent
        }
        if includeEmergency {                                                // same lifecycle for the (listen-only, key-code-classifying) emergency tap
            let em = EmergencyMonitor(state: SuppressionState(), onTrigger: { _ in }, onTapDisabled: { _ in })
            if em.start() != .ok { failures += 1; print("cycle \(i): emergency monitor start failed") }
            if i % 2 == 0 { usleep(UInt32.random(in: 0...2000)) }
            if em.stop() != .clean { notDrained += 1 }
            _ = em.stop()
        }
        usleep(5_000)
        if weakMonitor != nil { leaks += 1 }
    }

    // stop before start must be harmless and make a later start fail cleanly (single-use)
    autoreleasepool {
        let m = ModifierMonitor(handler: { _ in }, onTapDisabled: { _ in })
        _ = m.stop()
        if m.start() == .ok { failures += 1; print("start after stop unexpectedly succeeded"); _ = m.stop() }
    }
    usleep(100_000)
    let tapThreadsAfter = namedThreadCount(tapThreadName)
    print("cycles=\(cycles) startFailures=\(failures) stopNotDrained=\(notDrained) retainedAfterStop=\(leaks) callbacksObserved=\(callbacks.value) tapThreads before=\(tapThreadsBefore) after=\(tapThreadsAfter)")
    let emergencyAfter = namedThreadCount(emergencyName)
    if includeEmergency { print("emergency tap threads before=\(emergencyBefore) after=\(emergencyAfter)") }
    let threadLeak = tapThreadsBefore < 0 || tapThreadsAfter != tapThreadsBefore || (includeEmergency && emergencyAfter != emergencyBefore)
    if threadLeak { print("TAP THREAD LEAK (or thread enumeration failed)") }
    return (failures == 0 && notDrained == 0 && leaks == 0 && !threadLeak) ? 0 : 1
}
