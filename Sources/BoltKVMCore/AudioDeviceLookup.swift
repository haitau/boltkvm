import Foundation
import CoreAudio

/// CoreAudio device lookup shared by fixed-output playback (microphone return)
/// and the server CLI. `AudioOutputMute` keeps its own private helpers for the
/// default-output mute state machine.
enum AudioDeviceLookup {
    static func allDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr
        else { return [] }
        return devices
    }

    static func name(of device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, ptr)
        }
        return status == noErr ? (name as String) : nil
    }

    static func uid(of device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, ptr)
        }
        return status == noErr ? (uid as String) : nil
    }

    /// True when the device exposes at least one output channel. An input-only
    /// device can still be named on the command line, but selecting it as an
    /// output would silently fall back to the default speakers; the lookup
    /// refuses it instead.
    static func hasOutputChannels(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else {
            return false
        }
        let list = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.contains { $0.mNumberChannels > 0 }
    }

    /// Resolve an exact device UID, then an exact name, then a case-insensitive
    /// name. Only output-capable devices are considered.
    static func outputDevice(matching selector: String) -> AudioDeviceID? {
        let devices = allDevices().filter(hasOutputChannels)
        if let byUID = devices.first(where: { uid(of: $0) == selector }) { return byUID }
        if let byName = devices.first(where: { name(of: $0) == selector }) { return byName }
        let lower = selector.lowercased()
        return devices.first { (name(of: $0) ?? "").lowercased() == lower }
    }

    static func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != 0 else { return nil }
        return device
    }

    /// Sub-device UIDs of an Aggregate/Multi-Output device, or [] when the
    /// device is not an aggregate.
    static func aggregateSubDeviceUIDs(of aggregate: AudioDeviceID) -> [String] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyFullSubDeviceList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(aggregate, &address) else { return [] }
        var value: CFArray?
        var size = UInt32(MemoryLayout<CFArray?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(aggregate, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let value else { return [] }
        return value as? [String] ?? []
    }

    /// True when `device` is a member of `aggregate`. Opening a member device
    /// directly while its aggregate is the active default output can block
    /// coreaudiod in AudioDeviceCreateIOProcID (seen on a mini whose default
    /// output is a Multi-Output device containing BlackHole 2ch).
    static func isMember(_ device: AudioDeviceID, ofAggregate aggregate: AudioDeviceID) -> Bool {
        guard let deviceUID = uid(of: device) else { return false }
        return aggregateSubDeviceUIDs(of: aggregate).contains(deviceUID)
    }

    static func describe(_ device: AudioDeviceID) -> String {
        "\(name(of: device) ?? "unknown") [uid=\(uid(of: device) ?? "?")]"
    }
}
