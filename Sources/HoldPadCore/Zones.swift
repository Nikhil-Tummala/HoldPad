import Foundation

public enum Zone: String, Sendable, Equatable, CaseIterable { case left, right, top, bottom, center }

/// Original, configurable zone geometry in the trackpad's normalised space (x: 0 = left … 1 = right;
/// y: ≈1 = the edge farthest from the user ("top"), ≈0 = nearest — measured in Phase 4A).
/// These defaults are **our own choice**, not measurements of any other product.
///
/// Precedence where bands overlap (corners): top > bottom > left/right > center. Each band is a fraction of the
/// corresponding axis. Bands are normalised, so physical size scales with the device (per-device aspect handling is
/// a later refinement).
public struct ZoneGeometry: Sendable, Equatable {
    public var leftBand: Float
    public var rightBand: Float
    public var topBand: Float
    /// nil = the optional bottom edge is disabled (its area belongs to left/right/center).
    public var bottomBand: Float?

    public init(leftBand: Float = 0.12, rightBand: Float = 0.12, topBand: Float = 0.15, bottomBand: Float? = nil) {
        self.leftBand = leftBand; self.rightBand = rightBand; self.topBand = topBand; self.bottomBand = bottomBand
    }

    /// Bands must be positive and leave a non-empty centre.
    public var isValid: Bool {
        let bottom = bottomBand ?? 0
        return leftBand > 0 && rightBand > 0 && topBand > 0 && bottom >= 0
            && leftBand + rightBand < 1 && topBand + bottom < 1
            && [leftBand, rightBand, topBand, bottom].allSatisfy { $0.isFinite }
    }

    /// nil for non-finite coordinates. Out-of-range values are clamped to the nearest edge zone.
    public func zone(x: Float, y: Float) -> Zone? {
        guard x.isFinite, y.isFinite else { return nil }
        if y >= 1 - topBand { return .top }
        if let b = bottomBand, y <= b { return .bottom }
        if x <= leftBand { return .left }
        if x >= 1 - rightBand { return .right }
        return .center
    }
}
