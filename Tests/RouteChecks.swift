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
        print("Native routing checks: PASS (no BlackHole required, physical outputs, third lane, migration)")
    }
}
