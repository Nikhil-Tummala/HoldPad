import Foundation

public enum FrameValidity: Sendable, Equatable {
    case valid
    case invalid(String)
    public var isValid: Bool { self == .valid }

    /// A frame may renew heartbeats / sustain a claim ONLY if it decoded, every contact passed the plausibility checks
    /// (finite coordinates, known state, in range) and the tracker saw no anomaly (time regression, jump, out of range).
    public static func evaluate(decode: Result<DecodedFrame, DecodeFailure>, trackerAnomalies: Int) -> FrameValidity {
        switch decode {
        case .failure(let f): return .invalid("decode failure: \(f)")
        case .success(let d):
            if !d.issues.isEmpty { return .invalid("contact issues: \(d.issues)") }
            if trackerAnomalies > 0 { return .invalid("tracker anomalies: \(trackerAnomalies)") }
            return .valid
        }
    }
}
