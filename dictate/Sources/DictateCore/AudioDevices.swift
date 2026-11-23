import CoreAudio
import Foundation

/// Microphone devices (Core Audio). Used to avoid Bluetooth headset mics, which record at call quality (16 kHz),
/// start silent, and drop music playback to call quality while in use.
public enum AudioDevices {
    public static let builtInTransport = kAudioDeviceTransportTypeBuiltIn
    public static let bluetoothTransports: Set<UInt32> = [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE]

    /// A 32-bit Core Audio property (device IDs and transport types are both UInt32).
    static func property(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    public static var defaultInput: AudioDeviceID? {
        property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice).flatMap { $0 == 0 ? nil : $0 }
    }

    public static func transport(_ device: AudioDeviceID) -> UInt32? {
        property(device, kAudioDevicePropertyTransportType)
    }

    static func hasInput(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    /// The Mac's own microphone, if it has one (MacBooks, iMacs; not most Mac minis or Studios).
    public static var builtInInput: AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { transport($0) == builtInTransport && hasInput($0) }
    }

    public static func describe(_ device: AudioDeviceID?) -> String {
        guard let device, let t = transport(device) else { return "none" }
        if t == builtInTransport { return "built-in" }
        if bluetoothTransports.contains(t) { return "bluetooth" }
        return "other"
    }
}

/// Which microphone to record from.
public enum MicPolicy {
    /// Switch to the Mac's microphone only when the system input is a Bluetooth headset and the user hasn't turned
    /// the setting off.
    public static func useBuiltIn(defaultTransport: UInt32?, prefer: Bool, builtInAvailable: Bool) -> Bool {
        guard prefer, builtInAvailable, let t = defaultTransport else { return false }
        return AudioDevices.bluetoothTransports.contains(t)
    }
}
