import XCTest
import WhoopProtocol
@testable import StrandAnalytics

final class EnergyProfileTests: XCTestCase {
    private func referenceProfile() throws -> EnergyProfile {
        // Synthetic profile with a Mifflin-St Jeor rate of exactly 1.13 kcal/min.
        try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 71, heightCm: 173.952))
    }

    private func readings(_ bpm: Int, from start: Int = 0, seconds: Int = 60) -> [HRSample] {
        (start..<(start + seconds)).map { HRSample(ts: $0, bpm: bpm) }
    }

    func testSleepTakesPrecedenceOverStepsAndAnExplicitWorkout() throws {
        let profile = try referenceProfile()
        var context = EnergyProfile.ActivityContext()
        context.asleep.insert(integersIn: 59..<61)
        context.workouts.insert(integersIn: 60..<120)
        let steps = (59..<120).map { StepSample(ts: $0, counter: $0, activityClass: 1) }
        let minutes = profile.minutes(readings(68) + readings(150, from: 60), restingHR: 73, before: 120,
                                      steps: steps, context: context)
        XCTAssertEqual(minutes.compactMap(\.activity?.state), [.asleep, .asleep])
        XCTAssertEqual(minutes.map(\.activeKcal), [0, 0])
        XCTAssertEqual(try XCTUnwrap(minutes.first).restingKcal, 1.13, accuracy: 1e-9)
    }

    func testHouseholdMovementAndTwoIsolatedStepsNeedNoWalkingLabel() throws {
        let profile = try referenceProfile()
        let rows = (59..<180).map { ts in
            StepSample(ts: ts, counter: min(20, ts - 59) + (ts >= 135 ? 2 : 0), activityClass: 0)
        }
        let minutes = profile.minutes(readings(95, from: 60) + readings(73, from: 120), restingHR: 73,
                                      before: 180, steps: rows)
        XCTAssertEqual(minutes.compactMap(\.activity?.state), [.awakePassive, .awakePassive])
        XCTAssertEqual(try XCTUnwrap(minutes.first).activeKcal, 0.75211, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(minutes.last).activeKcal, 0.12399, accuracy: 1e-6)
    }

    func testDeskMinuteUsesMeanPulseAndNoAssumedRestingPulse() throws {
        let profile = try referenceProfile()
        let rows = readings(60, seconds: 30) + readings(110, from: 30, seconds: 30)
        let minute = try XCTUnwrap(profile.minutes(rows, restingHR: 73, before: 60).first)
        XCTAssertEqual(minute.activeKcal, 0.18131, accuracy: 1e-6)
        let missing = try XCTUnwrap(profile.minutes(rows, restingHR: nil, before: 60).first)
        XCTAssertEqual(missing.activeKcal, 0.07571, accuracy: 1e-6)
        XCTAssertEqual(missing.restingKcal, 1.13, accuracy: 1e-9)
    }

    func testBriskNonWorkoutWalk() throws {
        let steps = (59..<1260).map { StepSample(ts: $0, counter: ($0 - 59) * 94 / 60, activityClass: 1) }
        let minutes = try referenceProfile().minutes(readings(116, from: 60, seconds: 1200), restingHR: 73,
                                                     before: 1260, steps: steps)
        XCTAssertEqual(minutes.count, 20)
        let total = minutes.reduce(0) { $0 + $1.activeKcal }
        XCTAssertTrue((54...62).contains(total))
        XCTAssertEqual(total, 54.4654, accuracy: 1e-5)
    }

    func testSeatedStressNeverSelectsExerciseAndCapsPassiveEffort() throws {
        let profile = try referenceProfile()
        let minutes = profile.minutes(readings(115, seconds: 3600), restingHR: 73, before: 3600)
        XCTAssertEqual(minutes.count, 60)
        let total = minutes.reduce(0) { $0 + $1.activeKcal }
        XCTAssertLessThan(total, 27)
        XCTAssertEqual(total, 26.7186, accuracy: 1e-5)
        let capped = try XCTUnwrap(profile.minutes(readings(200), restingHR: 73, before: 60).first)
        XCTAssertEqual(capped.activeKcal, 0.44 + 0.07571, accuracy: 1e-6)
    }

    func testExplicitWorkoutUsesNetKeytelWithAPassiveFloor() throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 80, heightCm: 180))
        var context = EnergyProfile.ActivityContext()
        context.workouts.insert(integersIn: 0..<120)
        let steps = (59..<120).map { StepSample(ts: $0, counter: $0 * 2, activityClass: 2) }
        let minutes = profile.minutes(readings(150) + readings(70, from: 60), restingHR: 60, before: 120,
                                      steps: steps, context: context)
        XCTAssertEqual(minutes.compactMap(\.activity?.state), [.activeWorkout, .activeWorkout])
        let first = try XCTUnwrap(minutes.first)
        XCTAssertEqual(first.restingKcal + first.activeKcal, 62.5016 / 4.184, accuracy: 1e-8)
        let passive = profile.minutes(readings(70, from: 60), restingHR: 60, before: 120, steps: steps)
        XCTAssertEqual(minutes.last?.activeKcal, passive.last?.activeKcal)
    }

    func testWristMotionExcludesStepSecondsAndDistinguishesStillFromMissing() throws {
        let profile = try referenceProfile()
        let steps = (59..<240).map { StepSample(ts: $0, counter: min(10, $0 - 59), activityClass: 0) }
        var context = EnergyProfile.ActivityContext()
        context.gravity = (60..<190).map { ts in
            GravitySample(ts: ts, x: 0, y: 0, z: 1, dynAccel: ts < 100 || ts >= 180 ? 0.1 : 0)
        }
        let minutes = profile.minutes(readings(73, from: 60, seconds: 180), restingHR: 73, before: 240,
                                      steps: steps, context: context)
        XCTAssertEqual(minutes.count, 3)
        XCTAssertEqual(try XCTUnwrap(minutes.first).activeKcal, 0.2414 + 0.14 * 1.13 * 0.5, accuracy: 1e-8)
        XCTAssertEqual(minutes.dropFirst().first?.activeKcal, 0)
        XCTAssertEqual(try XCTUnwrap(minutes.last).activeKcal, 0.07571, accuracy: 1e-8)
    }

    func testShorterReplayCannotEraseStepsOrPairedMotionButACompleteCorrectionCan() throws {
        let profile = try referenceProfile()
        var context = EnergyProfile.ActivityContext()
        context.gravity = (60..<120).map { GravitySample(ts: $0, x: 0, y: 0, z: 1, dynAccel: $0 < 90 ? 0.1 : 0) }
        let rows = (59..<120).map { StepSample(ts: $0, counter: $0 / 2, activityClass: 1) }
        func minute(_ steps: [StepSample]) throws -> EnergyProfile.ActiveMinute {
            try XCTUnwrap(profile.minutes([], restingHR: nil, before: 120, steps: steps, context: context).first?.activity)
        }
        let original = try minute(rows)
        let partial = try minute(Array(rows.suffix(31)))
        XCTAssertGreaterThan(partial.kcal, 0, "Count partial steps on first receipt")
        XCTAssertEqual(partial.fillingGaps(from: original).kcal, original.kcal, accuracy: 1e-8)
        XCTAssertEqual(original.fillingGaps(from: partial).kcal, original.kcal, accuracy: 1e-8)
        let corrected = try minute((59..<120).map { StepSample(ts: $0, counter: $0 / 3, activityClass: 1) })
        XCTAssertLessThan(corrected.kcal, original.kcal)
        XCTAssertEqual(corrected.fillingGaps(from: original).kcal, corrected.kcal, accuracy: 1e-8)
    }

    func testShorterPulseReplayCannotChangePassiveOrWorkoutEffort() throws {
        let profile = try referenceProfile()
        let high = HRSample(ts: 0, bpm: 155)
        let low = HRSample(ts: 30, bpm: 75)
        var context = EnergyProfile.ActivityContext()
        func minute(_ rows: [HRSample]) throws -> EnergyProfile.ActiveMinute {
            try XCTUnwrap(profile.minutes(rows, restingHR: 70, before: 60, context: context).first?.activity)
        }
        for workout in [false, true] {
            if workout { context.workouts.insert(0) }
            let original = try minute([high, low])
            let partial = try minute([low, low]).fillingGaps(from: original)
            XCTAssertEqual(partial.kcal, original.kcal, accuracy: 1e-8)
            XCTAssertEqual(try minute([high]).fillingGaps(from: partial).kcal, original.kcal, accuracy: 1e-8)
            let correction = try minute([HRSample(ts: 0, bpm: 75), low])
            XCTAssertLessThan(correction.kcal, original.kcal)
            XCTAssertEqual(correction.fillingGaps(from: partial).kcal, correction.kcal, accuracy: 1e-8)
        }
    }

    func testCounterResetsAndUnfinishedHistoryDoNotCreateActivity() throws {
        let profile = try referenceProfile()
        let rows = (59..<210).map { second in
            StepSample(ts: second, counter: second < 80 ? 500 : max(0, second - 119), activityClass: 1)
        }
        let minutes = profile.minutes([], restingHR: nil, before: 240, steps: rows)
        XCTAssertEqual(minutes.map(\.start), [120])
        XCTAssertEqual(try XCTUnwrap(minutes.first).activeKcal, 60 * 0.02414 + 0.07571, accuracy: 1e-8)
    }

    func testMotionAndIsolatedStepsSurviveAPulseGapButNotTimeOffWrist() throws {
        let profile = try referenceProfile()
        var context = EnergyProfile.ActivityContext()
        context.offWrist.insert(integersIn: 180..<240)
        context.gravity = (120..<240).map { GravitySample(ts: $0, x: 0, y: 0, z: 1, dynAccel: 0.1) }
        let steps = (59..<300).map { ts in
            StepSample(ts: ts, counter: ts < 75 ? 0 : 2, activityClass: ts < 120 ? nil : 0)
        }
        let minutes = profile.minutes([], restingHR: 73, before: 300, steps: steps, context: context)
        XCTAssertEqual(minutes.map(\.start), [60, 120, 240])
        XCTAssertEqual(try XCTUnwrap(minutes.first).activeKcal, 0.12399, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(minutes.dropFirst().first).activeKcal, 0.14 * 1.13, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(minutes.last).activeKcal, 0.07571, accuracy: 1e-8)
    }

    func testSparsePulseDoesNotFillDisconnectsOffWristOrTheOpenMinute() throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "female", weightKg: 65, heightCm: 170))
        let dense = try XCTUnwrap(profile.minutes(readings(150), restingHR: 55, before: 60).first)
        XCTAssertEqual(dense.restingKcal, 1376.5 / 1440, accuracy: 1e-8)
        var context = EnergyProfile.ActivityContext()
        context.offWrist.insert(integersIn: 120..<180)
        let sparse = [0, 30, 30, 120, 150, 600, 630].map { HRSample(ts: $0, bpm: 150) }
        let minutes = profile.minutes(sparse.reversed(), restingHR: 55, before: 655, context: context)
        XCTAssertEqual(minutes.map(\.start), [0])
        XCTAssertEqual(try XCTUnwrap(minutes.first).activeKcal, dense.activeKcal, accuracy: 1e-8)
        XCTAssertTrue(profile.minutes([], restingHR: 55, before: 655).isEmpty)
        XCTAssertTrue(profile.minutes(readings(251) + readings(0, from: 60), restingHR: 55, before: 120).isEmpty)
    }

    func testLateReadingsCannotBorrowRestingSecondsFromTheUnfinishedMinute() throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 80, heightCm: 180))
        let rows = [HRSample(ts: 42, bpm: 150), HRSample(ts: 57, bpm: 150)]
        let late = try XCTUnwrap(profile.minutes(rows, restingHR: 60, before: 60).first)
        XCTAssertEqual(late.restingKcal, 1755.0 * 18 / 86_400, accuracy: 1e-9)
    }

    func testNeverSubstitutesDefaultDemographicsForUnavailableOrInvalidHealthData() {
        XCTAssertNil(EnergyProfile(age: 35, sex: "", weightKg: 65, heightCm: 170))
        XCTAssertNil(EnergyProfile(age: 17, sex: "female", weightKg: 65, heightCm: 170))
        XCTAssertNil(EnergyProfile(age: 35, sex: "female", weightKg: .nan, heightCm: 170))
        XCTAssertNil(EnergyProfile(age: 35, sex: "female", weightKg: 65, heightCm: 1.7))
        XCTAssertNil(EnergyProfile(age: 35, sex: "male", weightKg: 0, heightCm: 180))
    }

    func testDecember20VitalRowsReplay() throws {
        guard let path = ProcessInfo.processInfo.environment["RELAYSYNC_DEC20_CSV"] else {
            throw XCTSkip("Set RELAYSYNC_DEC20_CSV to the private VitalRows export; never bundle it with the app.")
        }
        let csv = try String(contentsOfFile: path, encoding: .utf8)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var steps = [Int: Int](), pulse = [Int: Double]()
        var resting = [Double]()
        var asleep = IndexSet()
        for row in csv.split(whereSeparator: \.isNewline).dropFirst() {
            // This fixture's seven fields contain no embedded commas or escaped quotes.
            let fields = row.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            guard fields.count == 7 else { return XCTFail("Unexpected VitalRows format") }
            let start = try XCTUnwrap(iso.date(from: fields[1])).timeIntervalSince1970
            let end = try XCTUnwrap(iso.date(from: fields[2])).timeIntervalSince1970
            if fields[0] == "Sleep", ["Core", "Deep", "REM", "Asleep"].contains(fields[5]) {
                asleep.insert(integersIn: Int(start.rounded(.down))..<Int(end.rounded(.up)))
            }
            guard fields[6] == "RelaySync", end - start == 60 else { continue }
            let value = try XCTUnwrap(Double(fields[3]))
            switch fields[0] {
            case "Steps": steps[Int(start), default: 0] += Int(value)
            case "Heart rate": pulse[Int(start)] = value
            case "Resting energy": resting.append(value)
            default: break
            }
        }
        let profile = try referenceProfile()
        XCTAssertEqual(try XCTUnwrap(resting.sorted().dropFirst(resting.count / 2).first),
                       profile.restingKcalPerMinute, accuracy: 0.005)
        let stages = asleep.rangeView.map { StageSegment(start: $0.lowerBound, end: $0.upperBound, stage: "light") }
        let night = SleepSession(start: try XCTUnwrap(pulse.keys.min()), end: try XCTUnwrap(stages.last?.end),
                                 efficiency: 1, stages: stages, restingHR: nil, avgHRV: nil)
        let readings = pulse.map { HRSample(ts: $0.key, bpm: Int($0.value.rounded())) }
        let rhr = try XCTUnwrap(AnalyticsEngine.restingPulse(in: night, hr: readings, wristOff: []))
        XCTAssertEqual(rhr, 73)
        let end = try XCTUnwrap(pulse.keys.max()) + 60
        for (cutoff, expectedMinutes) in [(end / 300 * 300, 465), (end, 466)] {
            var total = 0.0, counted = 0, awake = 0
            for (start, bpm) in pulse where start < cutoff {
                let sleeping = asleep.intersects(integersIn: start..<(start + 60))
                let minute = profile.activeMinute(start: start, state: sleeping ? .asleep : .awakePassive,
                                                  steps: steps[start], meanHR: bpm, restingHR: rhr)
                total += minute.kcal
                if !sleeping { awake += 1; counted += steps[start] ?? 0 }
            }
            XCTAssertEqual(awake, expectedMinutes)
            XCTAssertEqual(counted, 12_170)
            XCTAssertTrue((420...470).contains(total), "Replay outside calibration: \(total) kcal")
            print("VitalRows replay: \(awake) awake minutes, \(counted) steps, \(total) kcal")
        }
    }
}
