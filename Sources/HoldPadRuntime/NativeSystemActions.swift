import AudioToolbox
import CoreAudio
import Foundation
import HoldPadCore

enum SystemActionError: Error, CustomStringConvertible {
    case unavailable(String), status(String, Int32), targetChanged(String), invalidLevel, writesNotApproved, restoreMismatch(Double)

    var description: String {
        switch self {
        case .unavailable(let reason): reason
        case .status(let operation, let code): "\(operation) returned \(code)"
        case .targetChanged(let target): "\(target) changed or disconnected; no write to a replacement"
        case .invalidLevel: "invalid level (expected 0…1)"
        case .writesNotApproved: "system-setting writes are not approved"
        case .restoreMismatch(let measured): "restore readback was \(Int((measured * 100).rounded()))%"
        }
    }
}

private struct OutputVolume {
    let device: AudioDeviceID
    let uid: CFString
    let address: AudioObjectPropertyAddress

    private static func defaultOutput() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let result = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard result == noErr else { throw SystemActionError.status("read default output", result) }
        guard device != kAudioObjectUnknown, size == MemoryLayout<AudioDeviceID>.size else {
            throw SystemActionError.unavailable("no default audio output")
        }
        return device
    }

    private static func deviceUID(_ device: AudioDeviceID) throws -> CFString {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: uid))
        let result = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        guard result == noErr else { throw SystemActionError.status("read audio device identity", result) }
        guard let uid else { throw SystemActionError.unavailable("audio device has no stable identity") }
        return uid.takeRetainedValue()
    }

    init() throws {
        let output = try Self.defaultOutput()
        let outputUID = try Self.deviceUID(output)
        // Prefer virtual main volume: Core Audio maintains relative channel balance. Fall back only
        // to an actual main-element control, never independent left/right writes or media keys.
        for selector in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar] {
            var property = AudioObjectPropertyAddress(mSelector: selector,
                mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var writable = DarwinBoolean(false)
            if AudioObjectHasProperty(output, &property),
               AudioObjectIsPropertySettable(output, &property, &writable) == noErr, writable.boolValue {
                device = output; uid = outputUID; address = property
                return
            }
        }
        throw SystemActionError.unavailable("default audio output has no settable main volume")
    }

    private func verifyDevice(requireDefault: Bool) throws {
        if requireDefault, try Self.defaultOutput() != device { throw SystemActionError.targetChanged("default audio output") }
        guard let actual = try? Self.deviceUID(device), CFEqual(actual, uid) else {
            throw SystemActionError.targetChanged("original audio output")
        }
    }

    func read(requireDefault: Bool = true) throws -> Double {
        try verifyDevice(requireDefault: requireDefault)
        var address = address
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let result = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
        guard result == noErr else { throw SystemActionError.status("get output volume", result) }
        guard size == MemoryLayout<Float32>.size, (0...1).contains(value) else { throw SystemActionError.invalidLevel }
        return Double(value)
    }

    func write(_ value: Double, requireDefault: Bool, authorize: () -> Bool) throws -> Bool {
        try verifyDevice(requireDefault: requireDefault)
        var address = address
        var level = Float32(value)
        guard authorize() else { return false }
        let result = AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &level)
        guard result == noErr else { throw SystemActionError.status("set output volume", result) }
        return true
    }
}

/// Pins the two backends once. Probe mode cannot reach a setter, including restoration.
package final class NativeSystemActions: SystemActionDriving {
    private let volume = Result { try OutputVolume() }
    private let brightness = Result { try DisplayBrightnessAdapter() }
    private let writesApproved: Bool

    package init(writesApproved: Bool) { self.writesApproved = writesApproved }

    package func level(_ slider: SystemSlider) throws -> Double {
        switch slider {
        case .volume: try volume.get().read()
        case .brightness: try brightness.get().read()
        }
    }

    package func setLevel(_ level: Double, for slider: SystemSlider, authorize: () -> Bool) throws -> Bool {
        try write(level, for: slider, restoring: false, authorize: authorize)
    }

    package func restoreLevel(_ level: Double, for slider: SystemSlider) throws {
        _ = try write(level, for: slider, restoring: true, authorize: { true })
        let measured = try slider == .volume ? volume.get().read(requireDefault: false) : brightness.get().read()
        guard abs(measured - level) <= 0.005 else { throw SystemActionError.restoreMismatch(measured) }
    }

    private func write(_ level: Double, for slider: SystemSlider, restoring: Bool, authorize: () -> Bool) throws -> Bool {
        guard writesApproved else { throw SystemActionError.writesNotApproved }
        guard (0...1).contains(level) else { throw SystemActionError.invalidLevel }
        switch slider {
        case .volume: return try volume.get().write(level, requireDefault: !restoring, authorize: authorize)
        case .brightness: return try brightness.get().write(level, authorize: authorize)
        }
    }
}
