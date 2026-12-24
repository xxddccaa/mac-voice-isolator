import CoreAudio
import Foundation

/// UID of the virtual microphone published by the Voice Isolator driver.
let virtualDeviceUID = "VoiceIsolatorDevice_UID"

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int

    var isVirtualMic: Bool { uid == virtualDeviceUID }
}

enum AudioDevices {
    fileprivate static func objectIDs(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0
        else { return [] }

        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids
    }

    fileprivate static func scalar(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func all() -> [AudioDevice] {
        objectIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).compactMap { id in
            guard let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else { return nil }
            let name = stringProperty(id, kAudioObjectPropertyName) ?? uid
            return AudioDevice(
                id: id, uid: uid, name: name,
                inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
                outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput))
        }
    }

    /// Real microphones the app can listen to (never its own virtual device).
    static func inputs(in devices: [AudioDevice] = all()) -> [AudioDevice] {
        devices.filter { $0.inputChannels > 0 && !$0.isVirtualMic }
    }

    static func virtualMic(in devices: [AudioDevice] = all()) -> AudioDevice? {
        devices.first { $0.isVirtualMic }
    }

    static func defaultInputID() -> AudioDeviceID? {
        let id = scalar(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
        return id == 0 ? nil : id
    }

    /// The mic to capture from. `uid` empty means "follow the system default".
    /// When the system default is our own virtual mic, falls back to another
    /// input so the app never records its own output.
    static func resolveInput(uid: String, from inputs: [AudioDevice]) -> AudioDevice? {
        if !uid.isEmpty, let match = inputs.first(where: { $0.uid == uid }) {
            return match
        }
        if let def = defaultInputID(), let match = inputs.first(where: { $0.id == def }) {
            return match
        }
        // Prefer the built-in microphone, then anything else.
        return inputs.first(where: { $0.name.localizedCaseInsensitiveContains("MacBook") })
            ?? inputs.first
    }

    fileprivate static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, ptr)
        }
        guard err == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Calls `onChange` on the main queue when devices are added or removed or the
/// default input changes.
final class AudioDeviceWatcher {
    private let onChange: () -> Void
    private var addresses: [AudioObjectPropertyAddress] = [
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain),
    ]
    private var block: AudioObjectPropertyListenerBlock?

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onChange()
        }
        self.block = block
        for i in addresses.indices {
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addresses[i], DispatchQueue.main, block)
        }
    }

    deinit {
        guard let block else { return }
        for i in addresses.indices {
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addresses[i], DispatchQueue.main, block)
        }
    }
}

// MARK: - Who is using the virtual mic

/// Custom property published by the driver: how many apps (other than this
/// one) are running I/O on the virtual mic right now.
private var activeUsersAddress = AudioObjectPropertyAddress(
    mSelector: AudioObjectPropertySelector(0x7669_5573), // 'viUs'
    mScope: kAudioObjectPropertyScopeGlobal,
    mElement: kAudioObjectPropertyElementMain)

extension AudioDevices {
    /// Number of call apps listening to the virtual mic, or nil when the
    /// installed driver is too old to report it.
    static func virtualMicUsers(_ device: AudioDeviceID) -> Int? {
        var address = activeUsersAddress
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        let err = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, ptr)
        }
        guard err == noErr, let value else { return nil }
        let number = value.takeRetainedValue() as? NSNumber
        return number?.intValue ?? 0
    }
}

/// Calls `onChange` on the main queue when the number of apps listening to the
/// virtual mic changes.
final class VirtualMicUsageWatcher {
    private let device: AudioDeviceID
    private var address = activeUsersAddress
    private var runningAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private var block: AudioObjectPropertyListenerBlock?
    private var reader: AudioObjectID?
    private var driverBusy = false
    private(set) var hasListener = false
    var isDriverBusy: Bool { driverBusy }

    init(device: AudioDeviceID, onChange: @escaping () -> Void) {
        self.device = device
        let block: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        self.block = block
        AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main, block)
        AudioObjectAddPropertyListenerBlock(device, &runningAddress, DispatchQueue.main, block)
        refreshDriver()
    }

    func refreshDriver() {
        driverBusy = AudioDevices.virtualMicUsers(device) != 0
        refreshListener()
    }

    @discardableResult
    func refreshListener() -> Bool {
        let previous = hasListener
        if #available(macOS 14.2, *), driverBusy {
            if let reader, isReading(reader) { return false }
            reader = nil
            if AudioDevices.scalar(device, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 {
                reader = AudioDevices.objectIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
                    .first(where: isReading)
            }
            hasListener = reader != nil
        } else {
            reader = nil
            hasListener = driverBusy
        }
        return previous != hasListener
    }

    @available(macOS 14.2, *)
    func readers(for bundleID: String) -> (present: Bool, exclusive: Bool) {
        let processes = AudioDevices.objectIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
        var present = false
        var other = false
        for process in processes where isReading(process) {
            if AudioDevices.stringProperty(process, kAudioProcessPropertyBundleID) == bundleID {
                present = true
            } else {
                other = true
            }
        }
        return (present, present && !other)
    }

    @available(macOS 14.2, *)
    private func isReading(_ process: AudioObjectID) -> Bool {
        guard AudioDevices.scalar(process, kAudioProcessPropertyIsRunningInput) == 1,
              let pid = AudioDevices.scalar(process, kAudioProcessPropertyPID), pid != UInt32(getpid()) else { return false }
        return AudioDevices.objectIDs(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
            .contains(device)
    }

    deinit {
        if let block {
            AudioObjectRemovePropertyListenerBlock(device, &address, DispatchQueue.main, block)
            AudioObjectRemovePropertyListenerBlock(device, &runningAddress, DispatchQueue.main, block)
        }
    }
}
