import Foundation

/// Side-aware modifier keys.
public enum ModifierKey: String, CaseIterable, Sendable, Hashable {
    case leftControl, rightControl, leftOption, rightOption, leftShift, rightShift, leftCommand, rightCommand, fn
}

public struct ModifierState: Sendable, Equatable {
    public var down: Set<ModifierKey>
    public init(_ down: Set<ModifierKey> = []) { self.down = down }
}

/// Decodes CGEventFlags raw values and flagsChanged key codes into side-aware modifier state.
///
/// Provenance (all from public SDK headers; verified present on the dev machine 2026-12-24):
///  * device-dependent bits: IOKit `IOLLEvent.h` NX_DEVICE{L,R}{CTL,SHIFT,CMD,ALT}KEYMASK
///  * generic masks: CoreGraphics `CGEventFlags` (shift 0x20000, control 0x40000, option 0x80000, command 0x100000, secondaryFn 0x800000)
///  * key codes: Carbon `kVK_*` (54 R⌘, 55 L⌘, 56 L⇧, 58 L⌥, 59 L⌃, 60 R⇧, 61 R⌥, 62 R⌃, 63 fn)
/// Whether macOS 26.7.3 actually *delivers* the device bits is exactly what Phase 4B tests (U-2).
public enum ModifierDecoder {
    public static let deviceBits: [(ModifierKey, UInt64)] = [
        (.leftControl, 0x0000_0001), (.leftShift, 0x0000_0002), (.rightShift, 0x0000_0004),
        (.leftCommand, 0x0000_0008), (.rightCommand, 0x0000_0010),
        (.leftOption, 0x0000_0020), (.rightOption, 0x0000_0040), (.rightControl, 0x0000_2000),
    ]
    public static let fnMask: UInt64 = 0x0080_0000
    static let genericShift: UInt64 = 0x0002_0000, genericControl: UInt64 = 0x0004_0000
    static let genericOption: UInt64 = 0x0008_0000, genericCommand: UInt64 = 0x0010_0000

    public static func key(forKeycode code: Int) -> ModifierKey? {
        switch code {
        case 54: .rightCommand; case 55: .leftCommand
        case 56: .leftShift; case 60: .rightShift
        case 58: .leftOption; case 61: .rightOption
        case 59: .leftControl; case 62: .rightControl
        case 63: .fn
        default: nil
        }
    }

    /// State from the device-dependent bits (+ fn mask).
    public static func state(fromFlags raw: UInt64) -> ModifierState {
        var s = Set<ModifierKey>()
        for (k, m) in deviceBits where raw & m != 0 { s.insert(k) }
        if raw & fnMask != 0 { s.insert(.fn) }
        return ModifierState(s)
    }

    public static func anyDeviceBit(_ raw: UInt64) -> Bool { deviceBits.contains { raw & $0.1 != 0 } }
    public static func anyGenericMask(_ raw: UInt64) -> Bool { raw & (genericShift | genericControl | genericOption | genericCommand) != 0 }

    /// True if each generic mask agrees with the presence of at least one side bit. A `false` here while a generic mask
    /// is set means the device-dependent bits were NOT delivered (or are stale).
    public static func isConsistent(_ raw: UInt64) -> Bool {
        func agree(_ generic: UInt64, _ keys: [ModifierKey]) -> Bool {
            let g = raw & generic != 0
            let d = deviceBits.contains { keys.contains($0.0) && raw & $0.1 != 0 }
            return g == d
        }
        return agree(genericShift, [.leftShift, .rightShift]) && agree(genericControl, [.leftControl, .rightControl])
            && agree(genericOption, [.leftOption, .rightOption]) && agree(genericCommand, [.leftCommand, .rightCommand])
    }
}

/// Independent derivation of side-aware state from *which key changed* (key code) on each flagsChanged event, resynchronised
/// against the generic masks. Used to cross-check the device-bit decoder (two independent sources should agree).
public struct KeycodeModifierTracker: Sendable {
    public private(set) var state = ModifierState()
    public init() {}

    /// Adopts a known-good state (e.g. from a verified snapshot).
    public mutating func resync(to s: ModifierState) { state = s }

    @discardableResult
    public mutating func apply(keycode: Int, rawFlags: UInt64) -> ModifierState {
        if let k = ModifierDecoder.key(forKeycode: keycode) {
            if k == .fn {
                if rawFlags & ModifierDecoder.fnMask != 0 { state.down.insert(.fn) } else { state.down.remove(.fn) }
            } else if state.down.contains(k) { state.down.remove(k) } else { state.down.insert(k) }
        }
        // Resync: a group whose generic mask is clear cannot have any key down.
        func clear(_ generic: UInt64, _ keys: [ModifierKey]) { if rawFlags & generic == 0 { keys.forEach { state.down.remove($0) } } }
        clear(ModifierDecoder.genericShift, [.leftShift, .rightShift])
        clear(ModifierDecoder.genericControl, [.leftControl, .rightControl])
        clear(ModifierDecoder.genericOption, [.leftOption, .rightOption])
        clear(ModifierDecoder.genericCommand, [.leftCommand, .rightCommand])
        return state
    }
}

/// Which modifier combination turns the pad on.
public struct Trigger: Sendable, Equatable {
    public var keys: Set<ModifierKey>
    /// false (default): any modifier outside `keys` being down disables the pad (e.g. right⌘+⇧ is a shortcut, not the trigger).
    public var allowExtraModifiers: Bool

    public init(keys: Set<ModifierKey>, allowExtraModifiers: Bool = false) { self.keys = keys; self.allowExtraModifiers = allowExtraModifiers }
    public static let rightCommand = Trigger(keys: [.rightCommand])

    public func isActive(_ s: ModifierState) -> Bool {
        !keys.isEmpty && s.down.isSuperset(of: keys) && (allowExtraModifiers || s.down == keys)
    }
}
