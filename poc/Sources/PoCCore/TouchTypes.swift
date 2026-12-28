import Foundation

/// Raw per-contact state values as reported by MultitouchSupport. Names follow the MIT-licensed declarations in
/// OpenMultitouchSupport and middleclick (both agree on 0...7). Which states count as "a finger on the pad" is an
/// assumption (3 and 4) that Phase 4A validates on hardware.
public enum ContactState: Int32, Sendable, CaseIterable {
    case notTracking = 0, startInRange, hoverInRange, makeTouch, touching, breakTouch, lingerInRange, outOfRange

    /// Assumption under test: only makeTouch/touching are fingers in contact.
    public var isTouching: Bool { self == .makeTouch || self == .touching }
}

/// One decoded touch record. Only fields whose offsets agree across the two reference declarations are interpreted
/// (frame, timestamp, identifier, state, normalized x/y). Everything else is exposed as unvalidated raw floats.
public struct Contact: Sendable, Equatable {
    public var identifier: Int32
    public var stateRaw: Int32
    public var x: Float
    public var y: Float
    public var frame: Int32
    public var timestamp: Double
    /// Floats at byte offsets 40, 44, … within the record (unvalidated; semantics differ between references).
    public var extras: [Float]

    public init(identifier: Int32, stateRaw: Int32, x: Float, y: Float, frame: Int32, timestamp: Double, extras: [Float] = []) {
        self.identifier = identifier; self.stateRaw = stateRaw; self.x = x; self.y = y
        self.frame = frame; self.timestamp = timestamp; self.extras = extras
    }

    public var state: ContactState? { ContactState(rawValue: stateRaw) }
    public var isTouching: Bool { state?.isTouching ?? false }
}

/// A frame as delivered by the shim (already bounds-checked and copied out of the framework's buffer).
public struct RawFrame: Sendable {
    public var deviceID: UInt64
    public var deviceIndex: Int
    public var numTouches: Int
    public var frameNumber: Int32
    public var timestamp: Double
    public var hostTimeNs: UInt64
    public var boundBytes: Int
    public var boundKind: Int      // 0 none, 1 malloc_size, 2 vm region
    public var flags: UInt32
    public var raw: [UInt8]        // copied bytes only (never more than the established bound)

    public static let flagUnbounded: UInt32 = 1 << 0
    public static let flagOversize: UInt32 = 1 << 1
    public static let flagTruncated: UInt32 = 1 << 2
    public static let flagNoDevice: UInt32 = 1 << 3

    public init(deviceID: UInt64, deviceIndex: Int, numTouches: Int, frameNumber: Int32, timestamp: Double,
                hostTimeNs: UInt64 = 0, boundBytes: Int, boundKind: Int, flags: UInt32 = 0, raw: [UInt8]) {
        self.deviceID = deviceID; self.deviceIndex = deviceIndex; self.numTouches = numTouches
        self.frameNumber = frameNumber; self.timestamp = timestamp; self.hostTimeNs = hostTimeNs
        self.boundBytes = boundBytes; self.boundKind = boundKind; self.flags = flags; self.raw = raw
    }
}

/// The MTTouch record layout we are prepared to read. Byte offsets inside one record.
/// Provenance: frame@0, timestamp@8, identifier@16, state@20, normalized x@32 / y@36 are identical in the two
/// MIT-licensed references (OpenMultitouchSupport, middleclick). The record size 96 is also identical in both, but
/// middleclick reports it changed on macOS 26, so the stride is *discovered*, never assumed (see TouchDecoder).
public enum TouchLayout {
    public static let assumedStride = 96
    public static let frameOffset = 0
    public static let timestampOffset = 8
    public static let identifierOffset = 16
    public static let stateOffset = 20
    public static let xOffset = 32
    public static let yOffset = 36
    public static let extrasStart = 40
    /// Bytes of a record needed to read all validated fields.
    public static let coreBytes = 40
    public static let scanStrides: [Int] = Array(stride(from: 48, through: 192, by: 8))
}
