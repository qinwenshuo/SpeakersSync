import Foundation
import CoreAudio

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputs: Int
    let outputs: Int
    let rate: Double
    var transport: UInt32 = kAudioDeviceTransportTypeUnknown
    var isBlackHole2ch: Bool { inputs >= 2 && uid == "BlackHole2ch_UID" }
    var isBlackHole: Bool { uid.hasPrefix("BlackHole") || name.localizedCaseInsensitiveContains("BlackHole") }
    var isUsableOutput: Bool {
        outputs > 0 && !isBlackHole && ![kAudioDeviceTransportTypeVirtual,
            kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate].contains(transport)
    }
    var isCalibrationMicrophone: Bool {
        inputs > 0 && !isBlackHole && [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB,
            kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire].contains(transport)
    }
    var label: String { "\(name) · \(Int(rate)) Hz" }
}

enum DeviceCatalog {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String {
        var a = address(selector)
        let storage = UnsafeMutablePointer<Unmanaged<CFString>?>.allocate(capacity: 1)
        storage.initialize(to: nil)
        defer { storage.deinitialize(count: 1); storage.deallocate() }
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, storage) == noErr,
              let value = storage.pointee else { return "Unknown" }
        // Core Audio's Name and UID getters return a retained CFString.
        return value.takeRetainedValue() as String
    }
    static func number(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var a = address(selector); var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }
    static func defaultOutput() -> AudioDeviceID {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr else { return 0 }
        return id
    }
    static func channels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }
    static func all() -> [AudioDevice] {
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
        guard size >= MemoryLayout<AudioDeviceID>.size else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        let result = ids.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, $0.baseAddress!)
        }
        guard result == noErr else { return [] }
        return ids.compactMap { id in
            var alive: UInt32 = 0
            var aliveSize = UInt32(MemoryLayout<UInt32>.size)
            var aliveAddress = address(kAudioDevicePropertyDeviceIsAlive)
            guard AudioObjectGetPropertyData(id, &aliveAddress, 0, nil, &aliveSize, &alive) == noErr, alive != 0 else { return nil }
            var rate = 0.0
            var rateSize = UInt32(MemoryLayout<Double>.size)
            var rateAddress = address(kAudioDevicePropertyNominalSampleRate)
            guard AudioObjectGetPropertyData(id, &rateAddress, 0, nil, &rateSize, &rate) == noErr, rate.isFinite else { return nil }
            return AudioDevice(id: id, uid: string(id, kAudioDevicePropertyDeviceUID),
                               name: string(id, kAudioObjectPropertyName),
                               inputs: channels(id, kAudioDevicePropertyScopeInput),
                               outputs: channels(id, kAudioDevicePropertyScopeOutput), rate: rate,
                               transport: number(id, kAudioDevicePropertyTransportType))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

// Native taps capture system playback, never microphone input.
enum RoutingPolicy {
    static func issue(devices: [AudioDevice], a: UInt32, b: UInt32, c: UInt32 = 0, systemOutput: UInt32) -> String? {
        let selected = [a, b, c].filter { $0 != 0 }
        guard Set(selected).count == selected.count,
              selected.allSatisfy({ id in devices.contains { $0.id == id && $0.isUsableOutput } }) else {
            return "每路可单独开启或关闭，选择的设备不能重复；不能选择麦克风、BlackHole 或多输出设备。"
        }
        guard devices.contains(where: { $0.id == systemOutput && $0.isUsableOutput }) else {
            return "请将系统设置 → 声音 → 输出切回普通扬声器，例如 MacBook Pro Speakers；新版无需 BlackHole 或多输出设备。"
        }
        return nil
    }
}
