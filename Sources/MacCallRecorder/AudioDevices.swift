import CoreAudio
import Foundation

/// Error carrying the Core Audio status code and what we were trying to do.
struct CoreAudioError: Error, CustomStringConvertible {
    let what: String
    let status: OSStatus
    var description: String {
        // Many Core Audio codes are four printable characters ('!obj', 'who?').
        let n = UInt32(bitPattern: status)
        let bytes = [24, 16, 8, 0].map { UInt8((n >> UInt32($0)) & 0xFF) }
        let fourCC = bytes.allSatisfy { $0 >= 32 && $0 < 127 }
            ? " '" + String(decoding: bytes, as: UTF8.self) + "'" : ""
        return "\(what) failed: OSStatus \(status)\(fourCC)"
    }
}

@inline(__always)
func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw CoreAudioError(what: what, status: status) }
}

/// A Core Audio device as seen by the app.
struct AudioDevice: Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: UInt32
    let inputChannels: Int
    let outputChannels: Int

    var isBluetooth: Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
    var isBuiltIn: Bool { transport == kAudioDeviceTransportTypeBuiltIn }
    var isAggregate: Bool { transport == kAudioDeviceTransportTypeAggregate }

    var transportName: String {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "built-in"
        case kAudioDeviceTransportTypeBluetooth: return "Bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth LE"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless: return "Continuity (iPhone)"
        default: return "other"
        }
    }

    var summary: String {
        "\(name) [\(transportName), in \(inputChannels) / out \(outputChannels), uid \(uid)]"
    }
}

enum AudioDevices {
    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// Reads a fixed-size property (UInt32, Float64, AudioObjectID, AudioStreamBasicDescription...).
    static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         initial: T) throws -> T {
        var addr = address(selector, scope)
        var size = UInt32(MemoryLayout<T>.size)
        var result = initial
        try check(withUnsafeMutablePointer(to: &result) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }, "read property \(selector)")
        return result
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    /// Channel count of each stream, in order, for one direction (input or output).
    static func streamChannels(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> [Int] {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }

    static func device(_ id: AudioDeviceID) -> AudioDevice? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = string(id, kAudioObjectPropertyName) ?? "(no name)"
        let transport = (try? value(id, kAudioDevicePropertyTransportType, initial: UInt32(0))) ?? 0
        return AudioDevice(id: id, uid: uid, name: name, transport: transport,
                           inputChannels: streamChannels(id, scope: kAudioObjectPropertyScopeInput).reduce(0, +),
                           outputChannels: streamChannels(id, scope: kAudioObjectPropertyScopeOutput).reduce(0, +))
    }

    static func all() -> [AudioDevice] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(device)
    }

    /// Microphones the user can pick (no aggregates, at least one input channel).
    static func inputs() -> [AudioDevice] {
        all().filter { $0.inputChannels > 0 && !$0.isAggregate }
    }

    static func defaultInput() -> AudioDevice? {
        let id = try? value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice,
                            initial: AudioDeviceID(0))
        return id.flatMap(device)
    }

    static func defaultOutput() -> AudioDevice? {
        let id = try? value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                            initial: AudioDeviceID(0))
        return id.flatMap(device)
    }

    /// Changes the system's default output device (used only by the --test mode to simulate
    /// connecting headphones mid-recording).
    @discardableResult
    static func setDefaultOutput(_ id: AudioDeviceID) -> OSStatus {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var value = id
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &value)
    }

    /// The mic to record from: the saved/explicit choice if it is connected, otherwise the
    /// built-in mic, otherwise the system default input.
    /// The built-in mic is preferred because opening a Bluetooth headset's mic forces the
    /// headset into low-quality "phone call" mode.
    static func pickMicrophone(preferredUID: String?, nameHint: String? = nil) -> AudioDevice? {
        let mics = inputs()
        if let hint = nameHint?.lowercased(), !hint.isEmpty {
            if hint == "default" { return defaultInput() }
            if let m = mics.first(where: { $0.name.lowercased().contains(hint) }) { return m }
        }
        if let uid = preferredUID, let m = mics.first(where: { $0.uid == uid }) { return m }
        return mics.first(where: { $0.isBuiltIn }) ?? defaultInput() ?? mics.first
    }
}
