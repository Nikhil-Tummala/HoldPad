import Foundation

public enum MediaAction: String, Codable, CaseIterable, Sendable {
    case previous, playPause, next

    public var title: String {
        switch self {
        case .previous: "Previous Track"
        case .playPause: "Play/Pause"
        case .next: "Next Track"
        }
    }
}

/// Top, left-to-right: previous, play/pause, next. The two outside widths bound the centre;
/// the same fractions and boundary rules are used by the preview and the tap recognizer.
public struct MediaStrip: Codable, Equatable, Sendable {
    public static let heightRange = 0.08...0.28
    public static let sideWidthRange = 0.15...0.42
    public var enabled = false
    public var height = 0.15
    public var previousWidth = 1.0 / 3
    public var nextWidth = 1.0 / 3
    public var previous = true
    public var playPause = true
    public var next = true

    public init() {}

    public var normalized: Self {
        func bounded(_ value: Double, in range: ClosedRange<Double>, fallback: Double) -> Double {
            value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
        }
        var result = self
        result.height = bounded(height, in: Self.heightRange, fallback: Self().height)
        result.previousWidth = bounded(previousWidth, in: Self.sideWidthRange, fallback: Self().previousWidth)
        result.nextWidth = bounded(nextWidth, in: Self.sideWidthRange, fallback: Self().nextWidth)
        return result
    }

    public var hasEnabledAction: Bool { enabled && (previous || playPause || next) }

    public func action(x: Float, y: Float, geometry: ZoneGeometry) -> MediaAction? {
        guard enabled, geometry.zone(x: x, y: y) == .top else { return nil }
        if x < Float(previousWidth) { return previous ? .previous : nil }
        if x >= 1 - Float(nextWidth) { return next ? .next : nil }
        return playPause ? .playPause : nil
    }
}

/// Discrete counterpart to SystemActionDriving. The driver prepares the entire operation and
/// checks the supplied authorisation immediately before emitting anything.
public protocol MediaActionDriving: AnyObject {
    var canPostMediaEvents: Bool { get }
    func perform(_ action: MediaAction, authorize: () -> Bool) throws -> Bool
}

public enum MediaUpdate: Equatable, Sendable {
    case requested(MediaAction)      // the OS decides which player, if any, responds
    case permissionRequired
    case failed(MediaAction, String)
}

/// Pure tap recognition. Consumes the same atomic frames and eligibility permit as the sliders.
/// A new contact owns one fixed media zone and never dispatches anything until its lift.
public struct MediaTapRecognizer {
    // A short deliberate tap, never a held finger. About 2.5% of the pad filters out a slide.
    public static let minimumTapNs: UInt64 = 20_000_000
    public static let maximumTapNs: UInt64 = 220_000_000
    public static let movementTolerance: Float = 0.025

    struct Tap {
        let key: ContactKey
        let action: MediaAction
        let x: Float
        let y: Float
        let downAt: UInt64
        var lastFrameAt: UInt64
    }

    private var tap: Tap?
    private let strip: MediaStrip
    private let geometry: ZoneGeometry

    public init(strip: MediaStrip, geometry: ZoneGeometry) {
        self.strip = strip.normalized
        self.geometry = geometry
    }

    public mutating func update(before: SuppressionPermit, after: SuppressionPermit, input: PadCoordinator.Input,
                                canAct: Bool, maxFrameLagNs: UInt64, mayBegin: () -> Bool = { true }) -> MediaAction? {
        guard canAct else { tap = nil; return nil }
        guard case .touchFrame(let device, let events, let at, let received) = input else {
            // A timer or modifier event may end an existing contact, but can never start a tap.
            if tap != nil, !ownsContact(after) { tap = nil }
            return nil
        }
        guard received >= at, received - at <= maxFrameLagNs else { tap = nil; return nil }

        if let current = tap {
            guard ownsContact(before), device == current.key.device, at > current.lastFrameAt,
                  at - current.downAt <= Self.maximumTapNs else { tap = nil; return nil }
            if events.isEmpty {
                if ownsContact(after) { tap?.lastFrameAt = at } else { tap = nil }
                return nil
            }
            // A second finger can land in the same frame as the lift. Require only our contact.
            guard events.count == 1, let event = events.first, event.deviceIndex == device,
                  event.identifier == current.key.id, staysInZone(event, tap: current) else { tap = nil; return nil }
            switch event.kind {
            case .move where ownsContact(after): tap?.lastFrameAt = at
            case .up where after == .denied(.noCandidate) && at - current.downAt >= Self.minimumTapNs:
                tap = nil
                return current.action
            default: tap = nil
            }
            return nil
        }

        guard events.count == 1, let event = events.first, event.deviceIndex == device, event.kind == .down,
              !event.joinedMidTouch, case .allowed(let candidate) = after, candidate.zone == .top,
              candidate.key.device == device, candidate.key.id == event.identifier,
              let action = strip.action(x: event.x, y: event.y, geometry: geometry), mayBegin() else { return nil }
        tap = Tap(key: candidate.key, action: action, x: event.x, y: event.y, downAt: at, lastFrameAt: at)
        return nil
    }

    private func ownsContact(_ permit: SuppressionPermit) -> Bool {
        guard case .allowed(let candidate) = permit else { return false }
        return candidate.zone == .top && candidate.key == tap?.key
    }

    private func staysInZone(_ event: TouchEvent, tap: Tap) -> Bool {
        let dx = event.x - tap.x, dy = event.y - tap.y
        return dx * dx + dy * dy <= Self.movementTolerance * Self.movementTolerance
            && strip.action(x: event.x, y: event.y, geometry: geometry) == tap.action
    }
}

/// Engine-queue-owned bridge. Denied permission never posts an action or affects the slider path.
public struct MediaActionSession {
    private var recognizer: MediaTapRecognizer
    private let driver: any MediaActionDriving

    public init(strip: MediaStrip, geometry: ZoneGeometry, driver: any MediaActionDriving) {
        recognizer = MediaTapRecognizer(strip: strip, geometry: geometry)
        self.driver = driver
    }

    public mutating func update(before: SuppressionPermit, after: SuppressionPermit, input: PadCoordinator.Input,
                                canAct: Bool, maxFrameLagNs: UInt64, authorize: (UInt64) -> Bool) -> MediaUpdate? {
        var deniedAtDown = false
        let action = recognizer.update(before: before, after: after, input: input, canAct: canAct, maxFrameLagNs: maxFrameLagNs) {
            deniedAtDown = !driver.canPostMediaEvents
            return !deniedAtDown
        }
        if deniedAtDown { return .permissionRequired }
        guard let action, case .touchFrame(_, _, let at, _) = input else { return nil }
        guard driver.canPostMediaEvents else { return .permissionRequired }
        do {
            return try driver.perform(action, authorize: { authorize(at) }) ? .requested(action) : nil
        } catch { return .failed(action, "\(error)") }
    }
}
