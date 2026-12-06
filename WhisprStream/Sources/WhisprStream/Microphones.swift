import CoreAudio
import Foundation

/// An input device, identified by the UID Core Audio keeps stable across
/// reconnects. The name is stored with it so a ranked microphone can still be
/// shown while it is unplugged.
struct Microphone: Codable, Equatable, Identifiable {
    let uid: String
    let name: String

    var id: String { uid }
}

enum MicrophonePriority {
    /// The UIDs to try, best first: ranked microphones that are connected, then
    /// nil for the system default input.
    static func candidates(ranked: [String], connected: [String]) -> [String?] {
        ranked.filter(connected.contains).map(Optional.some) + [nil]
    }
}

/// Reads the input devices Core Audio currently offers.
enum MicrophoneDevices {
    static func connected() -> [Microphone] {
        var address = globalAddress(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioDeviceID](
            repeating: 0,
            count: Int(size) / MemoryLayout<AudioDeviceID>.size
        )
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        // The list can shrink between the two calls.
        return ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size).compactMap(microphone)
    }

    static func globalAddress(
        _ selector: AudioObjectPropertySelector
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func microphone(_ id: AudioDeviceID) -> Microphone? {
        var streams = globalAddress(kAudioDevicePropertyStreams)
        streams.mScope = kAudioObjectPropertyScopeInput
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr,
              size > 0,
              flag(id, kAudioDevicePropertyDeviceIsAlive) != 0,
              flag(id, kAudioDevicePropertyIsHidden) != 1,
              let uid = string(id, kAudioDevicePropertyDeviceUID)
        else { return nil }
        return Microphone(uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid)
    }

    private static func flag(
        _ id: AudioDeviceID,
        _ selector: AudioObjectPropertySelector
    ) -> UInt32? {
        var address = globalAddress(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value
    }

    private static func string(
        _ id: AudioDeviceID,
        _ selector: AudioObjectPropertySelector
    ) -> String? {
        var address = globalAddress(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

/// Calls back on `queue` whenever a system-wide audio property changes, for as
/// long as it is retained.
final class AudioSystemObserver {
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let listener: AudioObjectPropertyListenerBlock

    init(
        _ selector: AudioObjectPropertySelector,
        queue: DispatchQueue,
        onChange: @escaping () -> Void
    ) {
        address = MicrophoneDevices.globalAddress(selector)
        self.queue = queue
        listener = { _, _ in onChange() }
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, listener
        )
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, queue, listener
        )
    }
}
