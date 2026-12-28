import Testing
@testable import PoCCore

@Suite struct CursorLabLeaseTests {
    @Test func theCallingProcessMustOwnTheActiveKeyWindow() {
        #expect(CursorLabLease.acceptsFocus(caller: 42, frontmost: 42, active: true, keyWindow: true))
        #expect(!CursorLabLease.acceptsFocus(caller: 42, frontmost: 43, active: true, keyWindow: true))
        #expect(!CursorLabLease.acceptsFocus(caller: 42, frontmost: nil, active: true, keyWindow: true))
        #expect(!CursorLabLease.acceptsFocus(caller: 42, frontmost: 42, active: false, keyWindow: true))
        #expect(!CursorLabLease.acceptsFocus(caller: 42, frontmost: 42, active: true, keyWindow: false))
    }

    @Test func anExpiredLeaseCannotBeRevivedOrExtendedPastTheHardCap() throws {
        var expired = try #require(CursorLabLease(now: 0, deadline: 1_000_000_000, softDeadline: 150_000_000))
        let renewedAfterExpiry = expired.renew(now: 150_000_000, until: 200_000_000)
        #expect(!renewedAfterExpiry)
        #expect(!expired.permits(at: 150_000_000))
        #expect(CursorLabLease(now: 0, deadline: 1_000_000_001, softDeadline: 150_000_000) == nil)
        #expect(CursorLabLease(now: 0, deadline: 1_000_000_000, softDeadline: 150_000_001) == nil)

        var capped = try #require(CursorLabLease(now: 900_000_000, deadline: 1_000_000_000, softDeadline: 990_000_000))
        let fresh = capped.renew(now: 950_000_000, until: 1_100_000_000)
        #expect(fresh && capped.permits(at: 999_999_999))
        #expect(!capped.permits(at: 1_000_000_000))
    }
}
