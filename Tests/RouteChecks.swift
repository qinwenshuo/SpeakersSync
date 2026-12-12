import Foundation
import CoreAudio

@main
struct RouteChecks {
    static func main() {
        let hole = AudioDevice(id: 1, uid: "BlackHole2ch_UID", name: "BlackHole 2ch", inputs: 2, outputs: 2, rate: 48000)
        let mic = AudioDevice(id: 2, uid: "BuiltInMic", name: "Mac 麦克风", inputs: 1, outputs: 0, rate: 48000, transport: kAudioDeviceTransportTypeBuiltIn)
        let a = AudioDevice(id: 3, uid: "BuiltInSpeaker", name: "Mac Speakers", inputs: 0, outputs: 2, rate: 44100)
        let b = AudioDevice(id: 4, uid: "Sony", name: "SRS-XB23", inputs: 0, outputs: 2, rate: 44100)
        let c = AudioDevice(id: 5, uid: "Third", name: "Third speaker", inputs: 0, outputs: 2, rate: 48000)
        let aggregate = AudioDevice(id: 6, uid: "Aggregate", name: "Multi Output", inputs: 0, outputs: 2, rate: 48000, transport: kAudioDeviceTransportTypeAggregate)
        precondition(mic.isCalibrationMicrophone, "Built-in microphone is available only as a measurement input")
        precondition(!hole.isCalibrationMicrophone, "Loopback driver is not a measurement microphone")
        let bluetoothMic = AudioDevice(id: 7, uid: "BTMic", name: "BT Mic", inputs: 1, outputs: 2, rate: 16000, transport: kAudioDeviceTransportTypeBluetooth)
        precondition(!bluetoothMic.isCalibrationMicrophone, "Calibration must not trigger Bluetooth headset mode")
        let devices = [hole, mic, a, b, c, aggregate]
        func issue(_ a: UInt32 = 3, _ b: UInt32 = 4, _ c: UInt32 = 0, _ system: UInt32 = 3) -> String? {
            RoutingPolicy.issue(devices: devices, a: a, b: b, c: c, systemOutput: system)
        }
        precondition(issue() == nil, "Native capture must work with a physical default output")
        precondition(RoutingPolicy.issue(devices: [a,b], a: 3, b: 4, systemOutput: 3) == nil, "BlackHole must not be required")
        precondition(issue(2) != nil, "Microphone cannot be an output")
        precondition(issue(0) == nil, "A may be empty while B is playing")
        precondition(issue(0, 0, 5) == nil, "C can be the only output")
        precondition(issue(0, 0, 0) == nil, "All outputs off is a valid silent state")
        precondition(issue(3, 0, 0) == nil, "Single-speaker operation must be supported")
        precondition(issue(3, 4, 0, 1) != nil, "Previous BlackHole default must prompt migration")
        precondition(issue(3, 3) != nil, "Duplicate outputs must be rejected")
        precondition(issue(1) != nil, "BlackHole cannot receive processed output")
        precondition(issue(3, 4, 5) == nil, "Third output must be supported")
        precondition(issue(3, 4, 3) != nil, "C cannot duplicate A")
        precondition(issue(3, 4, 2) != nil, "C cannot select a microphone")
        precondition(issue(6) != nil && issue(3, 4, 0, 6) != nil, "Aggregate paths must not bypass processing")
        // Volume: full range, no double attenuation, mute and echo handling.
        func gain(_ v: Double, _ m: Double, _ muted: Bool = false, _ hw: Bool = true) -> Double {
            VolumePolicy.laneGain(volume: v, master: m, muted: muted, hardware: hw)
        }
        precondition(gain(0, 1) == 0 && gain(1, 0) == 0 && gain(1, 0, false, false) == 0, "Zero must be silent")
        precondition(gain(1, 1) == 1 && gain(1, 1, false, false) == 1, "Full must be unattenuated")
        precondition(gain(1, 0.3) == 1, "Hardware master must not be applied twice")
        precondition(gain(1, 0.5, false, false) == 0.25, "Devices without a volume use software master")
        precondition(gain(1, 1, true) == 0, "System mute silences every lane")
        precondition((0...100).allSatisfy { abs(VolumePolicy.slider(VolumePolicy.gain(Double($0)/100)) - Double($0)/100) < 1e-9 })
        let t = Date(timeIntervalSince1970: 0)
        var tracker = SystemVolumeTracker()
        tracker.wrote(3, at: t)
        precondition(tracker.observe(3, 0.2, master: 0.5, at: t+0.1) == nil, "Echo of our own write is ignored")
        precondition(tracker.observe(3, 0.49, master: 0.5, at: t+1) == nil, "Device rounding is not a user change")
        precondition(tracker.observe(3, 0.49, master: 0.5, at: t+2) == nil)
        precondition(tracker.observe(3, 0.505, master: 0.5, at: t+3) == 0.505, "Fine volume-key steps are followed")
        precondition(tracker.observe(4, 0.9, master: 0.5, at: t+4) == nil, "Another device is not the system output")
        tracker.wrote(3, at: t+5)
        precondition(tracker.observe(3, 0.8, master: 0.5, at: t+6) == 0.8, "A change during settling is not lost")
        precondition(AppLanguage.isChinese(["zh-Hans-US", "en-US"]) && AppLanguage.isChinese(["zh_TW"]))
        precondition(!AppLanguage.isChinese(["en-US", "zh-Hans-US"]) && !AppLanguage.isChinese(["ja-JP"]) && !AppLanguage.isChinese([]))
        precondition(AppLanguage.chinese.usesChinese && !AppLanguage.english.usesChinese)
        print("Language checks: PASS (follows first system language, manual override)")
        print("Volume checks: PASS (full range, system master, mute, echo suppression)")
        print("Native routing checks: PASS (no BlackHole required, physical outputs, third lane, migration)")
    }
}
