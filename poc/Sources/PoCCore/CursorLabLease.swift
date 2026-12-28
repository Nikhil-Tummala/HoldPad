/// The foreground lab's recovery deadline is absolute. Expired leases cannot be revived by queued IPC.
public struct CursorLabLease: Sendable {
    public let deadline: UInt64
    public private(set) var softDeadline: UInt64

    public init?(now: UInt64, deadline: UInt64, softDeadline: UInt64) {
        guard deadline > now, deadline - now <= CursorAssociationPulse.maxDurationNs,
              softDeadline > now, softDeadline - now <= SuppressionState.softWindowNs else { return nil }
        self.deadline = deadline
        self.softDeadline = softDeadline
    }

    public func permits(at now: UInt64) -> Bool { now < deadline && now < softDeadline }

    public mutating func renew(now: UInt64, until next: UInt64) -> Bool {
        guard permits(at: now), next >= softDeadline, next > now,
              next - now <= SuppressionState.softWindowNs else { return false }
        softDeadline = next
        return true
    }

    public static func acceptsFocus(caller: Int32, frontmost: Int32?, active: Bool, keyWindow: Bool) -> Bool {
        caller > 0 && frontmost == caller && active && keyWindow
    }
}
