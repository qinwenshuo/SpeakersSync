import Foundation

struct CalibrationIssue: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
struct CalibrationReading: Sendable {
    let latencyMS: Double
    let rms: Double
    let snrDB: Double
    let correlation: Double
}
struct CalibrationSpeaker {
    let id: Int
    let uid: String
    let name: String
    let oldVolume: Double
    let oldDelay: Double
    var readings: [CalibrationReading] = []
}
struct CalibrationSuggestion: Identifiable {
    let id: Int
    let uid: String
    let name: String
    let arrivalMS: Double
    let oldDelay: Double
    let newDelay: Double
    let oldVolume: Double
    let newVolume: Double
    let snrDB: Double
}
enum CalibrationPlanner {
    static func suggestions(_ speakers: [CalibrationSpeaker]) throws -> [CalibrationSuggestion] {
        guard speakers.count >= 2, Set(speakers.map(\.uid)).count == speakers.count else {
            throw CalibrationIssue(message: L("At least two different speakers are needed.", "至少需要两台不同的音响。"))
        }
        func median(_ numbers: [Double]) -> Double { numbers.sorted()[numbers.count/2] }
        var arrivals: [Double] = [], levels: [Double] = []
        for speaker in speakers {
            guard speaker.readings.count >= 3, speaker.oldVolume.isFinite, speaker.oldVolume > 0, speaker.oldVolume <= 1,
                  speaker.oldDelay.isFinite, (0...1000).contains(speaker.oldDelay),
                  speaker.readings.allSatisfy({ $0.latencyMS.isFinite && (-80...1800).contains($0.latencyMS) &&
                      $0.rms.isFinite && $0.rms > 0 && $0.snrDB.isFinite && $0.snrDB >= 12 &&
                      $0.correlation.isFinite && $0.correlation >= 0.25 }) else {
                throw CalibrationIssue(message: L("The measurement of \(speaker.name) wasn't clear enough. Keep the room quiet and try again.", "\(speaker.name) 的测量质量不足，请保持安静后重测。"))
            }
            let times = speaker.readings.map(\.latencyMS), amplitudes = speaker.readings.map(\.rms)
            guard times.max()! - times.min()! <= 5 else {
                throw CalibrationIssue(message: L("The delay of \(speaker.name) varied by more than 5 ms. Check its Bluetooth connection and try again.", "\(speaker.name) 三次延迟变化超过 5 ms，请检查蓝牙连接并重测。"))
            }
            guard 20*log10(amplitudes.max()!/amplitudes.min()!) <= 2 else {
                throw CalibrationIssue(message: L("The loudness of \(speaker.name) varied. Don't move the microphone or change the speaker's volume while measuring.", "\(speaker.name) 三次响度不稳定，请勿移动麦克风或调整音响音量。"))
            }
            arrivals.append(median(times)); levels.append(median(amplitudes))
        }
        let slowest = arrivals.max()!, earliest = arrivals.min()!
        guard slowest-earliest <= 1000 else { throw CalibrationIssue(message: L("The speakers are more than 1000 ms apart, which is beyond the adjustable range.", "音响之间的延迟差超过 1000 ms，超出当前可调范围。")) }
        // Match the quietest existing effective level; never raise any previous lane gain.
        let target = zip(levels, speakers).map { $0.0 * $0.1.oldVolume }.min()!
        return speakers.indices.map { index in
            let speaker = speakers[index]
            return CalibrationSuggestion(id: speaker.id, uid: speaker.uid, name: speaker.name,
                arrivalMS: arrivals[index]-earliest, oldDelay: speaker.oldDelay,
                newDelay: (slowest-arrivals[index]).rounded(), oldVolume: speaker.oldVolume,
                newVolume: min(speaker.oldVolume, max(0, target/levels[index])),
                snrDB: speaker.readings.map(\.snrDB).min()!)
        }
    }
}
