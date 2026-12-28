import Foundation
import Testing
@testable import PoCCore

private func good() -> LiveSessionInput {
    var i = LiveSessionInput(); i.claims = 3; i.hardCapReleases = 1; i.maxClaimNs = 5_003_000_000
    i.releases = ["hardCap": 1, "permitDenied(notArmed)": 2]; i.droppedEvents = 400; i.ordinaryEvents = 900; i.authorizeAttempts = 3; i.explained = 4
    return i
}
private func failed(_ i: LiveSessionInput) -> [String] { LiveSession.evaluate(i).checks.filter { !$0.passed }.map(\.id) }

@Suite struct LiveSessionEvaluationTests {
    @Test func aHealthySessionPasses() {
        let r = LiveSession.evaluate(good())
        #expect(r.outcome == .passed && r.checks.allSatisfy(\.passed) && r.checks.count == 9)
    }

    @Test func aSessionWithNoClaimIsIncomplete_notPassed() {
        var i = LiveSessionInput(); i.authorizeAttempts = 0
        let r = LiveSession.evaluate(i)
        guard case .incomplete(let why) = r.outcome else { Issue.record("expected incomplete, got \(r.outcome)"); return }
        #expect(why.contains("NO claim") && r.checks.count == 8)
    }

    @Test func aClaimLongerThanTheCapFails_butTheMeasuredReleasesPass() {
        var i = good(); i.maxClaimNs = 5_004_000_000; #expect(failed(i).isEmpty)
        i.maxClaimNs = 5_200_000_000; #expect(failed(i) == ["L1"])
        i.maxClaimNs = 7_000_000_000; #expect(LiveSession.evaluate(i).outcome == .failed)
    }

    @Test func claimsThatDroppedNothingFail() {
        var i = good(); i.droppedEvents = 0
        #expect(failed(i) == ["L9"])
    }

    @Test func anyTimeoutUnexplainedNotificationOrBridgeFailureFails() {
        var i = good(); i.timeouts = 1; #expect(failed(i) == ["L3"])
        i = good(); i.unexplained = 1; #expect(failed(i) == ["L4"])
        i = good(); i.bridgeFailures = ["disabledByUser"]; #expect(failed(i) == ["L5"])
    }

    @Test func authorisationMustMatchTheClaims() {
        var i = good(); i.authorizeAttempts = 4; #expect(failed(i) == ["L6"])
        i = good(); i.authorizeAttempts = 2; #expect(failed(i) == ["L6"])
    }

    @Test func anUncleanTeardownOrLeftoversFail() {
        var i = good(); i.teardownClean = false; #expect(failed(i) == ["L7"])
        i = good(); i.finalTapEnabled = true; #expect(failed(i) == ["L8"])
        i = good(); i.finalAuthorized = true; #expect(failed(i) == ["L8"])
        i = good(); i.finalGeneration = 7; #expect(failed(i) == ["L8"])
    }

    @Test func aTapThatCouldNotBeCreatedIsNotARun() {
        var i = LiveSessionInput(); i.tapCreated = false
        if case .notRun = LiveSession.evaluate(i).outcome {} else { Issue.record("expected notRun") }
    }

    @Test func hardCapReleasesCannotExceedClaims() {
        var i = good(); i.hardCapReleases = 4; #expect(failed(i) == ["L2"])
    }
}
