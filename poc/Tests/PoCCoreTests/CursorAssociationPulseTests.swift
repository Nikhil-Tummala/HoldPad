import Testing
@testable import PoCCore

@Suite struct CursorAssociationPulseTests {
    @Test func expiredOversizedAndCancelledLeasesCannotDisconnect() {
        for (deadline, cancelled) in [(UInt64(10), false), (1_000_000_011, false), (100, true)] {
            let outcome = CursorAssociationPulse.run(deadline: deadline, now: { 10 }, cancelled: { cancelled },
                setConnected: { _ in Issue.record("invalid lease touched the cursor"); return 0 },
                waitForRelease: { _ in Issue.record("invalid lease waited") })
            #expect(outcome.disconnectStatus == nil && outcome.reconnectStatus == nil)
        }
    }

    @Test func releaseWaitIsBoundedByTheOriginalDeadlineAndFollowedByReconnect() {
        var time: UInt64 = 10
        var calls: [Bool] = []
        let outcome = CursorAssociationPulse.run(deadline: 1_000_000_010, now: { time }, cancelled: { false },
            setConnected: { calls.append($0); return 0 }, waitForRelease: { deadline in
                #expect(calls == [false])
                #expect(deadline == 1_000_000_010)
                time = 20  // simulate early pipe EOF from release, crash, or loss of the supervisor
            })
        #expect(calls == [false, true])
        #expect(outcome.disconnectedAt == 10 && outcome.reconnectStartedAt == 20 && outcome.reconnectStatus == 0)
    }

    @Test func bothSystemErrorsArePreservedAndFailedDisconnectStillAttemptsReconnect() {
        var calls: [Bool] = []
        let outcome = CursorAssociationPulse.run(deadline: 100, now: { 10 }, cancelled: { false },
            setConnected: { calls.append($0); return $0 ? -42 : -41 },
            waitForRelease: { _ in Issue.record("disconnect failed; restore without waiting") })
        #expect(calls == [false, true])
        #expect(outcome.disconnectStatus == -41 && outcome.reconnectStatus == -42)
    }
}
