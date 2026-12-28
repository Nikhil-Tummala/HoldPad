import Foundation
import Testing
@testable import PoCCore

// The guided dry-run's automatic checks, tested on synthetic step data: each step passes on the data a correct run would
// produce, fails on "nothing happened" (unless nothing is the right answer) and on targeted near-misses.

private let key = ContactKey(device: 0, id: 1)
private func step(_ id: String) -> DryGuidedStep { DryGuidedScript.steps().first { $0.id == id }! }
private func failed(_ id: String, _ d: DryStepData) -> [String] { step(id).evaluate(d).filter { $0.passed == false }.map(\.name) }
private func s(_ n: Double) -> UInt64 { UInt64(n * 1e9) }

private func claimThenRelease(_ reason: ReleaseReason, after sec: Double = 2) -> [SafetyEvent] {
    [.began(gen: 1, key: key), .released(reason, durationNs: s(sec))]
}
private func data(safety: [SafetyEvent] = [], ends: [CandidateEndReason] = [], emergencies: [EmergencyTrigger] = [], configure: (inout DryStepData) -> Void = { _ in }) -> DryStepData {
    var d = DryStepData(); d.safety = safety; d.pad.candidateEnds = ends; d.emergencies = emergencies; configure(&d); return d
}

@Suite struct DryGuidedScriptTests {
    @Test func everyStepHasAUniqueIdAndInstructions() {
        let steps = DryGuidedScript.steps()
        #expect(Set(steps.map(\.id)).count == steps.count && steps.count == 12)
        #expect(steps.allSatisfy { !$0.instruction.isEmpty && !$0.title.isEmpty })
        #expect(steps.filter { $0.reenableAfter }.map(\.id) == ["emergency-escape", "emergency-chord"])
        #expect(step("engine-stall").setup == .armStall(ms: 700))
    }

    @Test func idleAndNoFalseTriggerPassOnNothingAndFailOnAnything() {
        #expect(failed("idle", DryStepData()).isEmpty && failed("emergency-none", DryStepData()).isEmpty)
        #expect(!failed("idle", data(safety: [.began(gen: 1, key: key)])).isEmpty)
        #expect(!failed("emergency-none", data(emergencies: [.escapeTriple])).isEmpty)
        #expect(!failed("emergency-none", data { $0.emergencyLatchedAtEnd = true }).isEmpty)
    }

    @Test func basicClaim() {
        let good = data(safety: claimThenRelease(.permitDenied(.noCandidate))) { $0.probeDrops = 1; $0.probePassReasons = ["passNoClaim": 1] }
        #expect(failed("basic-claim", good).isEmpty)
        #expect(!failed("basic-claim", DryStepData()).isEmpty)
        #expect(!failed("basic-claim", data(safety: claimThenRelease(.permitDenied(.noCandidate)))).isEmpty)     // probe never dropped
        var armed = good; armed.armedAtEnd = true
        #expect(failed("basic-claim", armed).contains("pad ended disarmed"))
    }

    @Test func releaseKeyAndSecondFinger() {
        #expect(failed("release-key", data(safety: claimThenRelease(.permitDenied(.notArmed)), ends: [.modifierReleased])).isEmpty)
        #expect(!failed("release-key", data(safety: claimThenRelease(.permitDenied(.noCandidate)), ends: [.lifted])).isEmpty)        // ended by lifting, not by the key
        #expect(failed("second-finger", data(safety: claimThenRelease(.permitDenied(.noCandidate)), ends: [.secondFinger])).isEmpty)
        #expect(!failed("second-finger", data(safety: claimThenRelease(.permitDenied(.noCandidate)), ends: [.lifted])).isEmpty)
    }

    @Test func touchBeforeKeyNeverClaims() {
        let good = data { $0.pad.ineligibleDowns = 1; $0.pad.eligibleDowns = 0 }
        #expect(failed("touch-before-key", good).isEmpty)
        #expect(!failed("touch-before-key", data(safety: [.began(gen: 1, key: key)]) { $0.pad.eligibleDowns = 1 }).isEmpty)
        #expect(!failed("touch-before-key", DryStepData()).isEmpty)                                    // no finger at all is not a test of anything
    }

    @Test func naturalSpeedNeedsMostAttemptsToClaim() {
        func claims(_ n: Int) -> DryStepData { data(safety: (0..<n).flatMap { _ in claimThenRelease(.permitDenied(.noCandidate), after: 1) }) }
        #expect(failed("natural-speed", claims(3)).isEmpty && failed("natural-speed", claims(2)).isEmpty)
        #expect(!failed("natural-speed", claims(1)).isEmpty)
    }

    @Test func hardCap() {
        let good = data(safety: [.began(gen: 1, key: key), .released(.hardCap, durationNs: s(5.008)), .began(gen: 2, key: key), .released(.permitDenied(.noCandidate), durationNs: s(1))]) {
            $0.probePassReasons = ["passHardExpired": 1]; $0.probeMaxDropNs = s(5.001)
        }
        #expect(failed("hard-cap", good).isEmpty)
        var early = good; early.safety[1] = .released(.hardCap, durationNs: s(4.9))
        #expect(failed("hard-cap", early).first?.contains("5 s cap") == true)
        var reclaimed = good; reclaimed.safety += [.began(gen: 3, key: key)]                           // a third claim: the cap was bypassed
        #expect(failed("hard-cap", reclaimed).contains { $0.contains("ONE more claim") })
        var long = good; long.probeMaxDropNs = s(5.2)
        #expect(failed("hard-cap", long).contains { $0.contains("no drop episode") })
        var noPass = good; noPass.probePassReasons = [:]
        #expect(!failed("hard-cap", noPass).isEmpty)
    }

    @Test func emergencySteps() {
        let esc = data(safety: [.began(gen: 1, key: key), .released(.emergency, durationNs: s(1))], emergencies: [.escapeTriple]) { $0.emergencyLatchedAtEnd = true }
        #expect(failed("emergency-escape", esc).isEmpty)
        #expect(!failed("emergency-escape", data(emergencies: [.modifierChord]) { $0.emergencyLatchedAtEnd = true }).isEmpty)   // wrong gesture
        #expect(!failed("emergency-escape", data(emergencies: [.escapeTriple]) { $0.emergencyLatchedAtEnd = true }).isEmpty)     // no claim was released by it
        #expect(failed("emergency-chord", data(emergencies: [.modifierChord]) { $0.emergencyLatchedAtEnd = true }).isEmpty)
        #expect(!failed("emergency-chord", data(emergencies: [.escapeTriple, .escapeTriple]) { $0.emergencyLatchedAtEnd = true }).isEmpty)
    }

    @Test func sleepWake() {
        let good = data(safety: claimThenRelease(.permitDenied(.noCandidate), after: 1)) { $0.sleeps = 1; $0.wakes = 1; $0.trustRestored = 1 }
        #expect(failed("sleep-wake", good).isEmpty)
        var noWake = good; noWake.wakes = 0
        #expect(!failed("sleep-wake", noWake).isEmpty)
        var untrusted = good; untrusted.trustedAtEnd = false
        #expect(!failed("sleep-wake", untrusted).isEmpty)
    }

    @Test func engineStall() {
        let good = data(safety: [.began(gen: 1, key: key), .released(.revokedExternally, durationNs: s(1))]) {
            $0.stallsInjected = 1; $0.probePassReasons = ["passSoftExpired": 1]; $0.watchdogCancels = 1
        }
        #expect(failed("engine-stall", good).isEmpty)
        var noWatchdog = good; noWatchdog.watchdogCancels = 0
        #expect(failed("engine-stall", noWatchdog).contains { $0.contains("watchdog") })
        var restarted = good; restarted.safety += [.began(gen: 2, key: key)]
        #expect(!failed("engine-stall", restarted).isEmpty)                                            // the same finger must not restart
        // the interleaving seen on real hardware: the first post-stall evaluation releases with a stale-data denial instead of revokedExternally
        let staleRelease = data(safety: [.began(gen: 1, key: key), .released(.permitDenied(.modifierStale), durationNs: s(1))]) {
            $0.stallsInjected = 1; $0.probePassReasons = ["passSoftExpired": 1]; $0.watchdogCancels = 1
        }
        #expect(failed("engine-stall", staleRelease).isEmpty)
        var hardwareBug = staleRelease; hardwareBug.safety += [.began(gen: 2, key: key), .released(.hardCap, durationNs: s(5))]   // what the first guided run recorded
        #expect(failed("engine-stall", hardwareBug).contains { $0.contains("did NOT restart") })
        let unrelatedRelease = data(safety: [.began(gen: 1, key: key), .released(.permitDenied(.noCandidate), durationNs: s(1))]) {
            $0.stallsInjected = 1; $0.probePassReasons = ["passSoftExpired": 1]; $0.watchdogCancels = 1
        }
        #expect(!failed("engine-stall", unrelatedRelease).isEmpty)                                    // a plain lift is not evidence that the lapse was handled
        #expect(!failed("engine-stall", DryStepData()).isEmpty)
    }

    @Test func commonChecksCatchALeftoverClaimAndViolatedInvariants() {
        var leftover = DryStepData(); leftover.phaseAtEnd = .claiming(gen: 1, key: key, startNs: 1)
        #expect(failed("idle", leftover).contains { $0.contains("nothing left claiming") })
        var bad = DryStepData(); bad.pad.claimsWhileDisarmed = 1
        #expect(failed("idle", bad).contains { $0.contains("safety invariants") })
        #expect(failed("idle", data(emergencies: [.escapeTriple])).contains { $0.contains("no emergency") })
    }
}
