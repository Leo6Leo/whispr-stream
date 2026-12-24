import CoreAudio
import Foundation

/// An input device, identified by its Core Audio UID. The UID normally survives
/// a reconnect, but a USB device without a serial number can get one tied to its
/// port. The name is stored with it so a ranked microphone can still be shown
/// while it is unplugged.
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

    /// A line of the list in Settings. Ranked microphones come first, then the
    /// system default, then connected microphones that are not ranked: those
    /// are only ever used by being the system default.
    enum Row: Hashable {
        case microphone(String)
        case systemDefault
    }

    static func rows(ranked: [String], connected: [String]) -> [Row] {
        ranked.map(Row.microphone) + [.systemDefault]
            + connected.filter { !ranked.contains($0) }.map(Row.microphone)
    }

    /// The ranking after dragging `row` onto `target`: whatever then sits above
    /// the system default. Moving the system default itself works the same way.
    static func ranking(afterMoving row: Row, onto target: Row, in rows: [Row]) -> [String] {
        var rows = rows
        if let from = rows.firstIndex(of: row), let to = rows.firstIndex(of: target), from != to {
            rows.insert(rows.remove(at: from), at: to)
        }
        return rows.prefix { $0 != .systemDefault }.compactMap {
            if case .microphone(let uid) = $0 { return uid }
            return nil
        }
    }
}

/// Reads the input devices Core Audio currently offers.
enum MicrophoneDevices {
    static func connected() -> [Microphone] {
        var address = globalAddress(kAudioHardwarePropertyDevices)
        let system = AudioObjectID(kAudioObjectSystemObject)
        let stride = MemoryLayout<AudioDeviceID>.size
        var ids: [AudioDeviceID] = []
        // The list can change between the two calls, and a buffer that is too
        // small is filled without an error. Only spare room left over proves
        // that the list is complete.
        for _ in 0..<3 {
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr
            else { return [] }
            ids = [AudioDeviceID](repeating: 0, count: Int(size) / stride + 4)
            size = UInt32(ids.count * stride)
            guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr
            else { return [] }
            let count = Int(size) / stride
            if count < ids.count {
                ids.removeSubrange(count...)
                break
            }
        }
        return ids.compactMap(microphone)
    }

    /// The device `uid` refers to right now, or nil when it is not connected. A
    /// device that reconnects keeps its UID but gets a new ID.
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = globalAddress(kAudioHardwarePropertyTranslateUIDToDevice)
        var qualifier = uid as CFString
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &qualifier) {
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                $0,
                &size,
                &id
            )
        }
        // An unknown UID is reported as kAudioObjectUnknown, not as an error.
        guard status == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    /// The input macOS is set to use, whether or not it is listed by
    /// `connected()`.
    static func defaultInput() -> Microphone? {
        var address = globalAddress(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id
        ) == noErr, id != kAudioObjectUnknown,
              let uid = string(id, kAudioDevicePropertyDeviceUID)
        else { return nil }
        return Microphone(uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid)
    }

    /// How `uid` is attached (built in, USB, Bluetooth…), as a
    /// `kAudioDeviceTransportType` value; nil when it is not connected.
    static func transport(ofUID uid: String) -> UInt32? {
        deviceID(forUID: uid).flatMap { flag($0, kAudioDevicePropertyTransportType) }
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
              // Rules out the virtual devices of call apps, which record
              // nothing. An unreadable value does not hide a real microphone.
              flag(
                  id,
                  kAudioDevicePropertyDeviceCanBeDefaultDevice,
                  scope: kAudioObjectPropertyScopeInput
              ) != 0,
              let uid = string(id, kAudioDevicePropertyDeviceUID)
        else { return nil }
        return Microphone(uid: uid, name: string(id, kAudioObjectPropertyName) ?? uid)
    }

    private static func flag(
        _ id: AudioDeviceID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var address = globalAddress(selector)
        address.mScope = scope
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
