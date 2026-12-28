import Foundation

public enum DecodeIssue: Sendable, Equatable {
    case coordinateOutOfRange(id: Int32, x: Float, y: Float)
    case nonFiniteCoordinate(id: Int32)
    case unknownState(id: Int32, raw: Int32)
}

public enum DecodeFailure: Error, Sendable, Equatable {
    case unbounded
    case oversize(Int)
    case insufficientBytes(needed: Int, have: Int)
    /// Records did not repeat the callback's frame number / timestamp at any candidate stride.
    case headerMismatch(String)
}

public struct DecodedFrame: Sendable, Equatable {
    public var contacts: [Contact]
    public var stride: Int
    /// True once the stride is supported by evidence: either a caller-supplied hint (previously established) or a
    /// frame with ≥2 records whose headers all repeat the callback's frame number and timestamp.
    public var strideEstablished: Bool
    public var issues: [DecodeIssue]
}

/// Decodes a bounds-checked raw frame into contacts without trusting the record layout.
///
/// Evidence used to validate the layout, per frame: every record's `frame` field must equal the frame number the
/// framework passed to the callback and every record's `timestamp` must equal the callback's timestamp (±1 ms).
/// A wrong stride makes record i ≥ 1 land on unrelated bytes, which fails that test with overwhelming probability,
/// so frames with ≥ 2 contacts *establish* the stride. Frames with one contact can only confirm the header offsets
/// and are decoded with a provisional stride (record 0 does not depend on the stride).
public enum TouchDecoder {
    public static func decode(_ f: RawFrame, strideHint: Int? = nil) -> Result<DecodedFrame, DecodeFailure> {
        let n = f.numTouches
        if f.flags & RawFrame.flagOversize != 0 || n < 0 || n > 32 { return .failure(.oversize(n)) }
        if n == 0 {
            return .success(DecodedFrame(contacts: [], stride: strideHint ?? TouchLayout.assumedStride,
                                         strideEstablished: strideHint != nil, issues: []))
        }
        if f.flags & RawFrame.flagUnbounded != 0 || f.raw.isEmpty { return .failure(.unbounded) }

        let have = f.raw.count
        let candidates: [Int]
        if let hint = strideHint {
            candidates = [hint]
        } else if n == 1 {
            candidates = [TouchLayout.assumedStride]
        } else {
            candidates = [TouchLayout.assumedStride] + TouchLayout.scanStrides.filter { $0 != TouchLayout.assumedStride }
        }

        var firstNeeded: Int?
        for s in candidates {
            let needed = (n - 1) * s + TouchLayout.coreBytes
            if needed > have { firstNeeded = firstNeeded ?? needed; continue }
            if headersMatch(f, stride: s) {
                let established = strideHint != nil || n >= 2
                return .success(build(f, stride: s, established: established))
            }
        }
        if let needed = firstNeeded, candidates.count == 1 {
            return .failure(.insufficientBytes(needed: needed, have: have))
        }
        return .failure(.headerMismatch(describeMismatch(f)))
    }

    // MARK: - internals

    static func headersMatch(_ f: RawFrame, stride s: Int) -> Bool {
        f.raw.withUnsafeBytes { buf in
            for i in 0..<f.numTouches {
                let base = i * s
                guard base + TouchLayout.coreBytes <= buf.count else { return false }
                let fr = buf.loadUnaligned(fromByteOffset: base + TouchLayout.frameOffset, as: Int32.self)
                let ts = buf.loadUnaligned(fromByteOffset: base + TouchLayout.timestampOffset, as: Double.self)
                if fr != f.frameNumber || !ts.isFinite || abs(ts - f.timestamp) > 1e-3 { return false }
            }
            return true
        }
    }

    static func build(_ f: RawFrame, stride s: Int, established: Bool) -> DecodedFrame {
        var contacts: [Contact] = []
        var issues: [DecodeIssue] = []
        contacts.reserveCapacity(f.numTouches)
        f.raw.withUnsafeBytes { buf in
            for i in 0..<f.numTouches {
                let b = i * s
                let id = buf.loadUnaligned(fromByteOffset: b + TouchLayout.identifierOffset, as: Int32.self)
                let st = buf.loadUnaligned(fromByteOffset: b + TouchLayout.stateOffset, as: Int32.self)
                let x = buf.loadUnaligned(fromByteOffset: b + TouchLayout.xOffset, as: Float.self)
                let y = buf.loadUnaligned(fromByteOffset: b + TouchLayout.yOffset, as: Float.self)
                let fr = buf.loadUnaligned(fromByteOffset: b + TouchLayout.frameOffset, as: Int32.self)
                let ts = buf.loadUnaligned(fromByteOffset: b + TouchLayout.timestampOffset, as: Double.self)

                var extras: [Float] = []
                var off = TouchLayout.extrasStart
                let recordEnd = min(b + s, buf.count)
                while b + off + 4 <= recordEnd {
                    extras.append(buf.loadUnaligned(fromByteOffset: b + off, as: Float.self))
                    off += 4
                }
                if !(x.isFinite && y.isFinite) { issues.append(.nonFiniteCoordinate(id: id)) }
                else if x < -0.05 || x > 1.05 || y < -0.05 || y > 1.05 { issues.append(.coordinateOutOfRange(id: id, x: x, y: y)) }
                if ContactState(rawValue: st) == nil { issues.append(.unknownState(id: id, raw: st)) }
                contacts.append(Contact(identifier: id, stateRaw: st, x: x, y: y, frame: fr, timestamp: ts, extras: extras))
            }
        }
        return DecodedFrame(contacts: contacts, stride: s, strideEstablished: established, issues: issues)
    }

    static func describeMismatch(_ f: RawFrame) -> String {
        guard f.raw.count >= TouchLayout.coreBytes else { return "only \(f.raw.count) bytes copied" }
        return f.raw.withUnsafeBytes { buf in
            let fr = buf.loadUnaligned(fromByteOffset: TouchLayout.frameOffset, as: Int32.self)
            let ts = buf.loadUnaligned(fromByteOffset: TouchLayout.timestampOffset, as: Double.self)
            return "record0.frame=\(fr) vs callback frame=\(f.frameNumber); record0.timestamp=\(ts) vs callback timestamp=\(f.timestamp); n=\(f.numTouches); copied=\(f.raw.count); bound=\(f.boundBytes)"
        }
    }
}
