import Foundation
import Testing
@testable import PoCCore

// `tap-compare` logic against a FAKE driver. No event tap exists in this file or in the test process.

private let ms: UInt64 = 1_000_000
private let userInput = TapContextHandle.disabledByUserInputType

/// A stamp set that matches each variant's definition exactly (what a correct real run would record). Times in ms on a fake clock.
private func validStamps(_ id: String) -> CompareStamps {
    var s = CompareStamps(); s.createdAtNs = 1_000 * ms; s.sourceAddedAtNs = 1_001 * ms; s.runLoopEnteredAtNs = 1_005 * ms
    switch id {
    case "V1": s.disableCallsNs = [1_000 * ms + 500_000]; s.sourceAddedAtNs = 1_002 * ms; s.runLoopEnteredAtNs = 1_006 * ms
    case "V1b": s.disableCallsNs = [1_002 * ms]; s.runLoopEnteredAtNs = 1_006 * ms
    case "V2": s.disableCallsNs = [1_600 * ms]
    case "V3": s.sourceAddedAtNs = 1_035 * ms; s.runLoopEnteredAtNs = 1_040 * ms
    case "V4": s.disableCallsNs = [1_600 * ms, 2_700 * ms]; s.enableCallsNs = [2_150 * ms]
    default: break
    }
    return s
}

private final class FakeCompareDriver: CompareTapDriving, @unchecked Sendable {
    let context: TapContextHandle
    var startResult = true
    var stopResult: StopResult = .clean
    var onStart: (() -> Void)?
    var onPerform: ((CompareLaterStep) -> Void)?
    var performResult = true
    var stampsToReport: CompareStamps
    /// If set, the run-loop-entered stamp only appears after this many reads of `stamps` (simulates a slow run-loop start).
    var enteredAfterReads: Int?
    private var reads = 0
    var enabledAtEnd = false
    private(set) var log: [String] = []
    init(_ id: String, passThrough: Bool = true) {
        let s = SuppressionState(); context = passThrough ? s.makePassThroughTapContext() : s.makeTapContext()
        stampsToReport = validStamps(id)
    }
    var stamps: CompareStamps {
        reads += 1
        var s = stampsToReport
        if let n = enteredAfterReads, reads <= n { s.runLoopEnteredAtNs = 0 }
        return s
    }
    func start() -> Bool { log.append("start"); onStart?(); return startResult }
    func perform(_ step: CompareLaterStep) -> Bool { log.append("\(step)"); onPerform?(step); return performResult }
    func tapIsEnabled() -> Bool { enabledAtEnd }
    func stopTap() -> StopResult { log.append("stop"); return stopResult }
}

private func variant(_ id: String) -> CompareVariant { TapCompare.variants.first { $0.id == id }! }
private func result(_ id: String, userInput ui: Bool = false, timeout: Bool = false, at: UInt64 = 1_650 * ms, stamps: CompareStamps? = nil, clean: Bool = true) -> VariantResult {
    var r = VariantResult(id: id); r.started = true; r.stopResult = clean ? .clean : .timedOut; r.stamps = stamps ?? validStamps(id)
    if ui { r.pseudoEvents.append((userInput, at)) }
    if timeout { r.pseudoEvents.append((timeoutType, at + ms)) }
    r.pseudoCount = UInt32(r.pseudoEvents.count); r.eventsSeen = UInt64(r.pseudoEvents.count)
    return r
}
private func all(_ positives: Set<String>, timeouts: Set<String> = [], v2At: UInt64 = 1_650 * ms) -> [VariantResult] {
    TapCompare.variants.map { v in result(v.id, userInput: positives.contains(v.id), timeout: timeouts.contains(v.id), at: v.id == "V2" ? v2At : 1_100 * ms) }
}
private func text(_ r: [VariantResult]) -> String { TapCompare.interpret(r).joined(separator: "\n") }

@Suite struct TapCompareVariantTests {
    @Test func theSixVariantsAreExactlyTheOnesAgreedInAdvance_inOrder() {
        #expect(TapCompare.variants.map(\.id) == ["V0", "V1", "V1b", "V2", "V3", "V4"])
        #expect(variant("V0").setup == [.create, .addSource] && variant("V0").later.isEmpty)
        #expect(variant("V1").setup == [.create, .disable, .addSource])
        #expect(variant("V1b").setup == [.create, .addSource, .disable])
        #expect(variant("V2").setup == [.create, .addSource] && variant("V2").later == [.waitMs(500), .disable])
        #expect(variant("V3").setup == [.create, .waitMs(30), .addSource] && variant("V3").later.isEmpty)
        #expect(variant("V4").later == [.waitMs(500), .disable, .waitMs(500), .enable, .waitMs(500), .disable])
    }

    @Test func everyVariantCreatesFirstAndAddsASource_onlyV0AndV3NeverDisable_onlyV4Enables() {
        for v in TapCompare.variants {
            #expect(v.setup.first == .create && v.setup.contains(.addSource), "\(v.id)")
            let disables = v.setup.contains(.disable) || v.later.contains(.disable)
            #expect(disables == !["V0", "V3"].contains(v.id), "\(v.id)")
            #expect((v.setup.contains(.enable) || v.later.contains(.enable)) == (v.id == "V4"), "\(v.id)")
            #expect(v.holdMs >= 2000, "\(v.id)")
        }
        #expect(TapCompare.variants.reduce(0) { $0 + $1.plannedDurationMs } <= 30_000)
    }

    @Test func aCorrectSequenceHasNoProblems_forEveryVariant() {
        for v in TapCompare.variants { #expect(TapCompare.problems(forVariant: v.id, stamps: validStamps(v.id)).isEmpty, "\(v.id)") }
    }
}

@Suite struct TapCompareRunnerTests {
    @Test func laterStepsRunInOrderAfterStart_countsAreReadBeforeTeardown_andTeardownRunsOnce() {
        let d = FakeCompareDriver("V4")
        d.onPerform = { if $0 == .disable { _ = d.context.shouldDrop(typeRaw: userInput, nowNs: 5) } }
        var sleeps: [Int] = []
        let r = TapCompare.run(variant("V4"), driver: d, sleep: { sleeps.append($0); return true })
        #expect(d.log == ["start", "disable", "enable", "disable", "stop"])
        #expect(sleeps == [500, 500, 500, 2000])
        #expect(r.completed && r.userInputCount == 2 && r.pseudoEvents.count == 2 && r.eventsSeen == 2 && r.nonPseudoEvents == 0)
    }

    @Test func aContextThatIsNotPassThroughOnlyIsRefusedBeforeAnythingIsStarted() {
        let d = FakeCompareDriver("V0", passThrough: false)
        let r = TapCompare.run(variant("V0"), driver: d, sleep: { _ in true })
        #expect(r.refused != nil && !r.started && !r.completed && d.log.isEmpty)
    }

    @Test func aTapThatCannotBeStartedIsReportedAndNothingIsStopped() {
        let d = FakeCompareDriver("V1"); d.startResult = false
        let r = TapCompare.run(variant("V1"), driver: d, sleep: { _ in true })
        #expect(!r.started && !r.completed && d.log == ["start"])
        #expect(TapCompare.describe(r).contains("NOT RUN"))
    }

    @Test func anInterruptStillTearsDownOnce_andIsNeverReportedAsCompleted() {
        for cut in 0..<2 {                                  // V2 sleeps twice: the 500 ms wait and the hold
            let d = FakeCompareDriver("V2"); var n = 0
            let r = TapCompare.run(variant("V2"), driver: d, sleep: { _ in n += 1; return n <= cut })
            #expect(r.interrupted && !r.completed && d.log.filter { $0 == "stop" }.count == 1, "cut \(cut)")
        }
    }

    @Test func anUncleanTeardownIsNotCompleted() {
        let d = FakeCompareDriver("V0"); d.stopResult = .cleanupDeferred
        let r = TapCompare.run(variant("V0"), driver: d, sleep: { _ in true })
        #expect(r.started && !r.completed && r.stopResult == .cleanupDeferred)
    }

    @Test func ordinaryEventsAreCountedSeparatelyFromPseudoEvents() {
        let d = FakeCompareDriver("V0")
        d.onStart = { _ = d.context.shouldDrop(typeRaw: 5, nowNs: 1); _ = d.context.shouldDrop(typeRaw: 5, nowNs: 2) }
        let r = TapCompare.run(variant("V0"), driver: d, sleep: { _ in true })
        #expect(r.eventsSeen == 2 && r.pseudoCount == 0 && r.nonPseudoEvents == 2 && !r.userInputPositive)
    }

    @Test func thePseudoEventLogKeepsArrivalOrderForTheFirstEightAndStillCountsBeyond() {
        let ctx = SuppressionState().makePassThroughTapContext()
        for i in 0..<10 { _ = ctx.shouldDrop(typeRaw: i % 2 == 0 ? userInput : timeoutType, nowNs: UInt64(100 + i)) }
        #expect(ctx.pseudoEventCount == 10 && ctx.pseudoEvents.count == 8)
        #expect(ctx.pseudoEvents.map(\.atNs) == (0..<8).map { UInt64(100 + $0) })
        #expect(ctx.pseudoEvents[0].type == userInput && ctx.pseudoEvents[1].type == timeoutType)
    }

    // MARK: correction 1 — enable/disable return values are checked

    @Test func aDisableOrEnableThatDoesNotReachTheRequestedStateMakesTheVariantIncomplete() {
        for id in ["V2", "V4"] {
            let d = FakeCompareDriver(id); d.performResult = false
            let r = TapCompare.run(variant(id), driver: d, sleep: { _ in true })
            #expect(!r.transitionFailures.isEmpty && !r.completed, "\(id)")
            #expect(r.incompleteReasons.contains { $0.contains("did not leave the tap in the requested state") }, "\(id)")
            #expect(d.log.last == "stop", "teardown still runs for \(id)")
        }
        let ok = FakeCompareDriver("V4"); #expect(TapCompare.run(variant("V4"), driver: ok, sleep: { _ in true }).transitionFailures.isEmpty)
    }

    @Test func aFailedSetupTransitionRecordedByTheDriverMakesTheVariantIncomplete() {
        for id in ["V1", "V1b"] {
            let d = FakeCompareDriver(id); d.stampsToReport.failedTransitions = ["disable (setup) left the tap enabled"]
            let r = TapCompare.run(variant(id), driver: d, sleep: { _ in true })
            #expect(!r.completed && r.problems.contains { $0.contains("transition failed") }, "\(id)")
        }
    }

    @Test func oneFailedTransitionAnywhereBlocksEveryConclusion() {
        var rs = all(["V1", "V2"]); rs[3].transitionFailures = ["disable did not leave the tap in the requested state"]
        let t = text(rs)
        #expect(t.hasPrefix("INCOMPLETE") && t.contains("V2") && !t.contains("hypothesis"))
    }

    // MARK: correction 3 — the run loop must actually have been entered

    @Test func theRunnerWaitsForTheRunLoopEntryBeforeAnyServicedStep_andPerformsThemOnceItIsConfirmed() {
        let d = FakeCompareDriver("V2"); d.enteredAfterReads = 5
        var polls = 0
        let r = TapCompare.run(variant("V2"), driver: d, sleep: { if $0 == 50 { polls += 1 }; return true })
        #expect(polls > 0 && d.log == ["start", "disable", "stop"] && r.completed)
    }

    @Test func ifTheRunLoopIsNeverEnteredTheServicedStepsAreNotPerformedAndTheVariantIsIncomplete() {
        for id in ["V2", "V4"] {
            let d = FakeCompareDriver(id); d.stampsToReport.runLoopEnteredAtNs = 0
            let r = TapCompare.run(variant(id), driver: d, sleep: { _ in true })
            #expect(d.log == ["start", "stop"], "no disable/enable may be issued: \(id)")
            #expect(!r.completed && r.incompleteReasons.contains { $0.contains("run loop") }, "\(id)")
        }
    }

    @Test func aServicedDisableStampedBeforeTheRunLoopEntryIsNotAServicedDisableExperiment() {
        var s = validStamps("V2"); s.disableCallsNs = [1_003 * ms]                       // before entry at 1005
        #expect(TapCompare.problems(forVariant: "V2", stamps: s).contains { $0.contains("not a serviced-disable experiment") })
        var s4 = validStamps("V4"); s4.enableCallsNs = [1_004 * ms]
        #expect(TapCompare.problems(forVariant: "V4", stamps: s4).contains { $0.contains("not a serviced-disable experiment") })
        var rs = all(["V2"]); rs[3].stamps = s
        #expect(text(rs).hasPrefix("INCOMPLETE") && !text(rs).contains("hypothesis A"))
    }

    @Test func otherSequenceDefectsAreCaught() {
        var none = validStamps("V2"); none.runLoopEnteredAtNs = 0
        #expect(TapCompare.problems(forVariant: "V0", stamps: none).contains { $0.contains("never confirmed entered") })
        var v0 = validStamps("V0"); v0.disableCallsNs = [1_002 * ms]
        #expect(!TapCompare.problems(forVariant: "V0", stamps: v0).isEmpty)
        var v1 = validStamps("V1"); v1.disableCallsNs = [1_003 * ms]                      // after the source at 1002
        #expect(TapCompare.problems(forVariant: "V1", stamps: v1).contains { $0.contains("did not precede") })
        var v1b = validStamps("V1b"); v1b.disableCallsNs = [1_008 * ms]                   // after the loop was entered at 1006
        #expect(TapCompare.problems(forVariant: "V1b", stamps: v1b).contains { $0.contains("AFTER the run loop") })
        var v3 = validStamps("V3"); v3.sourceAddedAtNs = 1_010 * ms
        #expect(TapCompare.problems(forVariant: "V3", stamps: v3).contains { $0.contains("shorter than 25 ms") })
        var v4 = validStamps("V4"); v4.disableCallsNs = [1_600 * ms, 1_700 * ms]; v4.enableCallsNs = [2_150 * ms]
        #expect(TapCompare.problems(forVariant: "V4", stamps: v4).contains { $0.contains("order was not as defined") })
    }
}

@Suite struct TapCompareReadingTests {
    @Test func serviceDisableOnlyPatternReadsAsConsistentWithTheDisableGeneratingIt_withoutClaimingProof() {
        let t = text(all(["V1", "V1b", "V2", "V4"]))
        #expect(t.contains("hypothesis A") && t.contains("consistent with"))
        #expect(t.contains("delivered after our disable call"))
        #expect(!t.contains("proves") && !t.contains("root cause is"))
    }

    @Test func aServicedDisableWhoseNotificationPredatesTheDisableCallIsInconsistentNotConfirming() {
        let t = text(all(["V2"], v2At: 1_500 * ms))
        #expect(t.contains("inconsistent") && t.contains("inconclusive"))
    }

    @Test func theCreationWindowPatternIsReportedAsSufficientWhenV3IsPositiveAndV0IsNot() {
        let t = text(all(["V1", "V3"]))
        #expect(t.contains("hypothesis C") && t.contains("SUFFICIENT") && t.contains("may not be needed"))
    }

    @Test func aPositiveControlMeansNeitherOurDisableNorTheCreationOrderExplainsIt() {
        let t = text(all(["V0", "V1", "V2", "V3"]))
        #expect(t.contains("not explained by our disable call or by the creation order"))
        #expect(!t.contains("hypothesis A") && !t.contains("hypothesis C"))
    }

    @Test func onlyEarlyDisablesPositiveReadsAsQueued_andNothingPositiveSaysItCannotTellActiveFromListenOnly() {
        #expect(text(all(["V1"])).contains("queued"))
        #expect(text(all(["V1b"])).contains("queued"))
        let none = text(all([]))
        #expect(none.contains("No variant reproduced") && none.contains("ACTIVE"))
    }

    @Test func anIncompleteOrUncleanVariantMeansNoConclusionAtAll_andSaysWhy() {
        var rs = all(["V2"]); rs.removeLast()
        #expect(text(rs).hasPrefix("INCOMPLETE") && text(rs).contains("V4: not run") && !text(rs).contains("hypothesis"))
        var rs2 = all([]); rs2[2].stopResult = .timedOut
        #expect(text(rs2).hasPrefix("INCOMPLETE") && text(rs2).contains("V1b") && text(rs2).contains("teardown"))
        var rs3 = all([]); rs3[0].interrupted = true
        #expect(text(rs3).hasPrefix("INCOMPLETE") && text(rs3).contains("interrupted"))
    }

    // MARK: correction 2 — tapDisabledByTimeout is not the same evidence as tapDisabledByUserInput

    @Test func aTimeoutIsNeverCountedAsTheUserInputNotification() {
        var r = result("V3", timeout: true)
        #expect(r.timeoutPositive && !r.userInputPositive && r.timeoutCount == 1 && r.userInputCount == 0)
        let t = text(all([], timeouts: ["V3"]))
        #expect(t.contains("SEPARATE PHENOMENON") && t.contains("tapDisabledByTimeout") && t.contains("V3"))
        #expect(t.contains("No variant reproduced tapDisabledByUserInput"), "a timeout alone must not trigger the creation-window reading")
        #expect(!t.contains("hypothesis C"))
        r = result("V2", userInput: true, timeout: true)
        #expect(r.userInputCount == 1 && r.timeoutCount == 1)
    }

    @Test func aTimeoutInTheSamePatternDoesNotChangeTheUserInputReading_butIsReportedSeparately() {
        let with = text(all(["V2"], timeouts: ["V0", "V3"]))
        let without = text(all(["V2"]))
        #expect(with.contains("hypothesis A") && without.contains("hypothesis A"))
        #expect(with.contains("SEPARATE PHENOMENON") && !without.contains("SEPARATE PHENOMENON"))
        #expect(with.contains("V0=false") && with.contains("V3=false"), "timeouts in V0/V3 must not flip the user-input pattern")
    }

    @Test func theDescriptionSeparatesTheTwoTypesAndNamesThem() {
        let d = TapCompare.describe(result("V2", userInput: true, timeout: true))
        #expect(d.contains("POSITIVE for tapDisabledByUserInput") && d.contains("userInput=1 timeout=1") && d.contains("(tapDisabledByUserInput)") && d.contains("(tapDisabledByTimeout)"))
        let n = TapCompare.describe(result("V3", timeout: true))
        #expect(n.contains("negative for tapDisabledByUserInput") && n.contains("timeout=1"))
    }

    @Test func everyReadingEndsWithTheCaveats_includingDeliveryIsNotGenerationAndListenOnlyIsNotActive() {
        for set in [Set<String>(), ["V0"], ["V3"], ["V1"], ["V2", "V4"]] {
            let t = text(all(set))
            #expect(t.contains("delivery time is not generation time") && t.contains("LISTEN-ONLY") && t.contains("do NOT establish that an ACTIVE tap behaves identically") && t.contains("No handling of the notification is changed"), "\(set)")
        }
        #expect(text([]).contains("delivery time is not generation time"))
    }

    @Test func theDescriptionPlacesEachEventRelativeToOurOwnCallsAndTheRunLoopEntry() {
        var s = CompareStamps(); s.createdAtNs = 1_000 * ms; s.sourceAddedAtNs = 1_002 * ms; s.runLoopEnteredAtNs = 1_004 * ms; s.disableCallsNs = [1_003 * ms]
        let d = TapCompare.describe(result("V1", userInput: true, at: 1_010 * ms, stamps: s))
        #expect(d.contains("+10.000 ms after tapCreate returned") && d.contains("+8.000 ms after the source was added"))
        #expect(d.contains("+6.000 ms after the run loop was entered") && d.contains("+7.000 ms after our latest disable call"))
        #expect(TapCompare.describe(result("V0")).contains("negative"))
    }
}
