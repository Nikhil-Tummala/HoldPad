/// The one-shot worker policy. The executable supplies the platform call and a wait bounded by the lease.
public enum CursorAssociationPulse {
    public static let maxDurationNs: UInt64 = 1_000_000_000

    public struct Result: Equatable, Sendable {
        public let disconnectStatus: Int32?
        public let disconnectedAt: UInt64?
        public let reconnectStartedAt: UInt64?
        public let reconnectedAt: UInt64?
        public let reconnectStatus: Int32?
    }

    public static func run(deadline: UInt64, now: () -> UInt64, cancelled: () -> Bool,
                           setConnected: (Bool) -> Int32, waitForRelease: (UInt64) -> Void) -> Result {
        let start = now()
        guard deadline > start, deadline - start <= maxDurationNs, !cancelled() else {
            return Result(disconnectStatus: nil, disconnectedAt: nil, reconnectStartedAt: nil, reconnectedAt: nil, reconnectStatus: nil)
        }
        let disconnect = setConnected(false)
        let disconnectedAt = now()
        if disconnect == 0 { waitForRelease(deadline) }
        // Even a failed disconnect is followed by an explicit restore attempt.
        let reconnectStartedAt = now()
        let reconnect = setConnected(true)
        return Result(disconnectStatus: disconnect, disconnectedAt: disconnectedAt,
                      reconnectStartedAt: reconnectStartedAt, reconnectedAt: now(), reconnectStatus: reconnect)
    }
}
