/// Result of stopping something that owns a thread or callbacks. Never ignore a timeout.
public enum StopResult: Sendable, Equatable {
    /// Callbacks drained and any worker thread joined.
    case clean
    /// Called from inside a callback: cleanup runs when that callback returns.
    case cleanupDeferred
    /// A callback or thread failed to finish in time. Its resources remain retained.
    case timedOut
}
