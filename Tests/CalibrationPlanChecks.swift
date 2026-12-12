import Foundation

@main
struct CalibrationPlanChecks {
    static func main() throws {
        func speaker(_ id: Int, _ time: Double, _ rms: Double, _ volume: Double = 1) -> CalibrationSpeaker {
            CalibrationSpeaker(id: id, uid: "speaker-\(id)", name: "Speaker \(id)", oldVolume: volume, oldDelay: 33,
                readings: (-1...1).map { CalibrationReading(latencyMS: time+Double($0)*0.4, rms: rms,
                                                          snrDB: 30, correlation: 0.8) })
        }
        let plan = try CalibrationPlanner.suggestions([speaker(0,120,0.2,0.8),speaker(1,190,0.1),speaker(2,155,0.15)])
        precondition(plan.map(\.newDelay) == [70,0,35])
        precondition(abs(plan[0].newVolume-0.5)<1e-9 && abs(plan[1].newVolume-1)<1e-9)
        precondition(zip(plan.map(\.newVolume),[0.2,0.1,0.15]).allSatisfy { abs($0.0*$0.1-0.1)<1e-9 })
        precondition(plan.allSatisfy { $0.newVolume <= $0.oldVolume })
        // Existing low gain on a loud speaker constrains all gains; it must not be raised.
        let quiet = try CalibrationPlanner.suggestions([speaker(0,120,0.2,0.1),speaker(1,190,0.1)])
        precondition(quiet[0].newVolume <= 0.1 && quiet[1].newVolume <= 0.2+1e-9)
        var unstable = speaker(0,120,0.2)
        unstable.readings[2] = CalibrationReading(latencyMS: 140,rms: 0.2,snrDB: 30,correlation: 0.8)
        do { _ = try CalibrationPlanner.suggestions([unstable,speaker(1,190,0.1)]); fatalError("Must reject inconsistent timing") }
        catch is CalibrationIssue {}
        do { _ = try CalibrationPlanner.suggestions([speaker(0,0,0.2),speaker(1,1500,0.1)]); fatalError("Must reject delay range overflow") }
        catch is CalibrationIssue {}
        print("Calibration planning: PASS (alignment, equalization, no amplification, quality rejection)")
    }
}
