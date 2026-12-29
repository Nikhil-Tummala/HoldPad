import CMultitouchShim
import Foundation
import Testing
@testable import HoldPadCore

/// Synthetic buffers only. These tests prove the decoder's logic; they say nothing about what the real
/// framework delivers (that is what the hardware step is for).
enum Synth {
    static func records(_ specs: [(id: Int32, state: Int32, x: Float, y: Float)], frame: Int32 = 7, ts: Double = 123.5,
                        stride: Int = 96, headerFrameOverride: [Int: Int32] = [:]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xAB, count: specs.count * stride)   // 0xAB = poison between fields
        bytes.withUnsafeMutableBytes { b in
            for (i, s) in specs.enumerated() {
                let base = i * stride
                b.storeBytes(of: headerFrameOverride[i] ?? frame, toByteOffset: base + TouchLayout.frameOffset, as: Int32.self)
                b.storeBytes(of: ts, toByteOffset: base + TouchLayout.timestampOffset, as: Double.self)
                b.storeBytes(of: s.id, toByteOffset: base + TouchLayout.identifierOffset, as: Int32.self)
                b.storeBytes(of: s.state, toByteOffset: base + TouchLayout.stateOffset, as: Int32.self)
                b.storeBytes(of: s.x, toByteOffset: base + TouchLayout.xOffset, as: Float.self)
                b.storeBytes(of: s.y, toByteOffset: base + TouchLayout.yOffset, as: Float.self)
            }
        }
        return bytes
    }

    static func frame(_ raw: [UInt8], n: Int, frame: Int32 = 7, ts: Double = 123.5, flags: UInt32 = 0) -> RawFrame {
        RawFrame(deviceID: 1, deviceIndex: 0, numTouches: n, frameNumber: frame, timestamp: ts,
                 boundBytes: raw.count, boundKind: 1, flags: flags, raw: raw)
    }
}

@Suite struct DecoderTests {
    @Test func decodesSingleContactAtAssumedStride() throws {
        let raw = Synth.records([(3, 4, 0.25, 0.75)])
        let d = try TouchDecoder.decode(Synth.frame(raw, n: 1)).get()
        #expect(d.contacts.count == 1)
        #expect(d.contacts[0].identifier == 3)
        #expect(d.contacts[0].x == 0.25 && d.contacts[0].y == 0.75)
        #expect(d.contacts[0].isTouching)
        #expect(d.strideEstablished == false)          // one record cannot establish a stride
        #expect(d.stride == 96)
    }

    @Test func multiContactEstablishesStride96() throws {
        let raw = Synth.records([(1, 4, 0.1, 0.2), (2, 3, 0.3, 0.4), (5, 4, 0.5, 0.6)])
        let d = try TouchDecoder.decode(Synth.frame(raw, n: 3)).get()
        #expect(d.stride == 96 && d.strideEstablished)
        #expect(d.contacts.map(\.identifier) == [1, 2, 5])
        #expect(d.contacts[2].x == 0.5)
    }

    @Test func discoversDifferentStrideWhenLayoutChanged() throws {
        // Simulates the reported macOS 26 change: records are 104 bytes apart.
        let raw = Synth.records([(1, 4, 0.1, 0.2), (2, 4, 0.9, 0.8)], stride: 104)
        let d = try TouchDecoder.decode(Synth.frame(raw, n: 2)).get()
        #expect(d.stride == 104 && d.strideEstablished)
        #expect(d.contacts[1].identifier == 2)
        #expect(d.contacts[1].x == 0.9)
    }

    @Test func wrongStrideHintIsRejectedNotTrusted() {
        let raw = Synth.records([(1, 4, 0.1, 0.2), (2, 4, 0.9, 0.8)], stride: 104)
        let r = TouchDecoder.decode(Synth.frame(raw, n: 2), strideHint: 96)
        if case .failure(.headerMismatch) = r {} else { Issue.record("expected headerMismatch, got \(r)") }
    }

    @Test func headerMismatchWhenRecordDoesNotRepeatFrameNumber() {
        let raw = Synth.records([(1, 4, 0.1, 0.2), (2, 4, 0.9, 0.8)], headerFrameOverride: [1: 99])
        let r = TouchDecoder.decode(Synth.frame(raw, n: 2))
        if case .failure(.headerMismatch) = r {} else { Issue.record("expected headerMismatch, got \(r)") }
    }

    @Test func timestampMismatchIsRejected() {
        let raw = Synth.records([(1, 4, 0.1, 0.2)], ts: 100.0)
        let r = TouchDecoder.decode(Synth.frame(raw, n: 1, ts: 200.0))
        if case .failure(.headerMismatch) = r {} else { Issue.record("expected headerMismatch, got \(r)") }
    }

    @Test func refusesToReadBeyondCopiedBytes() {
        // Bound only covers 1.5 records; 2 contacts claimed → must not decode.
        let raw = Array(Synth.records([(1, 4, 0.1, 0.2), (2, 4, 0.3, 0.4)]).prefix(100))
        let r = TouchDecoder.decode(Synth.frame(raw, n: 2), strideHint: 96)
        #expect(r == .failure(.insufficientBytes(needed: 96 + 40, have: 100)))
    }

    @Test func unboundedAndOversizeFlagsFail() {
        #expect(TouchDecoder.decode(Synth.frame([], n: 2, flags: RawFrame.flagUnbounded)) == .failure(.unbounded))
        #expect(TouchDecoder.decode(Synth.frame([], n: 99, flags: RawFrame.flagOversize)) == .failure(.oversize(99)))
        #expect(TouchDecoder.decode(Synth.frame([], n: -1)) == .failure(.oversize(-1)))
    }

    @Test func emptyFrameDecodesToNoContacts() throws {
        let d = try TouchDecoder.decode(Synth.frame([], n: 0)).get()
        #expect(d.contacts.isEmpty)
    }

    @Test func reportsPlausibilityIssuesWithoutFailing() throws {
        let raw = Synth.records([(1, 4, 1.5, 0.5), (2, 9, 0.5, 0.5), (3, 4, .nan, 0.1)])
        let d = try TouchDecoder.decode(Synth.frame(raw, n: 3)).get()
        #expect(d.issues.contains(.coordinateOutOfRange(id: 1, x: 1.5, y: 0.5)))
        #expect(d.issues.contains(.unknownState(id: 2, raw: 9)))
        #expect(d.issues.contains(.nonFiniteCoordinate(id: 3)))
    }

    @Test func unalignedBufferIsReadSafely() throws {
        // Buffer starts at an odd offset inside a larger array (loadUnaligned must be used).
        let rec = Synth.records([(1, 4, 0.5, 0.5)])
        var padded: [UInt8] = [0xFF] + rec
        let slice = Array(padded.dropFirst())
        padded.removeAll()
        let d = try TouchDecoder.decode(Synth.frame(slice, n: 1)).get()
        #expect(d.contacts[0].x == 0.5)
    }
}

@Suite struct ShimBoundTests {
    @Test func mallocBoundIsAllocationSize() {
        let p = malloc(200)!
        defer { free(p) }
        var kind: UInt32 = 99
        let b = hp_bound_for_pointer(p, &kind)
        #expect(kind == UInt32(HP_BOUND_MALLOC))
        #expect(b >= 200)
    }

    @Test func nullPointerHasNoBound() {
        var kind: UInt32 = 99
        #expect(hp_bound_for_pointer(nil, &kind) == 0)
        #expect(kind == UInt32(HP_BOUND_NONE))
    }

    @Test func interiorHeapPointerFallsBackToVMRegionAndIsReadable() {
        let p = malloc(4096)!
        defer { free(p) }
        let interior = p.advanced(by: 16)
        var kind: UInt32 = 0
        let b = hp_bound_for_pointer(interior, &kind)
        #expect(kind == UInt32(HP_BOUND_VMREGION))
        #expect(b >= 4096 - 16)
    }

    @Test func unmappedAddressHasNoBound() {
        var kind: UInt32 = 99
        let b = hp_bound_for_pointer(UnsafeRawPointer(bitPattern: 0x10), &kind)
        #expect(b == 0)
    }
}
