import AppKit
import CoreGraphics
import HoldPadCore
import IOKit.hidsystem

/// Posts one system media-key pair. This does not select a player, send ordinary keyboard
/// events, or imply the receiving player acted. macOS owns media routing.
package final class NativeMediaActions: MediaActionDriving {
    package init() {}
    package var canPostMediaEvents: Bool { CGPreflightPostEventAccess() }

    package func perform(_ action: MediaAction, authorize: () -> Bool) throws -> Bool {
        guard canPostMediaEvents else { return false }
        let key: Int32 = switch action {
        case .previous: NX_KEYTYPE_PREVIOUS
        case .playPause: NX_KEYTYPE_PLAY
        case .next: NX_KEYTYPE_NEXT
        }
        // Prepare both before posting either, so construction failure cannot leave a key held.
        let pair = try [NX_KEYDOWN, NX_KEYUP].map { state in
            let data = (Int(key) << 16) | (Int(state) << 8)
            guard let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
                data1: data, data2: -1)?.cgEvent else {
                throw SystemActionError.unavailable("Could not construct a system media key.")
            }
            event.setIntegerValueField(.eventSourceUserData, value: 0x484F4C44504144)
            return event
        }
        guard canPostMediaEvents, authorize() else { return false }
        for event in pair { event.post(tap: .cghidEventTap) }
        return true
    }
}
