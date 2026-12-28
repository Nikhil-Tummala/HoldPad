import Foundation

/// The only classification the emergency monitor needs. The tap callback maps a key code to this IMMEDIATELY and discards the
/// code: the detector never sees, stores or logs which key was pressed unless it is Escape.
public enum EmergencyKey: Sendable, Equatable { case escape, other }

public enum EmergencyTrigger: Sendable, Equatable { case escapeTriple, modifierChord }

/// Pure detector for the independent emergency-disable gestures:
///  * **Esc ×3**: three Escape key-downs within 1.5 s of the first, with no other key-down in between.
///  * **⌃⌥⌘ + Esc**: Escape key-down while Control, Option and Command (either side) are all held.
/// Auto-repeat is ignored entirely (it neither counts nor resets). Modifier-only changes are not fed in. Listen-only by
/// construction: it can only return a trigger, it cannot consume anything.
public struct EmergencyDetector: Sendable {
    public static let windowNs: UInt64 = 1_500_000_000
    static let controlMask: UInt64 = 0x0004_0000, optionMask: UInt64 = 0x0008_0000, commandMask: UInt64 = 0x0010_0000

    private var count = 0
    private var firstNs: UInt64 = 0

    public init() {}

    public mutating func keyDown(_ key: EmergencyKey, isRepeat: Bool, flags: UInt64, atNs: UInt64) -> EmergencyTrigger? {
        if isRepeat { return nil }
        guard key == .escape else { count = 0; return nil }
        let all = Self.controlMask | Self.optionMask | Self.commandMask
        if flags & all == all { count = 0; return .modifierChord }
        if count > 0, atNs < firstNs || atNs - firstNs > Self.windowNs { count = 0 }
        if count == 0 { firstNs = atNs }
        count += 1
        if count >= 3 { count = 0; return .escapeTriple }
        return nil
    }
}
