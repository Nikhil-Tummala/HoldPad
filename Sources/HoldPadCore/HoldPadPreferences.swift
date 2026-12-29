import Foundation

public struct HoldPadPreferences: Codable, Equatable, Sendable {
    public enum Activation: String, Codable, CaseIterable, Sendable {
        case rightCommand, leftCommand, rightOption, leftOption, rightShift, leftShift, rightControl, leftControl

        public var key: ModifierKey {
            switch self {
            case .rightCommand: .rightCommand
            case .leftCommand: .leftCommand
            case .rightOption: .rightOption
            case .leftOption: .leftOption
            case .rightShift: .rightShift
            case .leftShift: .leftShift
            case .rightControl: .rightControl
            case .leftControl: .leftControl
            }
        }

        public var title: String {
            switch self {
            case .rightCommand: "Right Command ⌘"
            case .leftCommand: "Left Command ⌘"
            case .rightOption: "Right Option ⌥"
            case .leftOption: "Left Option ⌥"
            case .rightShift: "Right Shift ⇧"
            case .leftShift: "Left Shift ⇧"
            case .rightControl: "Right Control ⌃"
            case .leftControl: "Left Control ⌃"
            }
        }
    }

    public struct Edge: Codable, Equatable, Sendable {
        public static let widthRange = 0.06...0.32
        public static let sensitivityRange = 0.25...4.0
        public var enabled = true
        public var width = 0.12
        public var sensitivity = 1.5
        public var reversed = false

        fileprivate var normalized: Self {
            var result = self
            result.width = width.isFinite ? min(max(width, Self.widthRange.lowerBound), Self.widthRange.upperBound) : Self().width
            result.sensitivity = sensitivity.isFinite
                ? min(max(sensitivity, Self.sensitivityRange.lowerBound), Self.sensitivityRange.upperBound) : Self().sensitivity
            return result
        }
    }

    public var activation: Activation = .rightCommand
    public var brightness = Edge()
    public var volume = Edge()
    public var media = MediaStrip()

    public init() {}

    private enum CodingKeys: String, CodingKey { case activation, brightness, volume, media }

    public init(from decoder: any Decoder) throws {
        let record = try decoder.container(keyedBy: CodingKeys.self)
        activation = try record.decode(Activation.self, forKey: .activation)
        brightness = try record.decode(Edge.self, forKey: .brightness)
        volume = try record.decode(Edge.self, forKey: .volume)
        media = try record.decodeIfPresent(MediaStrip.self, forKey: .media) ?? MediaStrip()
    }

    public var normalized: Self {
        var result = self
        result.brightness = brightness.normalized
        result.volume = volume.normalized
        result.media = media.normalized
        return result
    }

    public var geometry: ZoneGeometry {
        // Disabled media keeps the old inactive top band (including its precedence at the corners).
        ZoneGeometry(leftBand: Float(brightness.normalized.width), rightBand: Float(volume.normalized.width),
                     topBand: media.enabled ? Float(media.normalized.height) : 0.15)
    }

    public var enabledSliders: Set<SystemSlider> {
        Set(SystemSlider.allCases.filter { $0 == .volume ? volume.enabled : brightness.enabled })
    }

    /// Keep the v1 key and decode missing media preferences as off. A bad record starts safely from defaults.
    public static let storageKey = "HoldPad.controls.v1"

    public static func load(from store: UserDefaults) -> Self {
        guard let data = store.data(forKey: storageKey), let decoded = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return decoded.normalized
    }

    public func save(to store: UserDefaults) throws {
        store.set(try JSONEncoder().encode(normalized), forKey: Self.storageKey)
    }
}
