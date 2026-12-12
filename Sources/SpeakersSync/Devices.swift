import Foundation
import CoreAudio
import AudioToolbox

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
            return L("Each speaker needs its own device. Virtual and multi-output devices can't be used.", "每台音响需要选择不同的设备，不能选择虚拟设备或多输出设备。")
        }
        guard devices.contains(where: { $0.id == systemOutput && $0.isUsableOutput }) else {
            return L("In System Settings → Sound → Output, choose a regular speaker, such as MacBook Pro Speakers.", "请在系统设置 → 声音 → 输出中选择普通扬声器，例如 MacBook Pro Speakers。")
        }
        return nil
    }
}

// The device's own volume, i.e. what the macOS volume keys and Sound settings change.
enum HardwareVolume {
    static var volumeAddress: AudioObjectPropertyAddress {
        DeviceCatalog.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    }
    static var muteAddress: AudioObjectPropertyAddress {
        DeviceCatalog.address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
    }
    private static func settable(_ id: AudioDeviceID, _ address: AudioObjectPropertyAddress) -> Bool {
        var a = address; var result = DarwinBoolean(false)
        return AudioObjectHasProperty(id, &a) && AudioObjectIsPropertySettable(id, &a, &result) == noErr && result.boolValue
    }
    /// nil when the device has no volume that software can control (many HDMI / USB DACs).
    static func read(_ id: AudioDeviceID) -> Double? {
        guard id != 0, settable(id, volumeAddress) else { return nil }
        var a = volumeAddress; var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr, value.isFinite else { return nil }
        return Double(min(1, max(0, value)))
    }
    @discardableResult
    static func write(_ id: AudioDeviceID, _ level: Double) -> Bool {
        guard id != 0, level.isFinite, settable(id, volumeAddress) else { return false }
        var a = volumeAddress; var value = Float32(min(1, max(0, level)))
        return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }
    static func muted(_ id: AudioDeviceID) -> Bool {
        var a = muteAddress; var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard id != 0, AudioObjectHasProperty(id, &a) else { return false }
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr && value != 0
    }
    static func unmute(_ id: AudioDeviceID) {
        guard muted(id), settable(id, muteAddress) else { return }
        var a = muteAddress; var value: UInt32 = 0
        AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }
}

enum VolumePolicy {
    // Square-law taper: 0 is silent, 1 is unchanged, and the travel between sounds even.
    static func gain(_ slider: Double) -> Double { slider.isFinite ? pow(min(1, max(0, slider)), 2) : 0 }
    static func slider(_ gain: Double) -> Double { gain.isFinite ? min(1, max(0, gain)).squareRoot() : 0 }
    /// Software gain for one lane. The master lives in the device when it has a volume
    /// control, and falls back to software otherwise, so it is never applied twice.
    static func laneGain(volume: Double, master: Double, muted: Bool, hardware: Bool) -> Double {
        guard !muted, master > 0 else { return 0 }
        return gain(volume) * (hardware ? 1 : gain(master))
    }
}

/// Tells a volume change made by the user in macOS apart from the echo of our own write.
struct SystemVolumeTracker {
    static let settle: TimeInterval = 0.5
    private var device: AudioDeviceID = 0
    private var baseline: Double?
    private var wroteAt = Date.distantPast
    mutating func wrote(_ id: AudioDeviceID, at now: Date = Date()) { device = id; baseline = nil; wroteAt = now }
    /// Returns the new master when the user changed the system volume, else nil.
    mutating func observe(_ id: AudioDeviceID, _ level: Double, master: Double, at now: Date = Date()) -> Double? {
        guard id == device, now.timeIntervalSince(wroteAt) >= Self.settle else { return nil }
        guard let old = baseline else {
            baseline = level
            // Devices round to their own steps; only a larger difference is a real change.
            return abs(level - master) > 0.04 ? level : nil
        }
        guard abs(level - old) > 0.001 else { return nil }
        baseline = level
        return level
    }
}
