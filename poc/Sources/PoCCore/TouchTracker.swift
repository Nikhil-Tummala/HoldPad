import Foundation

public struct TouchEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case down
        case move
        case up(UpReason)
    }
    public enum UpReason: Sendable, Equatable {
        case stateLeftTouching   // state changed away from makeTouch/touching while still reported
        case vanished            // contact no longer present in the frame
    }
    public var kind: Kind
    public var deviceIndex: Int
    public var identifier: Int32
    public var x: Float
    public var y: Float
    public var timestamp: Double
    /// True when this touch-down was first observed in the "touching" state rather than the "make touch" state, i.e. the
    /// finger was already on the pad when tracking (re)started or a frame was lost. Such a finger is never eligible.
    public var joinedMidTouch: Bool = false
}

public enum TrackerAnomaly: Sendable, Equatable {
    case timestampRegression(device: Int, previous: Double, now: Double)
    case positionJump(device: Int, id: Int32, distance: Float)
    case coordinateOutOfRange(device: Int, id: Int32)
}

/// Pure contact-lifecycle tracker, keyed by (device, identifier). It makes no hardware assumptions beyond:
/// "a contact is a finger on the pad while its state is makeTouch or touching" (assumption under test in 4A).
public struct TouchTracker: Sendable {
    struct Track: Sendable {
        var touching: Bool
        var lastX: Float, lastY: Float
    }

    public static let moveThreshold: Float = 0.001
    public static let jumpThreshold: Float = 0.5

    private var tracks: [Int: [Int32: Track]] = [:]
    private var lastTimestamp: [Int: Double] = [:]
    public private(set) var anomalies: [TrackerAnomaly] = []

    public init() {}

    public func touchingCount(device: Int) -> Int { tracks[device]?.values.filter(\.touching).count ?? 0 }
    public var totalTouching: Int { tracks.keys.reduce(0) { $0 + touchingCount(device: $1) } }

    public mutating func reset() { tracks = [:]; lastTimestamp = [:] }

    /// Feed one decoded frame. Returns lifecycle events in contact order.
    public mutating func update(device: Int, timestamp: Double, contacts: [Contact]) -> [TouchEvent] {
        var events: [TouchEvent] = []
        if let prev = lastTimestamp[device], timestamp < prev - 1e-6 {
            anomalies.append(.timestampRegression(device: device, previous: prev, now: timestamp))
        }
        lastTimestamp[device] = timestamp

        var deviceTracks = tracks[device] ?? [:]
        var seen = Set<Int32>()

        for c in contacts {
            seen.insert(c.identifier)
            let touching = c.isTouching
            let existing = deviceTracks[c.identifier]
            if touching {
                if !(c.x >= -0.05 && c.x <= 1.05 && c.y >= -0.05 && c.y <= 1.05) {
                    anomalies.append(.coordinateOutOfRange(device: device, id: c.identifier))
                }
                if let t = existing, t.touching {
                    let dx = c.x - t.lastX, dy = c.y - t.lastY
                    let dist = (dx * dx + dy * dy).squareRoot()
                    if dist > Self.jumpThreshold {
                        anomalies.append(.positionJump(device: device, id: c.identifier, distance: dist))
                    }
                    if dist >= Self.moveThreshold {
                        events.append(TouchEvent(kind: .move, deviceIndex: device, identifier: c.identifier, x: c.x, y: c.y, timestamp: timestamp))
                        deviceTracks[c.identifier] = Track(touching: true, lastX: c.x, lastY: c.y)
                    }
                } else {
                    events.append(TouchEvent(kind: .down, deviceIndex: device, identifier: c.identifier, x: c.x, y: c.y, timestamp: timestamp,
                                             joinedMidTouch: c.state != .makeTouch))
                    deviceTracks[c.identifier] = Track(touching: true, lastX: c.x, lastY: c.y)
                }
            } else {
                if let t = existing, t.touching {
                    events.append(TouchEvent(kind: .up(.stateLeftTouching), deviceIndex: device, identifier: c.identifier, x: c.x, y: c.y, timestamp: timestamp))
                    deviceTracks[c.identifier] = Track(touching: false, lastX: c.x, lastY: c.y)
                }
                if c.state == .notTracking || c.state == .outOfRange { deviceTracks[c.identifier] = nil }
            }
        }

        for (id, t) in deviceTracks where !seen.contains(id) {
            if t.touching {
                events.append(TouchEvent(kind: .up(.vanished), deviceIndex: device, identifier: id, x: t.lastX, y: t.lastY, timestamp: timestamp))
            }
            deviceTracks[id] = nil
        }
        tracks[device] = deviceTracks
        return events
    }
}
