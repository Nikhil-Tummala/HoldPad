import Foundation

public enum SystemSlider: String, CaseIterable, Hashable, Sendable {
    case volume, brightness

    init?(zone: Zone) {
        switch zone {
        case .left: self = .brightness
        case .right: self = .volume
        default: return nil
        }
    }
}

/// A session-scoped driver. Reads and writes address the same pinned hardware target.
public protocol SystemActionDriving: AnyObject {
    func level(_ slider: SystemSlider) throws -> Double
    /// Validate the target first, then ask for authorisation immediately before calling the setter.
    /// A denied authorisation returns false without calling the setter.
    func setLevel(_ level: Double, for slider: SystemSlider, authorize: () -> Bool) throws -> Bool
    /// Restore the original device, even if it is no longer the default output. Verify the result.
    func restoreLevel(_ level: Double, for slider: SystemSlider) throws
}

public struct SliderTuning: Sendable {
    public let sensitivity: Double
    public let reversed: Bool

    public init?(sensitivity: Double = 1.5, reversed: Bool = false) {
        guard (0.25...4).contains(sensitivity) else { return nil }
        self.sensitivity = sensitivity
        self.reversed = reversed
    }
}

public enum SliderUpdate: Equatable, Sendable {
    case level(SystemSlider, Double)
    case failed(SystemSlider, String)
    case restored(SystemSlider, Double)
    case restoreFailed(SystemSlider, original: Double, reason: String)
}

/// Serial, engine-queue-owned consumer of the existing coordinator's post-frame permit. A gesture
/// can start only on a fresh down. A denial drops pending movement; a later move cannot restart it.
public struct SystemSliderSession {
    private struct Gesture {
        let candidate: Candidate
        let slider: SystemSlider
        let startedAt: UInt64
        var lastFrameAt: UInt64
        var lastY: Double
        var target: Double
        let minimum: Double
        var lastSent: Double
        var lastWriteAt: UInt64?
        var engaged = false
    }

    private let driver: any SystemActionDriving
    private let volumeTuning: SliderTuning
    private let brightnessTuning: SliderTuning
    private let originals: [SystemSlider: Double]
    private let restoreOnFinish: Bool
    private var changed: Set<SystemSlider> = []
    private var gesture: Gesture?
    private var closed = false
    private static let settleNs: UInt64 = 65_000_000
    private static let writeIntervalNs: UInt64 = 33_000_000
    private static let deadZone = 0.008

    public init(driver: any SystemActionDriving, tuning: SliderTuning, originals: [SystemSlider: Double],
                brightnessTuning: SliderTuning? = nil, restoreOnFinish: Bool = true) {
        self.driver = driver
        self.volumeTuning = tuning
        self.brightnessTuning = brightnessTuning ?? tuning
        self.originals = originals.filter { (0...1).contains($0.value) }
        self.restoreOnFinish = restoreOnFinish
    }

    public mutating func update(permit: SuppressionPermit, input: PadCoordinator.Input, canAct: Bool,
                                maxFrameLagNs: UInt64, mayWrite: (UInt64) -> Bool) -> SliderUpdate? {
        guard !closed, canAct, case .allowed(let candidate) = permit else { gesture = nil; return nil }
        if gesture?.candidate != candidate { gesture = nil }
        guard case .touchFrame(let device, let events, let at, let received) = input, device == candidate.key.device else { return nil }
        guard received >= at, received - at <= maxFrameLagNs else { gesture = nil; return nil }
        let event = events.last { $0.deviceIndex == device && $0.identifier == candidate.key.id }

        if gesture == nil {
            guard let event, event.kind == .down, !event.joinedMidTouch, event.y.isFinite,
                  let slider = SystemSlider(zone: candidate.zone), originals[slider] != nil else { return nil }
            do {
                let baseline = try driver.level(slider)
                guard (0...1).contains(baseline) else { return .failed(slider, "invalid starting level") }
                // Keep the built-in screen visible. A baseline already below 5% can still be restored.
                let minimum = slider == .brightness ? min(0.05, baseline) : 0
                gesture = Gesture(candidate: candidate, slider: slider, startedAt: at, lastFrameAt: at,
                    lastY: Self.clamp(Double(event.y)), target: baseline, minimum: minimum, lastSent: baseline)
            } catch { return .failed(slider, "\(error)") }
            return nil
        }

        guard var current = gesture else { return nil }
        guard at > current.lastFrameAt else { gesture = nil; return nil }
        current.lastFrameAt = at
        if let event, event.kind == .move, event.y.isFinite {
            let y = Self.clamp(Double(event.y))
            let delta = y - current.lastY
            if current.engaged || at - current.startedAt >= Self.settleNs && abs(delta) >= Self.deadZone {
                current.engaged = true
                current.lastY = y
                let tuning = current.slider == .volume ? volumeTuning : brightnessTuning
                let direction = tuning.reversed ? -1.0 : 1.0
                // Discard overshoot so reversing at a limit responds immediately.
                current.target = max(current.minimum, Self.clamp(current.target + delta * tuning.sensitivity * direction))
            }
        }
        guard abs(current.target - current.lastSent) >= 0.001,
              current.lastWriteAt.map({ received >= $0 && received - $0 >= Self.writeIntervalNs }) ?? true else {
            gesture = current
            return nil
        }
        var attempted = false
        defer { if attempted { changed.insert(current.slider) } } // a failed setter can still change hardware
        do {
            let applied = try driver.setLevel(current.target, for: current.slider) {
                attempted = mayWrite(at)
                return attempted
            }
            guard applied else { gesture = nil; return nil }
            current.lastSent = current.target
            current.lastWriteAt = received
            gesture = current
            return .level(current.slider, current.target)
        } catch {
            gesture = nil
            return .failed(current.slider, "\(error)")
        }
    }

    /// No pending slider write is flushed. Restore only channels the session tried to change.
    public mutating func finish() -> [SliderUpdate] {
        guard !closed else { return [] }
        closed = true
        gesture = nil
        guard restoreOnFinish else { return [] }
        return SystemSlider.allCases.compactMap { slider in
            guard changed.contains(slider), let original = originals[slider] else { return nil }
            do {
                try driver.restoreLevel(original, for: slider)
                return .restored(slider, original)
            } catch { return .restoreFailed(slider, original: original, reason: "\(error)") }
        }
    }

    private static func clamp(_ value: Double) -> Double { max(0, min(1, value)) }
}
