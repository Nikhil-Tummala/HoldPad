import ApplicationServices
import CoreGraphics
import Foundation
import PoCCore

struct EngineOptions: Sendable {
    var echo = true
    /// false = Phase 4B behaviour (observe/report only). true = also drive `SafetyCore` + `SuppressionState` (DRY RUN: no tap exists,
    /// nothing is suppressed; a probe only LOGS what a tap callback would have decided).
    var safetyEnabled = false
    var guidedLive = false
    var cursorAssociationProbe = false
    /// Dry-run only: act as if Accessibility were granted so the logic can be exercised WITHOUT requesting that permission.
    var simulateAccessibility = true
    /// Dry-run fault injection: stall the engine queue this long (once) ~300 ms after the first claim begins.
    var stallAfterClaimMs = 0
    var trigger: Trigger = .rightCommand
    var geometry = ZoneGeometry()
}

/// Serialises ALL inputs (touch consumer thread, modifier tap thread, emergency monitor, sleep/wake, timers) onto ONE serial queue
/// that owns the pure `PadCoordinator` and `SafetyCore`. The watchdog and the dry-tap probe live on a SEPARATE queue and only read
/// the lock-free `SuppressionState` — they keep working if this queue is wedged.
///
/// Ordering: arrival order on `queue`; see the policy in `PadCoordinator`. Modifier snapshots are STAMPED then READ inside the
/// queue at processing time. The verification timer exists only while the pad is armed (50 ms) or the modifier state is unverified
/// (250 ms); verified + idle means no timer at all. The probe/watchdog timer exists only while a claim exists.
final class PadEngine: @unchecked Sendable {
    // engine-queue-owned
    private let queue = DispatchQueue(label: "poc.pad-engine", qos: .userInteractive)
    private var coord: PadCoordinator
    private var safety = SafetyCore()
    private var permission = PermissionState()
    private var stats: PadStepStats?
    private var pendingXY: (Float, Float)?
    private var ticker: DispatchSourceTimer?
    private var tickerInterval: UInt64?
    private var suspended = false
    private var closed = false
    private var lastPermit: SuppressionPermit?
    private var lastPermissionPollNs: UInt64 = 0
    private var accessibilityTrusted = false
    private var stalledOnce = false
    private var dry: DryStepData?                      // guided dry-run recording (queue-owned)
    private var stallPending = 0                       // one-shot fault injection requested by a guided step
    private var claimStarted = false
    private var tapStoppedCleanly = true
    private var sliderRestoreClean = true
    private var sliders: SystemSliderSession?
    private var sliderWrites: [SystemSlider: Int] = [:]
    private var sliderFailures = 0
    private var liveStepOpen: Bool
    private var stepReleases: [LiveGuidedRelease] = []
    private var counters = Counters()
    // probe/watchdog-queue-owned
    private let probeQueue = DispatchQueue(label: "poc.pad-probe", qos: .userInteractive)
    private var probeTimer: DispatchSourceTimer?
    private var probeTick = 0
    private var probeLastDrop = false
    private var probeDropStartNs: UInt64 = 0
    private var probeStats = ProbeStats()
    private var probeBase = ProbeStats()                // snapshot at the start of a guided step
    private var probeStepMaxDropNs: UInt64 = 0

    let suppression: SuppressionState
    private let options: EngineOptions
    private let startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    private let echoLock = NSLock()
    private var echoFlag = true                     // guided runs switch live output off between steps
    private var idleActivity = 0                    // queue-owned: touches/key activity seen while NOT recording a step
    private let snapshot: @Sendable () -> UInt64
    private let onSliderUpdate: (@Sendable (SliderUpdate) -> Void)?

    struct Counters { var claims = 0, hardCaps = 0, emergencies = 0, invalidFrames = 0, permissionLosses = 0, releases: [String: Int] = [:], maxClaimNs: UInt64 = 0 }
    struct ProbeStats { var watchdogCancels = 0, drops = 0, maxDropNs: UInt64 = 0, passReasons: [String: Int] = [:] }

    /// Present only for the live suppression command. Real suppression is possible there, and
    /// SIMULATED Accessibility is ignored: `permissionOK()` then requires a verified active-tap grant.
    private let live: LiveTapBridge?

    init(options: EngineOptions, suppression: SuppressionState = SuppressionState(), liveBridge: LiveTapBridge? = nil,
         sliders: SystemSliderSession? = nil,
         onSliderUpdate: (@Sendable (SliderUpdate) -> Void)? = nil,
         snapshot: @escaping @Sendable () -> UInt64 = { ModifierMonitor.sessionFlagsSnapshot() }) {
        var options = options
        if liveBridge != nil || options.cursorAssociationProbe { options.simulateAccessibility = false }
        self.options = options; self.suppression = suppression; self.snapshot = snapshot; self.live = liveBridge
        self.sliders = sliders
        self.onSliderUpdate = onSliderUpdate
        liveStepOpen = !options.guidedLive
        coord = PadCoordinator(trigger: options.trigger, geometry: options.geometry)
    }

    private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    private func t(_ ns: UInt64) -> String { String(format: "%8.3f", Double(ns &- startNs) / 1e9) }
    private var echoOn: Bool { echoLock.lock(); defer { echoLock.unlock() }; return options.echo && echoFlag }
    func setEcho(_ on: Bool) { echoLock.lock(); echoFlag = on; echoLock.unlock() }
    private func say(_ ns: UInt64, _ s: String) { if echoOn { print("[\(t(ns))] \(s)") } }

    // MARK: inputs (any thread)

    func modifier(_ s: ModifierSample) {
        queue.async { [self] in
            guard !closed else { return }
            stats?.ingestModifier(old: coord.sync.state, new: s.bitsState, consistent: s.consistent, sourcesAgree: s.sourcesAgree)
            let keys = s.bitsState.down.map(\.rawValue).sorted().joined(separator: "+")
            say(s.hostTimeNs, "mods: [\(keys.isEmpty ? "none" : keys)]\(s.consistent ? "" : "  (!) device bits inconsistent")\(s.sourcesAgree ? "" : "  (!) sources disagree")")
            process(.modifierEvent(raw: s.rawFlags, keycode: s.keycode, atNs: s.hostTimeNs), ns: s.hostTimeNs)
        }
    }

    /// Valid frames renew the heartbeat; invalid ones revoke and never do.
    func touch(_ u: CaptureUpdate) {
        queue.async { [self] in
            guard !closed else { return }
            switch u.validity {
            case .valid:
                for e in u.events { if case .down = e.kind { pendingXY = (e.x, e.y) } }
                process(.touchFrame(device: u.frame.deviceIndex, events: u.events, frameNs: u.frame.hostTimeNs, receivedNs: now()), ns: u.frame.hostTimeNs)
            case .invalid(let why):
                counters.invalidFrames += 1; dry?.invalidFrames += 1
                if counters.invalidFrames == 1 || counters.invalidFrames % 100 == 0 {
                    say(u.frame.hostTimeNs, "INVALID FRAME #\(counters.invalidFrames) (\(why)): claim revoked, contacts forgotten, heartbeat NOT renewed")
                }
                process(.touchFrameInvalid(device: u.frame.deviceIndex, atNs: u.frame.hostTimeNs), ns: u.frame.hostTimeNs)
                if options.safetyEnabled { handleSafety(safety.invalidInput(nowNs: now(), sink: suppression)) }
            }
        }
    }

    func sourceLost(_ reason: UnverifiedReason) {
        queue.async { [self] in
            guard !closed else { return }
            say(now(), "modifier source lost (\(reason))")
            process(.modifierSourceLost(reason, atNs: now()), ns: now())
        }
    }

    func requestSnapshot() { queue.async { [self] in takeSnapshot() } }

    func sleeping() {
        queue.async { [self] in
            guard !closed else { return }
            suspended = true; dry?.sleeps += 1
            say(now(), "RESET (sleep)")
            process(.reset(.sleep, atNs: now()), ns: now())
            if options.safetyEnabled { handleSafety(safety.reset(nowNs: now(), sink: suppression)) }
        }
    }

    func woke() {
        queue.async { [self] in
            guard !closed else { return }
            suspended = false; dry?.wakes += 1
            say(now(), "RESET (wake) + resync")
            process(.reset(.wake, atNs: now()), ns: now())
            if options.safetyEnabled { handleSafety(safety.reset(nowNs: now(), sink: suppression)) }
            takeSnapshot()
        }
    }

    func start() { queue.async { [self] in pollPermissions(force: true); takeSnapshot() } }

    /// From the emergency monitor, AFTER it has already latched `suppression` directly.
    func emergencyTriggered(_ trigger: EmergencyTrigger) {
        queue.async { [self] in
            guard !closed else { return }
            counters.emergencies += 1; dry?.emergencies.append(trigger)
            if options.guidedLive, liveStepOpen, claimStarted { stepReleases.append(.emergency(trigger)) }
            say(now(), "EMERGENCY DISABLE (\(trigger)): suppression released and LATCHED; the pad is disabled until re-enabled (type r + Return)")
            if options.safetyEnabled { handleSafety(safety.emergency(nowNs: now(), sink: suppression)) }
            process(.emergencyDisable(atNs: now()), ns: now())
        }
    }

    func reenable() { queue.async { [self] in doReenable() } }
    /// Guided runs: wait until the re-enable (and its modifier re-verification) has been processed.
    func reenableAndWait() { queue.sync { doReenable() } }

    func beginLiveStep(trigger: Trigger) -> Bool {
        queue.sync {
            guard !closed, !suspended, options.guidedLive, !liveStepOpen, let live else { return false }
            pollPermissions(force: true)
            guard live.controller.phase == .ready, permissionOK(), suppression.monitorHealthy else { return false }
            if suppression.emergencyLatched { doReenable() } else { takeSnapshot() }
            guard coord.setTriggerWhileIdle(trigger), !suppression.emergencyLatched else { return false }
            stepReleases.removeAll(keepingCapacity: true)
            liveStepOpen = true
            return true
        }
    }

    func endLiveStep() -> [LiveGuidedRelease] {
        queue.sync {
            guard !closed, options.guidedLive, liveStepOpen else { return [] }
            liveStepOpen = false
            handleSafety(safety.reset(nowNs: now(), sink: suppression))
            pollPermissions(force: true)
            return stepReleases
        }
    }
    private func doReenable() {
        guard !closed else { return }
        safety.reenable(sink: suppression)
        process(.emergencyReenable(atNs: now()), ns: now())
        say(now(), "re-enabled: modifier state must be re-verified before the pad can arm")
        takeSnapshot()
    }

    /// Shutdown: release everything synchronously; later queued work becomes a no-op.
    @discardableResult
    func close() -> Bool {
        let clean = queue.sync {
            guard !closed else { return tapStoppedCleanly && sliderRestoreClean }
            emit(coord.handle(.reset(.monitorStopped, atNs: now())), ns: now())
            if options.safetyEnabled { handleSafety(safety.reset(nowNs: now(), sink: suppression)) }
            suppression.revoke()
            if let live {                                             // ordered, result-checked: de-authorise, disable, stop + join the tap thread
                let r = live.shutdown()
                tapStoppedCleanly = r == .clean
                if r != .clean { print("WARNING: the active tap did not stop cleanly (\(r)); nothing it uses was released") }
            }
            closed = true
            ticker?.cancel(); ticker = nil; tickerInterval = nil
            for result in sliders?.finish() ?? [] {
                if case .restoreFailed = result { sliderRestoreClean = false }
                reportSlider(result)
            }
            return tapStoppedCleanly && sliderRestoreClean
        }
        probeQueue.sync { probeTimer?.cancel(); probeTimer = nil }
        return clean
    }

    // MARK: queue-only

    private func takeSnapshot() {
        guard !closed, !suspended else { return }
        let at = now()                         // STAMP first, then READ: every event stamped before `at` is already reflected in `raw`
        let raw = snapshot()
        process(.modifierSnapshot(raw: raw, atNs: at), ns: at)
    }

    private func process(_ input: PadCoordinator.Input, ns: UInt64) {
        let trustBefore = coord.sync.trust
        let evs = coord.handle(input)
        if coord.sync.trust != trustBefore {
            if coord.sync.isVerified { dry?.trustRestored += 1 }
            say(ns, "modifier state: \(describe(coord.sync.trust))")
        }
        emit(evs, ns: ns)
        pollPermissions(force: false)
        if options.safetyEnabled { evaluateSafety() }
        let permit = coord.permit(nowNs: now())
        if sliders != nil {
            let maxLag = coord.limits.maxFrameLagNs
            let canAct = permission.inputMonitoringOK && suppression.monitorHealthy && !suppression.emergencyLatched && !suspended
            if let result = sliders?.update(permit: permit, input: input, canAct: canAct, maxFrameLagNs: maxLag,
                                            mayWrite: { [self] at in sliderWriteAllowed(frameAt: at, maxLag: maxLag) }) {
                reportSlider(result)
            }
        }
        if echoOn, permit != lastPermit, coord.model.armed || lastPermit != nil { say(ns, "  suppression permit\(live == nil ? " (NOT acted on outside the dry-run)" : ""): \(describe(permit))") }
        lastPermit = permit
        updateTicker()
    }

    private func sliderWriteAllowed(frameAt: UInt64, maxLag: UInt64) -> Bool {
        guard CGPreflightListenEventAccess() else { return false }
        let flags = snapshot()
        let checkedAt = now()
        return checkedAt >= frameAt && checkedAt - frameAt <= maxLag && !suppression.emergencyLatched
            && suppression.monitorHealthy && ModifierDecoder.isConsistent(flags)
            && options.trigger.isActive(ModifierDecoder.state(fromFlags: flags))
    }

    private func reportSlider(_ result: SliderUpdate) {
        onSliderUpdate?(result)
        switch result {
        case .level(let slider, let level):
            sliderWrites[slider, default: 0] += 1
            if onSliderUpdate == nil { print("\(slider.rawValue): \(Int((level * 100).rounded()))% requested") }
        case .failed(let slider, let reason):
            sliderFailures += 1
            if onSliderUpdate == nil { print("\(slider.rawValue): gesture cancelled — \(reason)") }
        case .restored(let slider, let level): print("\(slider.rawValue): restored to \(String(format: "%.2f", level * 100))%")
        case .restoreFailed(let slider, let original, let reason):
            print("WARNING: \(slider.rawValue) restoration not verified: \(reason). Original level: \(String(format: "%.2f", original * 100))%. Restore it manually on the original device.")
        }
    }

    func sliderSummary() -> (writes: [SystemSlider: Int], failures: Int) {
        queue.sync { (sliderWrites, sliderFailures) }
    }

    private func permissionOK() -> Bool {
        if options.cursorAssociationProbe { return permission.inputMonitoringOK && accessibilityTrusted }
        return permission.inputMonitoringOK && ((live == nil && options.simulateAccessibility) || permission.suppressionAllowed)
    }

    /// Live tap: record the creation result in the permission model (Accessibility counts as granted ONLY after a successful creation).
    func liveTapCreated(success: Bool, accessibilityTrusted: Bool) {
        queue.sync {
            permission.activeTapCreated(success: success)
            live?.tapWasCreated(success: success, accessibilityTrusted: accessibilityTrusted)
        }
    }

    /// Set once before `start()`: returns whether the emergency monitor's tap is still enabled (nil = no monitor in this run).
    var emergencyHealthProbe: (@Sendable () -> Bool)?

    private func pollPermissions(force: Bool) {
        let n = now()
        guard force || (coord.model.armed && n &- lastPermissionPollNs > 250_000_000) else { return }
        lastPermissionPollNs = n
        if let probe = emergencyHealthProbe, suppression.monitorHealthy, !probe() {
            say(n, "EMERGENCY MONITOR LOST (its tap is no longer enabled): any claim is revoked and no new claim can start until it is healthy again")
            suppression.setMonitorHealthy(false)
        }
        // Refresh the permission model FIRST, then let the live bridge judge it (timeout / unexplained disable / unexpectedly disabled / permission).
        accessibilityTrusted = options.simulateAccessibility || AXIsProcessTrusted()
        let polled = LiveGlue.poll(permission: &permission, inputMonitoring: CGPreflightListenEventAccess(),
                                    accessibilityTrusted: accessibilityTrusted,
                                   bridge: live, monitorHealthy: suppression.monitorHealthy)
        if !polled.tapFailures.isEmpty {
            say(n, "ACTIVE TAP FAILURE \(polled.tapFailures): suppression revoked and de-authorised; no new claim until recovered")
            handleSafety(safety.tapFailed(nowNs: n, sink: suppression))
        }
        if polled.permissionLost {
            counters.permissionLosses += 1
            say(n, "PERMISSION LOST (\(permission)): claim ended, modifier state distrusted")
            process(.modifierSourceLost(.permissionLost, atNs: n), ns: n)
            if options.safetyEnabled { handleSafety(safety.permissionLost(nowNs: n, sink: suppression)) }
        }
    }

    private func evaluateSafety() {
        guard liveStepOpen else { return }
        let n = now()
        let epoch = suppression.epoch()                        // BEFORE the decision data is computed
        let permit = coord.permit(nowNs: n)
        handleSafety(safety.step(permit: permit, permissionOK: permissionOK(), nowNs: n, epochAtDecision: epoch,
                                 emergencyMonitorHealthy: suppression.monitorHealthy, sink: suppression))
    }

    private func handleSafety(_ events: [SafetyEvent]) {
        let n = now()
        dry?.safety.append(contentsOf: events)
        for e in events {
            switch e {
            case .began(let gen, let key):
                if let live {
                    switch LiveGlue.beginClaim(bridge: live, permission: permission, monitorHealthy: suppression.monitorHealthy, simulatedAccessibility: options.simulateAccessibility) {
                    case .started: break
                    case .deferredUnresolved:
                        // not a failure: the previous owner-initiated disable has not resolved yet. End THIS claim (the finger stays blocked until it lifts).
                        say(n, "  ## live tap not re-enabled: the previous disable is still unresolved; claim #\(gen) ended (fail open, no failure latched)")
                        continue
                    case .refused:
                        say(n, "  ## live tap refused to enable: claim #\(gen) ended (fail open)")
                        handleSafety(safety.tapFailed(nowNs: n, sink: suppression))
                        continue
                    }
                }
                counters.claims += 1; claimStarted = true
                say(n, "  ## CLAIM #\(gen) BEGAN id=\(key.id) (\(live != nil ? "live tap enabled" : "dry run: a tap WOULD now drop pointer motion"); hard cap \(SuppressionState.hardCapNs / 1_000_000_000) s)")
                startProbe()
                if options.guidedLive { fflush(stdout) }   // visible immediately when stdout is piped to tee
                var stallMs = 0
                if stallPending > 0 { stallMs = stallPending; stallPending = 0 }
                else if options.stallAfterClaimMs > 0, !stalledOnce { stalledOnce = true; stallMs = options.stallAfterClaimMs }
                if stallMs > 0 {
                    let ms = stallMs
                    queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [self] in
                        dry?.stallsInjected += 1
                        say(now(), "  !! FAULT INJECTION: stalling the engine queue for \(ms) ms")
                        Thread.sleep(forTimeInterval: Double(ms) / 1000)
                        say(now(), "  !! engine queue resumed")
                    }
                }
            case .released(let reason, let dur):
                live?.claimEnded()                                   // C state first (the tap passes at once), then the tap is disabled
                guard claimStarted else { continue }                 // deferred or refused by the bridge; no live claim to count
                claimStarted = false
                let name = "\(reason)"
                counters.releases[name, default: 0] += 1
                counters.maxClaimNs = max(counters.maxClaimNs, dur)
                if reason == .hardCap {
                    counters.hardCaps += 1
                    if options.guidedLive, liveStepOpen { stepReleases.append(.hardCap) }
                }
                say(n, "  ## CLAIM RELEASED after \(String(format: "%.3f", Double(dur) / 1e9)) s: \(reason)")
            case .beginRefused:
                say(n, "  ## claim refused by the suppression state (emergency latched, or the decision was stale)")
            }
        }
    }

    // MARK: probe + watchdog (separate queue; reads/writes only the lock-free state)

    private func startProbe() {
        probeQueue.async { [self] in
            guard probeTimer == nil else { return }
            probeTick = 0
            let timer = DispatchSource.makeTimerSource(queue: probeQueue)
            timer.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5))
            timer.setEventHandler { [weak self] in self?.probeFired() }
            timer.resume()
            probeTimer = timer
        }
    }

    private func probeFired() {
        let n = now()
        probeTick += 1
        if probeTick % 10 == 0, suppression.watchdogCheck(nowNs: n, maxSilenceNs: 200_000_000) {
            probeStats.watchdogCancels += 1
            if echoOn { print("[\(t(n))]   [WATCHDOG] engine silent > 200 ms: claim revoked from the watchdog queue") }
        }
        let d = suppression.decide(nowNs: n)
        if d.drops != probeLastDrop {
            if d.drops { probeDropStartNs = n; probeStats.drops += 1; if echoOn { print("[\(t(n))]   [tap probe] would DROP pointer motion") } }
            else {
                let dur = n &- probeDropStartNs
                probeStats.maxDropNs = max(probeStats.maxDropNs, dur)
                probeStepMaxDropNs = max(probeStepMaxDropNs, dur)
                probeStats.passReasons["\(d)", default: 0] += 1
                if echoOn { print("[\(t(n))]   [tap probe] would PASS pointer motion again (\(d)) after \(String(format: "%.3f", Double(dur) / 1e9)) s of dropping") }
            }
            probeLastDrop = d.drops
        }
        if !probeLastDrop, suppression.currentGeneration == 0 { probeTimer?.cancel(); probeTimer = nil }
    }

    // MARK: verification ticker

    private func updateTicker() {
        let want: UInt64? = (closed || suspended) ? nil : coord.verificationTickIntervalNs
        guard want != tickerInterval else { return }
        ticker?.cancel(); ticker = nil; tickerInterval = want
        guard let w = want else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .nanoseconds(Int(w)), repeating: .nanoseconds(Int(w)))
        timer.setEventHandler { [weak self] in self?.takeSnapshot() }
        timer.resume()
        ticker = timer
    }

    private func emit(_ events: [PadEvent], ns: UInt64) {
        for e in events {
            stats?.ingest(e, touching: coord.model.touchingCount)
            switch e {
            case .activated(let n): if stats == nil { idleActivity += 1 }; say(ns, "PAD ACTIVATED (fingers already down: \(n))")
            case .deactivated(let h): say(ns, "PAD DEACTIVATED\(h ? " (a candidate was active)" : "")")
            case .touchDown(let k, let z, let el):
                if stats == nil { idleActivity += 1 }
                let xy = pendingXY.map { String(format: " at (%.3f, %.3f)", $0.0, $0.1) } ?? ""
                say(ns, "DOWN dev\(k.device) id=\(k.id)\(xy) zone=\(z.rawValue) \(el ? "eligible" : "ineligible")")
            case .zoneCrossed(let k, let f, let to, _): say(ns, "  crossed id=\(k.id): \(f.rawValue) → \(to.rawValue)")
            case .touchUp(let k, let s, let end, _):
                safety.contactEnded(k)
                say(ns, "UP   dev\(k.device) id=\(k.id) start=\(s.rawValue) end=\(end.rawValue)")
            case .candidateStarted(let c): say(ns, "  >> \(live != nil ? "CANDIDATE (a claim starts only if the safety core allows it)" : "WOULD CLAIM (nothing is suppressed)"): zone=\(c.zone.rawValue) id=\(c.key.id)")
            case .candidateEnded(let c, let r):
                if options.guidedLive, liveStepOpen, claimStarted,
                   case .claiming(_, let key, let start) = safety.phase, key == c.key,
                   ns >= start, ns - start < SuppressionState.hardCapNs {
                    stepReleases.append(.candidateEnded(r))
                }
                say(ns, "  << \(live != nil ? "candidate ended" : "claim would END"): zone=\(c.zone.rawValue) reason=\(r)")
            }
        }
    }

    private func describe(_ t: ModifierTrust) -> String { if case .unverified(let r) = t { "UNVERIFIED (\(r))" } else { "verified" } }
    private func describe(_ p: SuppressionPermit) -> String {
        switch p { case .allowed(let c): "allowed (zone \(c.zone.rawValue))"; case .denied(let d): "denied (\(d))" }
    }

    // MARK: reporting

    func counterSnapshot() -> Counters { queue.sync { counters } }

    func summary() -> String {
        let c = queue.sync { counters }
        let p = probeQueue.sync { probeStats }
        let rel = c.releases.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: ", ")
        return """
        claims=\(c.claims) hardCapReleases=\(c.hardCaps) maxClaim=\(String(format: "%.3f", Double(c.maxClaimNs) / 1e9)) s releases: [\(rel.isEmpty ? "none" : rel)]
        emergencies=\(c.emergencies) invalidFrames=\(c.invalidFrames) permissionLosses=\(c.permissionLosses)
        probe: wouldDrop episodes=\(p.drops) longest=\(String(format: "%.3f", Double(p.maxDropNs) / 1e9)) s watchdogCancels=\(p.watchdogCancels) passReasons=\(p.passReasons)
        """
    }

    // Guided dry-run step recording
    /// Returns how many touches / key activations were seen while NOT recording (i.e. before the user pressed Return to start).
    @discardableResult
    func beginDryStep(stallMs: Int) -> Int {
        setEcho(true)
        probeQueue.sync { probeBase = probeStats; probeStepMaxDropNs = 0 }
        return queue.sync {
            let before = idleActivity; idleActivity = 0
            stats = PadStepStats(startingArmed: coord.model.armed)
            dry = DryStepData()
            stallPending = stallMs
            return before
        }
    }
    func endDryStep() -> DryStepData {
        var d: DryStepData = queue.sync {
            var data = dry ?? DryStepData()
            data.pad = stats ?? PadStepStats()
            data.armedAtEnd = coord.model.armed
            data.fingersAtEnd = coord.model.touchingCount
            data.emergencyLatchedAtEnd = suppression.emergencyLatched
            data.trustedAtEnd = coord.sync.isVerified
            data.phaseAtEnd = safety.phase
            stats = nil; dry = nil; stallPending = 0; idleActivity = 0
            return data
        }
        probeQueue.sync {
            d.probeDrops = probeStats.drops - probeBase.drops
            d.watchdogCancels = probeStats.watchdogCancels - probeBase.watchdogCancels
            d.probeMaxDropNs = probeStepMaxDropNs
            for (k, v) in probeStats.passReasons { let delta = v - (probeBase.passReasons[k] ?? 0); if delta > 0 { d.probePassReasons[k] = delta } }
        }
        return d
    }

    // Step recording (guided tests)
    func beginStep() { queue.sync { stats = PadStepStats(startingArmed: coord.model.armed) } }
    func endStep() -> (stats: PadStepStats, armed: Bool, mods: ModifierState, touching: Int) {
        queue.sync { let s = stats ?? PadStepStats(); stats = nil; return (s, coord.model.armed, coord.sync.state, coord.model.touchingCount) }
    }
    func snapshotState() -> (armed: Bool, mods: ModifierState, touching: Int, trusted: Bool) {
        queue.sync { (coord.model.armed, coord.sync.state, coord.model.touchingCount, coord.sync.isVerified) }
    }
}
