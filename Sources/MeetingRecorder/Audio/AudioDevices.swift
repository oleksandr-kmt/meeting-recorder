import AVFoundation
import CoreAudio

struct MicDevice: Identifiable, Hashable {
    let uid: String
    let name: String
    var id: String { uid }
}

enum AudioDevices {
    static func inputDevices() -> [MicDevice] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        return session.devices.map { MicDevice(uid: $0.uniqueID, name: $0.localizedName) }
    }

    static func defaultInputUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                         &size, &deviceID) == noErr, deviceID != 0 else { return nil }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    static func defaultInputDevice() -> AVCaptureDevice? {
        if let uid = defaultInputUID(), let device = AVCaptureDevice(uniqueID: uid) {
            return device
        }
        return AVCaptureDevice.default(for: .audio)
    }
}

/// Слухає зміни аудіопристроїв системи (CoreAudio). Живе весь час роботи програми.
final class AudioHardwareObserver {
    enum Event { case defaultInput, defaultOutput, deviceList }

    private let queue = DispatchQueue(label: "audio.hardware.observer")

    init(handler: @escaping (Event) -> Void) {
        let pairs: [(AudioObjectPropertySelector, Event)] = [
            (kAudioHardwarePropertyDefaultInputDevice, .defaultInput),
            (kAudioHardwarePropertyDefaultOutputDevice, .defaultOutput),
            (kAudioHardwarePropertyDevices, .deviceList),
        ]
        for (selector, event) in pairs {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue) { _, _ in handler(event) }
        }
    }
}
