import ColorSync
import CoreGraphics
import Foundation

/// Optional private ABI, isolated here. Only the active built-in display is eligible; no external
/// DDC transport, event synthesis, permission requests or fallback to another screen.
final class DisplayBrightnessAdapter {
    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let handle: UnsafeMutableRawPointer
    private let display: CGDirectDisplayID
    private let uuid: CFUUID
    private let getBrightness: GetBrightness
    private let setBrightness: SetBrightness

    init() throws {
        var count: UInt32 = 0
        let countResult = CGGetActiveDisplayList(0, nil, &count)
        guard countResult == .success else { throw SystemActionError.status("enumerate displays", countResult.rawValue) }
        guard count > 0 else { throw SystemActionError.unavailable("no active display") }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        let listResult = CGGetActiveDisplayList(count, &displays, &count)
        guard listResult == .success else { throw SystemActionError.status("list displays", listResult.rawValue) }
        guard let builtIn = displays.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 }),
              let uuid = CGDisplayCreateUUIDFromDisplayID(builtIn)?.takeRetainedValue() else {
            throw SystemActionError.unavailable("no active built-in display with stable identity")
        }
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let library = dlopen(path, RTLD_LOCAL | RTLD_LAZY) else {
            throw SystemActionError.unavailable("DisplayServices unavailable")
        }
        guard let getter = dlsym(library, "DisplayServicesGetBrightness"),
              let setter = dlsym(library, "DisplayServicesSetBrightness") else {
            dlclose(library)
            throw SystemActionError.unavailable("built-in brightness symbols unavailable")
        }
        handle = library; display = builtIn; self.uuid = uuid
        getBrightness = unsafeBitCast(getter, to: GetBrightness.self)
        setBrightness = unsafeBitCast(setter, to: SetBrightness.self)
    }

    deinit { dlclose(handle) }

    private func verifyDisplay() throws {
        guard CGDisplayIsActive(display) != 0, CGDisplayIsBuiltin(display) != 0,
              let current = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(), CFEqual(uuid, current) else {
            throw SystemActionError.targetChanged("built-in display")
        }
    }

    func read() throws -> Double {
        try verifyDisplay()
        var level: Float = -1
        let status = getBrightness(display, &level)
        guard status == 0 else { throw SystemActionError.status("get built-in brightness", status) }
        guard (0...1).contains(level) else { throw SystemActionError.invalidLevel }
        return Double(level)
    }

    func write(_ value: Double, authorize: () -> Bool) throws -> Bool {
        try verifyDisplay()
        guard authorize() else { return false }
        let status = setBrightness(display, Float(value))
        guard status == 0 else { throw SystemActionError.status("set built-in brightness", status) }
        return true
    }
}
