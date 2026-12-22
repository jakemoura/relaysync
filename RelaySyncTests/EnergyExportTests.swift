import HealthKit
import StrandAnalytics
import WhoopProtocol
import WhoopStore
import XCTest
@testable import RelaySync

final class EnergyExportTests: XCTestCase {
    private let creditDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: creditDirectory.path) {
            try FileManager.default.removeItem(at: creditDirectory)
        }
        try super.tearDownWithError()
    }

    func testHealthPrefillShowsUSUnitsAndAgeAtLastBirthday() throws {
        let calendar = Calendar(identifier: .gregorian)
        let today = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 5, day: 8)))
        let draft = EnergySetup(
            weight: HKQuantity(unit: .gramUnit(with: .kilo), doubleValue: 72.5747792),
            height: HKQuantity(unit: .meterUnit(with: .centi), doubleValue: 180.34),
            birthday: DateComponents(year: 1990, month: 5, day: 9), sex: .female, now: today
        )
        XCTAssertEqual(draft.pounds, "160")
        XCTAssertEqual(draft.feet, "5")
        XCTAssertEqual(draft.inches, "11")
        XCTAssertEqual(draft.age, "35")
        let profile = try XCTUnwrap(draft.profile)
        XCTAssertEqual(profile.user.weightKg, 72.5747792, accuracy: 1e-5)
        XCTAssertEqual(profile.user.heightCm, 180.34, accuracy: 1e-5)
        XCTAssertEqual(profile.user.sex, "female")
    }

    func testMissingHealthValuesStayBlankUntilCompletedWithValidUSMeasurements() throws {
        var draft = EnergySetup(height: HKQuantity(unit: .inch(), doubleValue: 70), sex: .notSet)
        XCTAssertEqual([draft.pounds, draft.age, draft.sex], ["", "", ""])
        XCTAssertNil(draft.profile)
        draft.age = "39"
        draft.sex = "male"
        draft.pounds = "178.5"
        draft.inches = "12"
        XCTAssertNil(draft.profile)
        draft.inches = "-1"
        XCTAssertNil(draft.profile)
        draft.inches = "10,5"
        let profile = try XCTUnwrap(draft.profile)
        XCTAssertEqual(profile.user.heightCm, 179.07, accuracy: 1e-5)
        XCTAssertEqual(profile.user.weightKg, 80.9662, accuracy: 0.001)
    }

    func testOnlyEditedOrNewMeasurementsWriteBackToHealth() throws {
        let initial = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 160.023),
                                  height: HKQuantity(unit: .inch(), doubleValue: 71))
        var draft = initial
        draft.age = "38"
        draft.sex = "female"
        draft.pounds = "160.0"
        XCTAssertTrue(try draft.measurementEdits(from: initial).isEmpty)
        draft.pounds = "162.5"
        let weight = try draft.measurementEdits(from: initial)
        XCTAssertEqual(weight.map(\.quantityType), [HKQuantityType(.bodyMass)])
        XCTAssertEqual(try XCTUnwrap(weight.first).quantity.doubleValue(for: .pound()), 162.5, accuracy: 1e-5)
        draft.inches = "10.5"
        let entered = try draft.measurementEdits(from: EnergySetup())
        XCTAssertEqual(Set(entered.map(\.quantityType)), [HKQuantityType(.bodyMass), HKQuantityType(.height)])
        let height = try XCTUnwrap(entered.first { $0.quantityType == HKQuantityType(.height) })
        XCTAssertEqual(height.quantity.doubleValue(for: .inch()), 70.5, accuracy: 1e-5)
        XCTAssertEqual(height.metadata?[HKMetadataKeyWasUserEntered] as? Bool, true)
        draft.feet = ""
        XCTAssertThrowsError(try draft.measurementEdits(from: initial))
    }

    func testProfileAndConsentSurviveRelaunchWithoutReplacingLocalOverrides() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertNil(try EnergySetup.load(in: directory))
        var draft = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        draft.age = "33"
        draft.enabled = true
        try draft.save(in: directory)
        var edited = try XCTUnwrap(EnergySetup.load(in: directory))
        XCTAssertEqual(edited.activeProfile?.user.age, 33)
        edited.age = "34"
        edited.sex = "female"
        edited.enabled = false
        try edited.save(in: directory)
        let restored = try XCTUnwrap(EnergySetup.load(in: directory))
        XCTAssertEqual(restored, edited)
        XCTAssertNil(restored.activeProfile)
    }

    func testQuietMinutesBatchOnTheClockAndMovementStaysSeparate() throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 71, heightCm: 174))
        let readings = (0..<600).map { HRSample(ts: $0, bpm: 85) }
        let steps = (119..<600).map { StepSample(ts: $0, counter: min(20, $0 - 119), activityClass: 0) }
        let minutes = profile.minutes(readings, restingHR: 73, before: 600, steps: steps)
        let plan = EnergyExport(minutes, allowed: [EnergyExport.active], existing: .init())
        XCTAssertEqual(plan.samples.map(\.startDate.timeIntervalSince1970), [0, 120, 180, 300])
        XCTAssertEqual(plan.samples.map(\.endDate.timeIntervalSince1970), [120, 180, 300, 600])
        XCTAssertEqual(plan.samples.reduce(0) { $0 + $1.quantity.doubleValue(for: .kilocalorie()) },
                       minutes.reduce(0) { $0 + $1.activeKcal }, accuracy: 1e-9)
        let replay = EnergyExport(minutes, allowed: [EnergyExport.active], existing: .init(owned: plan.samples))
        XCTAssertTrue(replay.samples.isEmpty)
        XCTAssertTrue(replay.obsolete.isEmpty)
    }

    func testPartialBatchGrowsAndStaysIntactAfterLateWatchEnergy() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: false, active: true, at: 0)
        let rows = (0..<300).map { HRSample(ts: $0, bpm: 80 + $0 / 60 * 2) }
        let prices = try XCTUnwrap(setup.profile).minutes(rows, restingHR: 73, before: 300).map(\.activeKcal)
        let watch = HKQuantitySample(type: EnergyExport.active, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 2),
                                     start: Date(timeIntervalSince1970: 125), end: Date(timeIntervalSince1970: 150))
        var saved = [String: HKQuantitySample]()
        var totals = EnergyExport.ActiveTotals()
        func sync(_ readings: [HRSample], end: Int = 300, covered: Bool = false) async throws {
            _ = try await EnergyExport.sync(
                .init(range: 0..<end, readings: readings, restingHR: 73), setup: setup, allowed: setup.exportTypes,
                creditDirectory: creditDirectory, reportActivity: { totals = $0 },
                existing: { start, end, _ in
                    var history = EnergyExport.History(owned: saved.values.filter { $0.startDate < end && $0.endDate > start })
                    if covered, watch.startDate < end, watch.endDate > start {
                        history.record(watch, fromThisApp: false)
                    }
                    return history
                },
                save: { samples in
                    for sample in samples {
                        let key = try XCTUnwrap(sample.metadata?[HKMetadataKeySyncIdentifier] as? String)
                        saved[key] = sample
                    }
                },
                remove: { obsolete in
                    for sample in obsolete {
                        XCTAssertNotEqual(sample.uuid, watch.uuid)
                        saved = saved.filter { $0.value.uuid != sample.uuid }
                    }
                }
            )
        }
        try await sync(rows, end: 120)
        let key = try XCTUnwrap(saved.keys.first)
        XCTAssertEqual(totals.writtenMinutes, 2)
        try await sync(rows)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[key]?.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
        XCTAssertEqual(totals.writtenMinutes, 5)
        XCTAssertEqual(totals.writtenKcal, prices.reduce(0, +), accuracy: 1e-9)
        let original = try XCTUnwrap(saved[key])
        for _ in 0..<2 {
            try await sync(Array(rows.suffix(60)), covered: true)
            XCTAssertEqual(saved.values.map(\.uuid), [original.uuid])
            XCTAssertEqual(totals.estimatedKcal, prices.reduce(0, +), accuracy: 1e-9)
            XCTAssertEqual(totals.coveredKcal, 0)
            XCTAssertEqual(totals.writtenMinutes, 0)
            XCTAssertEqual(totals.writtenKcal, 0)
        }
        try await sync(rows)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(try XCTUnwrap(saved[key]).quantity.doubleValue(for: .kilocalorie()), prices.reduce(0, +), accuracy: 1e-9)
        try await sync(rows)
        XCTAssertEqual(totals.writtenMinutes, 0)
    }

    @MainActor
    func testMixedBatchKeepsOriginalMinuteThroughStrapSwitchFailedCleanupAndRelaunch() async throws {
        let first = StrapProtocolAdapter.storeDeviceId(for: .whoop5)
        let second = StrapProtocolAdapter.storeDeviceId(for: .whoop4)
        let store = try await WhoopStore.inMemory()
        let health = TestHealthStore(allow: .activeEnergyBurned) { _ in }
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: false, active: true, at: 0)
        try setup.save(in: creditDirectory)

        var day = EnergyExport.Day(range: 0..<180, readings: [HRSample(ts: 60, bpm: 80)])
        func sync(_ id: String) async -> HealthKitWriter {
            let writer = HealthKitWriter(deviceId: id, healthStore: health, energyDirectory: creditDirectory) { _, _, _, _ in
                .init(owned: health.savedQuantities)
            }
            _ = await writer.writeEnergy(store: store) { _ in [day] }
            return writer
        }
        _ = await sync(first)
        let original = try XCTUnwrap(health.savedQuantities.first)
        day.readings = [0, 60, 120].map { HRSample(ts: $0, bpm: 80) }
        _ = await sync(second)
        XCTAssertEqual(health.savedQuantities.map(\.startDate.timeIntervalSince1970), [0])
        XCTAssertEqual(health.savedQuantities.first?.endDate.timeIntervalSince1970, 180)

        day.readings = []
        day.context.offWrist.insert(integersIn: 0..<180)
        health.nextDeleteError = HKError(.errorDatabaseInaccessible)
        let interrupted = await sync(second)
        XCTAssertTrue(interrupted.needsUnlockRetry)
        let replacement = try XCTUnwrap(health.savedQuantities.first { $0.startDate == original.startDate })
        XCTAssertEqual(replacement.endDate, original.endDate)
        XCTAssertEqual(replacement.quantity, original.quantity)
        XCTAssertEqual(Set(try XCTUnwrap(replacement.metadata).keys), [HKMetadataKeySyncIdentifier, HKMetadataKeySyncVersion])
        for _ in 0..<2 {
            let reopened = await sync(second)
            XCTAssertNil(reopened.syncWarning)
            XCTAssertEqual(health.savedQuantities.map(\.uuid), [replacement.uuid])
        }
        _ = await sync(first)
        XCTAssertTrue(health.savedQuantities.isEmpty)
    }

    @MainActor
    func testOffWristCannotClaimLegacyMinutesButLegacyWorkoutCoverageStillApplies() async throws {
        let health = TestHealthStore(allow: .activeEnergyBurned) { _ in }
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: false, active: true, at: 0)
        let device = StrapProtocolAdapter.storeDeviceId(for: .whoop4)
        var workouts: [Range<Date>] = []
        var day = EnergyExport.Day(range: 0..<660, readings: (0..<5).map { HRSample(ts: $0 * 60, bpm: 80) })
        func sync(_ source: String?) async throws {
            _ = try await EnergyExport.sync(day, setup: setup, allowed: setup.exportTypes,
                deviceId: source, creditDirectory: creditDirectory,
                existing: { lo, hi, _ in
                    .init(owned: health.savedQuantities.filter { $0.startDate < hi && $0.endDate > lo },
                          ownedWorkouts: workouts)
                }, save: { try await health.save($0) }, remove: { try await health.delete($0) })
        }

        // A page without attribution, plus two older samples with no local breakdown.
        try await sync(nil)
        let singles = [300, 600].map { HRSample(ts: $0, bpm: 80) }
        let minutes = try XCTUnwrap(setup.profile).minutes(singles, restingHR: nil, before: 660)
        try await health.save(EnergyExport(minutes, allowed: setup.exportTypes, existing: .init()).samples)
        let original = health.savedQuantities.map(\.uuid)
        XCTAssertEqual(original.count, 3)
        day.readings = [HRSample(ts: 0, bpm: 80), singles[0]]
        try await sync(device)
        day.readings = []
        day.context.offWrist.insert(integersIn: day.range)
        try await sync(device)
        try await sync(device)
        XCTAssertEqual(health.savedQuantities.map(\.uuid), original)
        XCTAssertEqual(health.deletionRequests, 0)

        workouts = [125, 305].map { Date(timeIntervalSince1970: $0)..<Date(timeIntervalSince1970: $0 + 10) }
        try await sync(device)
        let split = health.savedQuantities.map(\.uuid)
        try await sync(device)
        XCTAssertEqual(health.savedQuantities.map(\.uuid), split)
        let remaining = health.savedQuantities.sorted { $0.startDate < $1.startDate }
        XCTAssertEqual(remaining.map(\.startDate.timeIntervalSince1970), [0, 180, 600])
        XCTAssertEqual(remaining.map(\.endDate.timeIntervalSince1970), [120, 300, 660])
        XCTAssertEqual(remaining.last?.uuid, original.last)
    }

    @MainActor
    func testMinuteMigrationRetriesCleanupAndLateSleepSplitsTheBatchWithoutFreshPulse() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: false, active: true, at: 0)
        let health = TestHealthStore(allow: .activeEnergyBurned) { _ in }
        let legacy = stride(from: 0, to: 300, by: 60).map { start in
            HKQuantitySample(
                type: EnergyExport.active, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 1),
                start: Date(timeIntervalSince1970: Double(start)), end: Date(timeIntervalSince1970: Double(start + 60)),
                metadata: [HKMetadataKeySyncIdentifier: "wbs:energy:\(EnergyExport.active.identifier):\(start)",
                           HKMetadataKeySyncVersion: 3]
            )
        }
        try await health.save(legacy)
        let rows = (0..<300).map { HRSample(ts: $0, bpm: 80 + $0 / 60) }
        let prices = try XCTUnwrap(setup.profile).minutes(rows, restingHR: 73, before: 300).map(\.activeKcal)
        var day = EnergyExport.Day(range: 0..<300, readings: rows, restingHR: 73)
        func sync() async throws {
            _ = try await EnergyExport.sync(
                day, setup: setup, allowed: setup.exportTypes, deviceId: StrapProtocolAdapter.storeDeviceId(for: .whoop5),
                creditDirectory: creditDirectory,
                existing: { start, end, _ in
                    .init(owned: health.savedQuantities.filter { $0.startDate < end && $0.endDate > start })
                }, save: { try await health.save($0) }, remove: { try await health.delete($0) }
            )
        }
        health.nextDeleteError = HKError(.errorDatabaseInaccessible)
        do {
            try await sync()
            XCTFail("The incomplete migration must be retried")
        } catch let error as HKError {
            XCTAssertEqual(error.code, .errorDatabaseInaccessible)
        }
        // The next sync may see only one minute of the just-saved five-minute batch.
        day.readings = [rows[120]]
        try await sync()
        XCTAssertEqual(health.savedQuantities.count, 1)
        XCTAssertEqual(health.savedVersions, [3, 3, 3, 3, 3, 4])
        day.readings = []
        day.context.asleep.insert(129)
        try await sync()
        try await sync()
        let parts = health.savedQuantities.sorted { $0.startDate < $1.startDate }
        XCTAssertEqual(parts.map(\.startDate.timeIntervalSince1970), [0, 180])
        XCTAssertEqual(parts.map(\.endDate.timeIntervalSince1970), [120, 300])
        XCTAssertEqual(try XCTUnwrap(parts.first).quantity.doubleValue(for: .kilocalorie()), prices[0] + prices[1], accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(parts.last).quantity.doubleValue(for: .kilocalorie()), prices[3] + prices[4], accuracy: 1e-8)
        XCTAssertEqual(health.savedVersions.count, 8)
        day.context.asleep = []
        day.context.offWrist.insert(integersIn: 210..<300)
        try await sync()
        try await sync()
        let last = try XCTUnwrap(health.savedQuantities.max { $0.startDate < $1.startDate })
        XCTAssertEqual(last.endDate.timeIntervalSince1970, 240)
        XCTAssertEqual(last.quantity.doubleValue(for: .kilocalorie()), prices[3], accuracy: 1e-8)
        XCTAssertEqual(health.savedVersions.count, 9)
    }

    @MainActor
    func testLiveEnergyUsesStoredWearAndSleepAndOnlyExplicitWorkoutTiming() async throws {
        let store = try await WhoopStore.inMemory()
        let device = StrapProtocolAdapter.storeDeviceId(for: .whoop5)
        let computed = StrapProtocolAdapter.computedDeviceId(for: .whoop5)
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let start = Int(midnight.timeIntervalSince1970) + 12 * 3600
        let pulse = (0..<420).map { HRSample(ts: start + $0, bpm: 150) }
        let steps = (-1..<420).map { StepSample(ts: start + $0, counter: 0, activityClass: 0) }
        let gravity = (0..<60).map { GravitySample(ts: start + $0, x: 0, y: 0, z: 1, dynAccel: 0.1) }
        try await store.insert(Streams(hr: pulse, gravity: gravity, steps: steps), deviceId: device)
        try await store.recordEvent(deviceId: device, ts: start + 240, kind: "WRIST_OFF(10)", payloadJSON: "{}")
        try await store.recordEvent(deviceId: device, ts: start + 300, kind: "WRIST_ON(11)", payloadJSON: "{}")
        let daily = DailyMetric(day: HealthKitWriter.dayString(midnight), totalSleepMin: 420,
                                efficiency: nil, deepMin: nil, remMin: nil, lightMin: nil, disturbances: nil,
                                restingHr: 73, avgHrv: nil, recovery: nil, strain: nil, exerciseCount: nil)
        try await store.upsertDailyMetrics([daily], deviceId: computed)
        let stages = """
        [{"start":\(start + 179),"end":\(start + 180),"stage":"deep"},
         {"start":\(start + 180),"end":\(start + 240),"stage":"wake"}]
        """
        try await store.upsertSleepSessions([
            CachedSleepSession(startTs: start + 120, endTs: start + 240, efficiency: nil,
                               restingHr: nil, avgHrv: nil, stagesJSON: stages),
            CachedSleepSession(startTs: start + 300, endTs: start + 360, efficiency: nil,
                               restingHr: nil, avgHrv: nil, stagesJSON: nil)
        ], deviceId: computed)
        func workout(_ source: String, _ from: Int, _ to: Int) -> WorkoutRow {
            WorkoutRow(startTs: start + from, endTs: start + to, sport: "Workout", source: source, durationS: nil,
                       energyKcal: nil, avgHr: nil, maxHr: nil, strain: nil, distanceM: nil, zonesJSON: nil,
                       notes: nil, steps: nil)
        }
        try await store.upsertWorkouts([workout(device, 0, 60), workout("manual", 60, 180),
                                        workout("apple", 180, 240)], deviceId: computed)
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: false, active: true, at: start)
        let days = try await HealthKitWriter.liveEnergyDays(store: store, deviceId: device, computedDeviceId: computed,
                                                            before: start + 420, setup: setup)
        var history = EnergyExport.History()
        let end = Date(timeIntervalSince1970: Double(start + 420))
        history.recordWorkout(end.addingTimeInterval(-60)..<end, fromThisApp: false, activeKcal: nil)
        var saved: [HKQuantitySample] = []
        var totals = EnergyExport.ActiveTotals()
        _ = try await EnergyExport.sync(
            try XCTUnwrap(days.first), setup: setup, allowed: setup.exportTypes, creditDirectory: creditDirectory,
            reportActivity: { totals = $0 }, existing: { _, _, _ in history }, save: { saved += $0 },
            remove: { _ in XCTFail("No prior estimates") }
        )
        XCTAssertEqual(saved.map { Int($0.startDate.timeIntervalSince1970) - start }, [0, 60, 180, 360])
        XCTAssertEqual(totals.workoutMinutes, 1)
        XCTAssertEqual(totals.passiveMinutes, 3)
        let bmr = try XCTUnwrap(setup.profile).restingKcalPerMinute
        XCTAssertEqual(try XCTUnwrap(saved.first).quantity.doubleValue(for: .kilocalorie()), 0.44 + 0.14 * bmr, accuracy: 1e-8)
        XCTAssertGreaterThan(try XCTUnwrap(saved.dropFirst().first).quantity.doubleValue(for: .kilocalorie()), 10)
        XCTAssertEqual(try XCTUnwrap(saved.last).quantity.doubleValue(for: .kilocalorie()), 0.44 + 0.067 * bmr, accuracy: 1e-8)
    }

    func testStepsAndPulseContributeOnceAndOwnLegacyWorkoutStillWins() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: false, active: true, at: 60)
        var counter = 0
        let steps = (59..<240).map { second -> StepSample in
            let walking = second % 60 < 15
            if walking { counter += 1 }
            return StepSample(ts: second, counter: counter, activityClass: walking ? 1 : 0)
        }
        let pulse = (60..<240).map { HRSample(ts: $0, bpm: $0 < 120 ? 150 : 70) }
        let profile = try XCTUnwrap(setup.profile)
        let effort = try XCTUnwrap(profile.minutes(pulse, restingHR: 60, before: 240).first)
        let workout = Date(timeIntervalSince1970: 180)..<Date(timeIntervalSince1970: 240)
        var saved: [HKQuantitySample] = []
        var totals = EnergyExport.ActiveTotals()
        func sync(_ readings: [HRSample]) async throws {
            _ = try await EnergyExport.sync(
                .init(range: 60..<240, readings: readings, restingHR: 60, steps: steps),
                setup: setup, allowed: [EnergyExport.active], creditDirectory: creditDirectory,
                reportActivity: { totals = $0 },
                existing: { _, _, _ in .init(owned: saved, ownedWorkouts: [workout]) },
                save: { saved += $0 }, remove: { _ in XCTFail("The prior effort is still valid") }
            )
        }
        try await sync(pulse)
        XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [60, 120])
        XCTAssertEqual(try XCTUnwrap(saved.first).quantity.doubleValue(for: .kilocalorie()),
                       effort.activeKcal + profile.stepKcal(15), accuracy: 1e-8)
        XCTAssertEqual(totals.workoutMinutes, 0)
        XCTAssertEqual(totals.passiveMinutes, 3)
        XCTAssertGreaterThan(totals.coveredKcal, 0)
        XCTAssertEqual(totals.estimatedKcal - totals.coveredKcal, totals.writtenKcal, accuracy: 1e-8)
        XCTAssertEqual(totals.writtenMinutes, 2)
        try await sync([])
        try await sync(pulse)
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(totals.writtenKcal, 0)
        XCTAssertEqual(totals.writtenMinutes, 0)
    }

    func testUpgradeUsesAllAuthorizedStepsButDoesNotOptIntoPulse() async throws {
        let old = """
        {"enabled":false,"pounds":"175","feet":"5","inches":"9","age":"33","sex":"male",
         "choices":{"resting":false,"walkingStart":60}}
        """
        let prior = try JSONDecoder().decode(EnergySetup.self, from: Data(old.utf8))
        try prior.save(in: creditDirectory)
        let setup = try XCTUnwrap(EnergySetup.load(in: creditDirectory))
        XCTAssertNil(setup.pulseStart)
        var counter = 0
        let steps = (59..<240).map { second -> StepSample in
            let moving = (60..<100).contains(second) || second % 60 < 15
            if moving { counter += 1 }
            return StepSample(ts: second, counter: counter, activityClass: moving ? 1 : 0)
        }
        var saved: [HKQuantitySample] = []
        for _ in 0..<2 {
            let pulse = (60..<240).map { HRSample(ts: $0, bpm: 150) }
            _ = try await EnergyExport.sync(.init(range: 60..<240, readings: pulse, restingHR: 60, steps: steps),
                                            setup: setup, allowed: [EnergyExport.active], creditDirectory: creditDirectory,
                                            existing: { _, _, _ in .init(owned: saved) }, save: { saved += $0 },
                                            remove: { _ in XCTFail("Existing walks must stay intact") })
        }
        XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [60, 120])
        XCTAssertEqual(saved.last?.endDate.timeIntervalSince1970, 240)
        let profile = try XCTUnwrap(setup.profile)
        XCTAssertEqual(saved.reduce(0) { $0 + $1.quantity.doubleValue(for: .kilocalorie()) },
                       profile.stepKcal(70) + 3 * 0.067 * profile.restingKcalPerMinute, accuracy: 1e-8)
    }

    func testLateStepsUpdatePulseOnceAndGapsInEitherStreamAreNotCorrections() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: false, active: true, at: 60)
        let readings = (60..<180).map { HRSample(ts: $0, bpm: 150) }
        let steps = (59..<180).map {
            StepSample(ts: $0, counter: min($0, 119), activityClass: $0 < 120 ? 1 : 0)
        }
        var saved: [HKQuantitySample] = []
        func sync(_ pulse: [HRSample], _ rows: [StepSample]) async throws {
            _ = try await EnergyExport.sync(
                .init(range: 60..<180, readings: pulse, restingHR: 60, steps: rows),
                setup: setup, allowed: setup.exportTypes, creditDirectory: creditDirectory,
                existing: { _, _, _ in .init(owned: saved) }, save: { saved += $0 },
                remove: { _ in XCTFail("Missing inputs must not remove an estimate") }
            )
        }
        try await sync(readings, [])
        XCTAssertEqual(saved.count, 2)
        try await sync(readings, steps)
        XCTAssertEqual(saved.count, 3)
        let updated = try XCTUnwrap(saved.last)
        XCTAssertEqual(updated.metadata?[HKMetadataKeySyncIdentifier] as? String,
                       saved.first?.metadata?[HKMetadataKeySyncIdentifier] as? String)
        XCTAssertEqual(updated.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
        try await sync(readings, [])
        try await sync([], steps)
        try await sync(readings, steps)
        XCTAssertEqual(saved.count, 3)
    }

    func testPreviewOnlyStaysPrivateAndReenablingActiveNeverBackfillsAGap() throws {
        let old = """
        {"enabled":false,"pounds":"175","feet":"5","inches":"9","age":"33","sex":"male",
         "choices":{"resting":false,"estimateSteps":true,"active":"off"}}
        """
        var draft = try JSONDecoder().decode(EnergySetup.self, from: Data(old.utf8))
        XCTAssertFalse(draft.estimatesActive)
        XCTAssertTrue(draft.exportTypes.isEmpty)
        XCTAssertNil(draft.permissionNotice(allowed: []))
        draft.choose(resting: false, active: true, at: 75)
        var saved = try JSONDecoder().decode(EnergySetup.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(saved.exportTypes, [EnergyExport.active])
        XCTAssertEqual(saved.pulseStart, 120)
        XCTAssertEqual(saved.walkingStart, 120)
        XCTAssertNil(saved.permissionNotice(allowed: [EnergyExport.active]))
        saved.choose(resting: true, active: true, at: 183)
        XCTAssertEqual(saved.pulseStart, 120)
        XCTAssertEqual(saved.healthPulseStart, 120)
        XCTAssertEqual(saved.walkingStart, 120)
        saved.choose(resting: true, active: false, at: 240)
        XCTAssertNil(saved.pulseStart)
        XCTAssertNil(saved.healthPulseStart)
        XCTAssertNil(saved.walkingStart)
        XCTAssertEqual(saved.exportTypes, [EnergyExport.resting])
        XCTAssertNil(saved.permissionNotice(allowed: [EnergyExport.resting]))
        saved.choose(resting: true, active: true, at: 361)
        XCTAssertEqual(saved.pulseStart, 420)
        XCTAssertEqual(saved.healthPulseStart, 420)
        XCTAssertEqual(saved.walkingStart, 420)
    }

    func testTurningOffSleepLeavesAnOrdinaryRestingProfileAcrossLaunches() throws {
        var draft = EnergySetup()
        draft.choose(resting: true, active: false, sleep: true, at: 75)
        var edited = try JSONDecoder().decode(EnergySetup.self, from: JSONEncoder().encode(draft))
        edited.choose(resting: true, active: false, sleep: true, at: 182)
        XCTAssertEqual(edited.sleepStart, 120)
        edited.choose(resting: true, active: false, sleep: false, at: 240)
        let restored = try JSONDecoder().decode(EnergySetup.self, from: JSONEncoder().encode(edited))
        XCTAssertNil(restored.sleepStart, "Resting Energy alone must not imply permission to read sleep")
        XCTAssertEqual(restored.exportTypes, [EnergyExport.resting])
        edited.choose(resting: true, active: false, sleep: true, at: 301)
        XCTAssertEqual(edited.sleepStart, 360)
        edited.choose(resting: false, active: true, sleep: true, at: 420)
        XCTAssertNil(edited.sleepStart)
    }

    func testOriginalCombinedProfileKeepsRestAndPulseButDoesNotBackfillSteps() throws {
        let old = Data(#"{"enabled":true,"pounds":"175","feet":"5","inches":"9","age":"33","sex":"male"}"#.utf8)
        var setup = try JSONDecoder().decode(EnergySetup.self, from: old)
        XCTAssertTrue(setup.estimatesActive)
        XCTAssertEqual(setup.restingChoice, .strap)
        XCTAssertNil(setup.sleepStart)
        XCTAssertNil(setup.walkingStart)
        setup.choose(resting: setup.estimatesResting, active: setup.estimatesActive, at: 75)
        let saved = try JSONDecoder().decode(EnergySetup.self, from: JSONEncoder().encode(setup))
        XCTAssertEqual(saved.exportTypes, [EnergyExport.resting, EnergyExport.active])
        XCTAssertEqual(saved.pulseStart, 0)
        XCTAssertEqual(saved.walkingStart, 120)
    }

    func testExistingStrapOnlyProfileDoesNotOptIntoSleepOnUpgrade() throws {
        let old = """
        {"enabled":false,"pounds":"175","feet":"5","inches":"9","age":"33","sex":"male",
         "choices":{"resting":true,"pulseStart":60,"walkingStart":180}}
        """
        var setup = try JSONDecoder().decode(EnergySetup.self, from: Data(old.utf8))
        XCTAssertTrue(setup.estimatesResting)
        XCTAssertEqual(setup.restingChoice, .strap)
        XCTAssertNil(setup.sleepStart)
        XCTAssertNil(setup.healthPulseStart)
        setup.choose(resting: true, active: true, sleep: true, at: 246)
        XCTAssertEqual(setup.sleepStart, 300)
        XCTAssertEqual(setup.healthPulseStart, 300)
        XCTAssertEqual(setup.pulseStart, 60)
        XCTAssertEqual(setup.walkingStart, 180)
    }

    func testAllDayRespectsConsentAndTheClockWithoutInventingActivity() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: .strapAndSleep, active: true, at: 0)
        setup.choose(resting: .allDay, active: true, at: 75)
        setup = try JSONDecoder().decode(EnergySetup.self, from: JSONEncoder().encode(setup))
        XCTAssertEqual(setup.restingChoice, .allDay)
        XCTAssertNil(setup.sleepStart)
        setup.choose(resting: setup.restingChoice, active: true, at: 193)
        let pulse = (Array(0..<60) + Array(130..<145)).map { HRSample(ts: $0, bpm: 70) }
        var day = EnergyExport.Day(range: 0..<360, readings: pulse)
        day.context.offWrist.insert(integersIn: 180..<240)
        var saved: [HKQuantitySample] = []
        _ = try await EnergyExport.sync(
            day, setup: setup, allowed: setup.exportTypes, now: Date(timeIntervalSince1970: 299),
            creditDirectory: creditDirectory, readSleep: { _ in XCTFail("All day does not read Sleep"); return [] },
            existing: { start, end, types in
                XCTAssertEqual(types.count, 1)
                XCTAssertEqual(start.timeIntervalSince1970, types.contains(EnergyExport.resting) ? 120 : 0)
                XCTAssertEqual(end.timeIntervalSince1970, 240, "Activity also rechecks the off-wrist minute")
                return .init()
            }, save: { saved += $0 }, remove: { _ in XCTFail("No previous estimates") }
        )
        let rest = saved.filter { $0.quantityType == EnergyExport.resting }
        XCTAssertEqual(rest.map(\.startDate.timeIntervalSince1970), [120, 180])
        let rate = try XCTUnwrap(setup.profile).restingKcalPerMinute
        for sample in rest {
            XCTAssertEqual(sample.quantity.doubleValue(for: .kilocalorie()), rate, accuracy: 1e-8)
        }
        XCTAssertEqual(saved.filter { $0.quantityType == EnergyExport.active }.map(\.startDate.timeIntervalSince1970), [0, 120])

        setup.choose(resting: .off, active: false, at: 240)
        setup.choose(resting: .allDay, active: false, at: 310)
        _ = try await EnergyExport.sync(
            day, setup: setup, allowed: setup.exportTypes, creditDirectory: creditDirectory,
            existing: { _, _, _ in XCTFail("The entire window predates the new consent"); return .init() },
            save: { _ in XCTFail("No backfill") }, remove: { _ in XCTFail("Keep earlier estimates") }
        )
    }

    func testAllDayUsesElapsedMinutesAcrossBothClockChangesWithoutPulse() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: .allDay, active: false, at: 0)
        for (month, day, hours) in [(3, 10, 23), (5, 1, 24), (11, 3, 25)] {
            let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: month, day: day)))
            let span = try XCTUnwrap(calendar.dateInterval(of: .day, for: date))
            let range = Int(span.start.timeIntervalSince1970)..<Int(span.end.timeIntervalSince1970)
            var saved: [HKQuantitySample] = []
            _ = try await EnergyExport.sync(
                .init(range: range), setup: setup, allowed: setup.exportTypes, now: span.end,
                creditDirectory: creditDirectory, existing: { _, _, _ in .init() },
                save: { saved += $0 }, remove: { _ in XCTFail("No prior samples") }
            )
            XCTAssertEqual(saved.count, hours * 60)
            XCTAssertEqual(saved.first?.startDate, span.start)
            XCTAssertEqual(saved.last?.endDate, span.end)
            let kcal = saved.reduce(0.0) { $0 + $1.quantity.doubleValue(for: .kilocalorie()) }
            XCTAssertEqual(kcal, 1729.1616475 * Double(hours) / 24, accuracy: 1e-6)
        }
    }

    func testRestingSyncDoesNotReopenEarlierActiveMinutesAfterReenabling() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: true, at: 0)
        let readings = (0..<240).map { HRSample(ts: $0, bpm: 150) }
        let early = try XCTUnwrap(setup.profile).minutes(readings, restingHR: 60, before: 60)
        let prior = EnergyExport(early, allowed: [EnergyExport.active], existing: .init()).samples
        let workout = Date(timeIntervalSince1970: 0)..<Date(timeIntervalSince1970: 60)
        setup.choose(resting: true, active: false, at: 60)
        setup.choose(resting: true, active: true, at: 135)
        var saved: [HKQuantitySample] = []
        _ = try await EnergyExport.sync(
            .init(range: 0..<240, readings: readings, restingHR: 60),
            setup: setup, allowed: [EnergyExport.active, EnergyExport.resting], creditDirectory: creditDirectory,
            existing: { _, _, _ in .init(owned: prior, ownedWorkouts: [workout]) }, save: { saved += $0 },
            remove: { _ in XCTFail("Resting Energy does not authorize editing older Active Energy") }
        )
        XCTAssertEqual(saved.filter { $0.quantityType == EnergyExport.resting }.count, 4)
        XCTAssertEqual(saved.filter { $0.quantityType == EnergyExport.active }.map(\.startDate.timeIntervalSince1970), [180])
    }

    @MainActor
    func testLateExternalWorkoutAndEnergyPreserveSavedActivityAndConsent() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        let health = TestHealthStore(allow: .activeEnergyBurned) { _ in }
        let workout = Date(timeIntervalSince1970: 245)..<Date(timeIntervalSince1970: 260)
        let watch = HKQuantitySample(type: EnergyExport.active, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 1),
                                     start: Date(timeIntervalSince1970: 425), end: Date(timeIntervalSince1970: 440))
        var late = false
        var queries: [Range<Int>] = []
        var removed: [UUID] = []
        func sync(_ starts: [Int], before end: Int) async throws {
            let rows = starts.map { HRSample(ts: $0, bpm: 80) }
            _ = try await EnergyExport.sync(
                .init(range: 0..<end, readings: rows), setup: setup, allowed: setup.exportTypes,
                creditDirectory: creditDirectory, existing: { lo, hi, types in
                    XCTAssertEqual(types, [EnergyExport.active])
                    queries.append(Int(lo.timeIntervalSince1970)..<Int(hi.timeIntervalSince1970))
                    var history = EnergyExport.History(owned: health.savedQuantities.filter { $0.startDate < hi && $0.endDate > lo })
                    if late, (lo..<hi).overlaps(workout) {
                        history.recordWorkout(workout, fromThisApp: false, activeKcal: nil)
                    }
                    if starts.isEmpty, (lo..<hi).contains(watch.startDate) {
                        history.record(watch, fromThisApp: false)
                    }
                    return history
                }, save: { try await health.save($0) }, remove: { samples in
                    removed += samples.map(\.uuid)
                    try await health.delete(samples)
                }
            )
        }
        setup.choose(resting: false, active: true, at: 0)
        try await sync([60], before: 120)
        setup.choose(resting: false, active: false, at: 120)
        setup.choose(resting: false, active: true, at: 135)
        try await sync([240, 420, 600], before: 660)
        let original = health.savedQuantities
        late = true
        queries.removeAll()
        try await sync([420], before: 480)
        XCTAssertEqual(health.savedQuantities.map(\.startDate.timeIntervalSince1970), [60, 240, 420, 600])
        try await sync([], before: 480)
        try await sync([], before: 480)
        XCTAssertEqual(health.savedQuantities.map(\.uuid), original.map(\.uuid))
        XCTAssertTrue(queries.allSatisfy { $0.lowerBound >= 180 && $0.upperBound <= 480 })
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(health.savedStarts, [60, 240, 420, 600])
    }

    func testCounterJumpAcrossAnOptOutCannotBackfillPrivateSteps() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: false, active: true, at: 0)
        setup.choose(resting: false, active: false, at: 60)
        setup.choose(resting: false, active: true, at: 135)
        let rows = [StepSample(ts: 59, counter: 0, activityClass: 1)] + (180..<240).map {
            StepSample(ts: $0, counter: $0 < 210 ? 50 : 52, activityClass: 1)
        }
        var saved: [HKQuantitySample] = []
        _ = try await EnergyExport.sync(.init(range: 0..<240, steps: rows), setup: setup, allowed: setup.exportTypes,
                                        creditDirectory: creditDirectory, existing: { _, _, _ in .init() },
                                        save: { saved += $0 }, remove: { _ in XCTFail("No prior estimates") })
        let profile = try XCTUnwrap(setup.profile)
        XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [180])
        XCTAssertEqual(try XCTUnwrap(saved.first).quantity.doubleValue(for: .kilocalorie()),
                       profile.stepKcal(2) + 0.067 * profile.restingKcalPerMinute, accuracy: 1e-8)
    }

    func testAnEmptyStepPreviewDoesNotBlockActiveEnergy() async throws {
        var draft = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        draft.age = "33"
        let profile = try XCTUnwrap(draft.profile)
        let empty = EnergyExport.preview(.init(range: 60..<120), profile: profile)
        XCTAssertFalse(empty.hasReadings)
        XCTAssertEqual(empty.activeKcal, 0)
        draft.choose(resting: false, active: true, at: 120)
        XCTAssertEqual(draft.exportTypes, [EnergyExport.active])
        XCTAssertNotNil(draft.permissionNotice(allowed: [EnergyExport.resting]))
    }

    func testPreviewDistinguishesFilteredStepsFromMissingReadings() async throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 33, sex: "male", weightKg: 80, heightCm: 175))
        let samples = (59..<120).map { StepSample(ts: $0, counter: $0, activityClass: 1) }
        var day = EnergyExport.Day(range: 60..<120, steps: samples)
        day.context.asleep.insert(integersIn: 60..<120)
        let filtered = EnergyExport.preview(day, profile: profile)
        XCTAssertTrue(filtered.hasReadings)
        XCTAssertEqual(filtered.steps, 0)
        XCTAssertEqual(filtered.activeKcal, 0)
    }

    func testStepSyncWritesOnlyFutureActiveEnergyWithoutAPulseOrWorkout() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        let steps = (59..<210).map { StepSample(ts: $0, counter: $0 * 2, activityClass: 1) }
        var saved: [HKQuantitySample] = []
        var queries = 0
        func sync(_ allowed: Set<HKQuantityType>) async throws {
            _ = try await EnergyExport.sync(
                .init(range: 60..<240, steps: steps), setup: setup, allowed: allowed, creditDirectory: creditDirectory,
                existing: { start, end, types in
                    queries += 1
                    XCTAssertEqual(start.timeIntervalSince1970, 120)
                    XCTAssertEqual(end.timeIntervalSince1970, 180)
                    XCTAssertEqual(types, [EnergyExport.active])
                    return .init(owned: saved)
                }, save: { saved += $0 }, remove: { _ in XCTFail("Nothing should be removed") }
            )
        }
        let both: Set = [EnergyExport.active, EnergyExport.resting]
        setup.choose(resting: false, active: false, at: 60)
        try await sync(both)
        setup.choose(resting: false, active: true, at: 75)
        try await sync([EnergyExport.resting])
        XCTAssertEqual(queries, 0)
        try await sync(both)
        try await sync(both)
        XCTAssertEqual(saved.map(\.quantityType), [EnergyExport.active])
        let sample = try XCTUnwrap(saved.first)
        XCTAssertEqual(sample.startDate.timeIntervalSince1970, 120)
        XCTAssertEqual(sample.endDate.timeIntervalSince1970, 180)
        let profile = try XCTUnwrap(setup.profile)
        XCTAssertEqual(sample.quantity.doubleValue(for: .kilocalorie()),
                       profile.stepKcal(120) + 0.067 * profile.restingKcalPerMinute, accuracy: 1e-8)
        setup.choose(resting: false, active: false, at: 240)
        try await sync(both)
        XCTAssertEqual(queries, 2)
    }

    @MainActor
    func testOneActiveOptInCombinesLiveStepsAndPulseFromTheNextFullMinute() async throws {
        let store = try await WhoopStore.inMemory()
        let device = StrapProtocolAdapter.storeDeviceId(for: .whoop5)
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let start = Int(midnight.timeIntervalSince1970) + 3600
        let readings = (0..<240).map { HRSample(ts: start + $0, bpm: (60..<120).contains($0) ? 65 : 150) }
        let steps = (-1..<180).map {
            StepSample(ts: start + $0, counter: min($0 + 1, 120), activityClass: $0 < 120 ? 1 : 0)
        }
        _ = try await store.insert(Streams(hr: readings, steps: steps), deviceId: device)
        let daily = DailyMetric(day: HealthKitWriter.dayString(midnight), totalSleepMin: 420,
                                efficiency: nil, deepMin: nil, remMin: nil, lightMin: nil, disturbances: nil,
                                restingHr: 60, avgHrv: nil, recovery: nil, strain: nil, exerciseCount: nil)
        try await store.upsertDailyMetrics([daily], deviceId: "computed")
        var draft = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        draft.age = "33"
        draft.choose(resting: false, active: true, at: start + 15)
        let saved = try JSONDecoder().decode(EnergySetup.self, from: JSONEncoder().encode(draft))
        let live = try await HealthKitWriter.liveEnergyDays(store: store, deviceId: device,
                                                            computedDeviceId: "computed", before: start + 244, setup: saved)
        let day = EnergyExport.Day(range: start..<(start + 244), readings: readings, restingHR: 60, steps: steps)
        var samples: [HKQuantitySample] = []
        for input in live + [day] {
            _ = try await EnergyExport.sync(input, setup: saved, allowed: [EnergyExport.active, EnergyExport.resting],
                                            creditDirectory: creditDirectory, existing: { _, _, types in
                                                XCTAssertEqual(types, [EnergyExport.active])
                                                return .init(owned: samples)
                                            }, save: { samples += $0 }, remove: { _ in XCTFail("Unexpected deletion") })
            XCTAssertEqual(samples.map { Int($0.startDate.timeIntervalSince1970) - start }, [60, 120, 180])
            XCTAssertTrue(samples.allSatisfy { $0.quantityType == EnergyExport.active })
        }
        XCTAssertEqual(live.count, 1)
    }

    func testSavingAnOldPulseProfileAddsFutureStepsWithoutBackfillingAPrivatePreview() async throws {
        let old = """
        {"enabled":false,"pounds":"175","feet":"5","inches":"9","age":"33","sex":"male",
         "choices":{"resting":false,"estimateSteps":true,"active":"pulse","activeStart":60}}
        """
        var setup = try JSONDecoder().decode(EnergySetup.self, from: Data(old.utf8))
        let readings = (0..<240).map { HRSample(ts: $0, bpm: $0 < 60 || (120..<180).contains($0) ? 150 : 65) }
        let steps = (59..<240).map { StepSample(ts: $0, counter: $0, activityClass: 1) }
        var saved: [HKQuantitySample] = []
        func sync() async throws {
            _ = try await EnergyExport.sync(
                .init(range: 0..<240, readings: readings, restingHR: 60, steps: steps),
                setup: setup, allowed: [EnergyExport.resting, EnergyExport.active], creditDirectory: creditDirectory,
                existing: { _, _, _ in .init(owned: saved) }, save: { saved += $0 },
                remove: { _ in XCTFail("Earlier consent should be preserved") }
            )
        }
        try await sync()
        XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [60, 120, 180])
        let previous = try XCTUnwrap(saved.last).quantity.doubleValue(for: .kilocalorie())
        setup.choose(resting: setup.estimatesResting, active: setup.estimatesActive, at: 135)
        XCTAssertEqual(setup.pulseStart, 60)
        try await sync()
        XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [60, 120, 180, 180])
        XCTAssertEqual(try XCTUnwrap(saved.last).quantity.doubleValue(for: .kilocalorie()) - previous,
                       try XCTUnwrap(setup.profile).stepKcal(60), accuracy: 1e-8)
    }

    func testOldWalkingProfileCreditsIsolatedStepsWithoutBackfillingPulse() async throws {
        let old = """
        {"enabled":false,"pounds":"175","feet":"5","inches":"9","age":"33","sex":"male",
         "choices":{"resting":false,"estimateSteps":true,"active":"walking","activeStart":60}}
        """
        var setup = try JSONDecoder().decode(EnergySetup.self, from: Data(old.utf8))
        let steps = (59..<120).map { StepSample(ts: $0, counter: $0 < 75 ? 0 : 2, activityClass: 0) }
        let readings = (60..<240).map { HRSample(ts: $0, bpm: $0 < 120 ? 65 : 150) }
        var saved: [HKQuantitySample] = []
        func sync(_ day: EnergyExport.Day) async throws {
            _ = try await EnergyExport.sync(
                day, setup: setup, allowed: [EnergyExport.active, EnergyExport.resting], creditDirectory: creditDirectory,
                existing: { _, _, _ in .init(owned: saved) }, save: { saved += $0 },
                remove: { _ in XCTFail("Missing counters must not erase earlier steps") }
            )
        }
        try await sync(.init(range: 60..<240, readings: readings, restingHR: 60, steps: steps))
        XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [60])
        let profile = try XCTUnwrap(setup.profile)
        XCTAssertEqual(try XCTUnwrap(saved.first).quantity.doubleValue(for: .kilocalorie()),
                       profile.stepKcal(2) + 0.067 * profile.restingKcalPerMinute, accuracy: 1e-8)
        setup.choose(resting: true, active: setup.estimatesActive, at: 135)
        XCTAssertEqual(setup.walkingStart, 60)
        try await sync(.init(range: 60..<240, readings: readings, restingHR: 60))
        let active = saved.filter { $0.quantityType == EnergyExport.active }
        XCTAssertEqual(active.map(\.startDate.timeIntervalSince1970), [60, 180])
        XCTAssertEqual(saved.filter { $0.quantityType == EnergyExport.resting }.count, 3)
    }

    func testMeasuredZeroStepsReplaceOnlyTheStepContributionAndGapsKeepIt() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: true, at: 60)
        let readings = (60..<180).map { HRSample(ts: $0, bpm: 65) }
        let walking = (59..<180).map { StepSample(ts: $0, counter: $0, activityClass: 1) }
        var saved: [HKQuantitySample] = []
        var removed: [HKQuantitySample] = []
        func sync(_ rows: [StepSample], workouts: [Range<Date>] = []) async throws {
            _ = try await EnergyExport.sync(
                .init(range: 60..<180, readings: readings, restingHR: 60, steps: rows),
                setup: setup, allowed: [EnergyExport.resting, EnergyExport.active], creditDirectory: creditDirectory,
                existing: { _, _, _ in .init(owned: saved, ownedWorkouts: workouts) },
                save: { saved += $0 }, remove: { removed += $0 }
            )
        }
        try await sync(walking)
        let active = saved.filter { $0.quantityType == EnergyExport.active }
        XCTAssertEqual(active.count, 2)
        let first = try XCTUnwrap(active.first)
        let profile = try XCTUnwrap(setup.profile)
        let background = 0.067 * profile.restingKcalPerMinute + 0.0088 * 5
        XCTAssertEqual(first.quantity.doubleValue(for: .kilocalorie()), profile.stepKcal(60) + background, accuracy: 1e-8)
        try await sync([])
        XCTAssertTrue(removed.isEmpty, "An unavailable step history cannot invalidate an earlier walk")
        let corrected = (59..<180).filter { $0 != 140 }.map { StepSample(ts: $0, counter: 59, activityClass: 0) }
        try await sync(corrected)
        XCTAssertTrue(removed.isEmpty)
        let update = try XCTUnwrap(saved.last)
        XCTAssertEqual(update.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
        XCTAssertEqual(update.startDate, first.startDate)
        XCTAssertEqual(update.quantity.doubleValue(for: .kilocalorie()), background, accuracy: 1e-8)
        let last = try XCTUnwrap(active.last)
        try await sync([], workouts: [last.startDate..<last.endDate])
        XCTAssertEqual(removed.map(\.uuid), [last.uuid], "Legacy workout coverage is independent of steps")
        XCTAssertEqual(saved.count, 5)
    }

    func testSavingAPreviewKeepsMeasurementsLocalEvenWithHealthWritePermission() async throws {
        var draft = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        draft.age = "33"
        draft.choose(resting: false, active: false, at: 180)
        let missing = try await draft.writeMeasurements(from: EnergySetup(), allowed: { _ in true }) { _ in
            XCTFail("Preview cannot write height or weight")
        }
        XCTAssertTrue(missing.isEmpty)
    }

    func testPartialHealthPermissionWritesOnlyAllowedEditsAndReportsTheOtherField() async throws {
        var draft = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        draft.age = "33"
        draft.choose(resting: true, active: false, at: 180)
        var saved: [HKQuantitySample] = []
        let unavailable = try await draft.writeMeasurements(
            from: EnergySetup(), allowed: { $0 == HKQuantityType(.bodyMass) }, save: { saved += $0 }
        )
        XCTAssertEqual(saved.map(\.quantityType), [HKQuantityType(.bodyMass)])
        XCTAssertEqual(unavailable, ["Height"])
    }

    func testRefreshingFromHealthPreservesFieldsThatAreNotShared() throws {
        var saved = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        saved.age = "34"
        saved.enabled = true
        saved.useAvailableValues(from: EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 168)))
        XCTAssertEqual(saved.pounds, "168")
        let profile = try XCTUnwrap(saved.activeProfile)
        XCTAssertEqual(profile.user.heightCm, 175.26, accuracy: 1e-5)
        XCTAssertEqual(profile.user.age, 34)
        XCTAssertEqual(profile.user.sex, "male")
    }

    func testEnergyPlanKeepsRestAndEffortSeparateWithPerTypePermission() throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 80, heightCm: 180))
        let rows = (0..<120).map { HRSample(ts: $0, bpm: $0 < 60 ? 60 : 150) }
        let minutes = profile.minutes(rows, restingHR: 60, before: 120)
        let rest = HKQuantityType(.basalEnergyBurned)
        let active = HKQuantityType(.activeEnergyBurned)
        let samples = EnergyExport(minutes, allowed: [rest, active], existing: .init()).samples
        XCTAssertEqual(samples.map(\.quantityType), [rest, rest, active, active])
        XCTAssertEqual(samples.map(\.startDate.timeIntervalSince1970), [0, 60, 0, 60])
        XCTAssertEqual(samples.map(\.endDate.timeIntervalSince1970), [60, 120, 60, 120])
        let extra = try XCTUnwrap(samples.last)
        XCTAssertEqual(extra.quantity.doubleValue(for: .kilocalorie()), 0.44 + 0.067 * 1755 / 1440, accuracy: 1e-8)
        XCTAssertEqual(EnergyExport(minutes, allowed: [rest], existing: .init()).samples.count, 2)
        XCTAssertEqual(EnergyExport(minutes, allowed: [active], existing: .init()).samples.count, 2)
        XCTAssertTrue(EnergyExport(minutes, allowed: [], existing: .init()).samples.isEmpty)
    }

    func testRepeatedSyncDoesNotAddEnergyAndProfileCorrectionReplacesTheSameMinutes() throws {
        let rows = (0..<60).map { HRSample(ts: $0, bpm: 150) }
        let types: Set = [HKQuantityType(.basalEnergyBurned), HKQuantityType(.activeEnergyBurned)]
        func plan(weight: Double, after existing: [HKQuantitySample]) throws -> [HKQuantitySample] {
            let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: weight, heightCm: 180))
            return EnergyExport(profile.minutes(rows, restingHR: 60, before: 60),
                                allowed: types, existing: .init(owned: existing)).samples
        }
        let initial = try plan(weight: 80, after: [])
        XCTAssertTrue(try plan(weight: 80, after: initial).isEmpty)
        let corrected = try plan(weight: 85, after: initial)
        XCTAssertEqual(corrected.count, 2)
        let ids = initial.compactMap { $0.metadata?[HKMetadataKeySyncIdentifier] as? String }
        XCTAssertEqual(Set(ids).count, 2)
        XCTAssertEqual(corrected.compactMap { $0.metadata?[HKMetadataKeySyncIdentifier] as? String }, ids)
        for (old, new) in zip(initial, corrected) {
            let previous = try XCTUnwrap(old.metadata?[HKMetadataKeySyncVersion] as? Int)
            let next = try XCTUnwrap(new.metadata?[HKMetadataKeySyncVersion] as? Int)
            XCTAssertGreaterThan(next, previous)
            XCTAssertGreaterThan(new.quantity.doubleValue(for: .kilocalorie()), old.quantity.doubleValue(for: .kilocalorie()))
        }
        XCTAssertTrue(try plan(weight: 85, after: corrected).isEmpty)
    }

    func testLowerProfileRateCorrectsTheSamePartialStrapMinute() throws {
        let pulse = (0..<30).map { HRSample(ts: $0, bpm: 75) }
        func plan(weight: Double, owned: [HKQuantitySample]) throws -> [HKQuantitySample] {
            let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: weight, heightCm: 180))
            return EnergyExport(profile.minutes(pulse, restingHR: nil, before: 60),
                                allowed: [EnergyExport.resting], existing: .init(owned: owned)).samples
        }
        let original = try plan(weight: 80, owned: [])
        let corrected = try plan(weight: 75, owned: original)
        let saved = try XCTUnwrap(corrected.first)
        XCTAssertEqual(saved.quantity.doubleValue(for: .kilocalorie()), 1705.0 / 2880, accuracy: 1e-8)
        XCTAssertEqual(saved.metadata?[HKMetadataKeySyncIdentifier] as? String,
                       original.first?.metadata?[HKMetadataKeySyncIdentifier] as? String)
        XCTAssertTrue(try plan(weight: 75, owned: corrected).isEmpty)
    }

    func testLegacyWorkoutBlocksOnlyOverlappingActiveMinutes() throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 80, heightCm: 180))
        let rows = (0..<240).map { HRSample(ts: $0, bpm: 150) }
        let rest = HKQuantityType(.basalEnergyBurned)
        let active = HKQuantityType(.activeEnergyBurned)
        let workout = HKQuantitySample(type: active, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 15),
                                       start: Date(timeIntervalSince1970: 60), end: Date(timeIntervalSince1970: 130))
        let minutes = profile.minutes(rows, restingHR: 60, before: 240)
        let samples = EnergyExport(minutes, allowed: [rest, active], existing: .init(owned: [workout])).samples
        XCTAssertEqual(samples.filter { $0.quantityType == rest }.count, 4)
        XCTAssertEqual(samples.filter { $0.quantityType == active }.map(\.startDate.timeIntervalSince1970), [0, 180])
    }

    func testOwnWorkoutSupersedesOnlyOurOverlappingActiveMinutes() throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 80, heightCm: 180))
        let rows = (0..<240).map { HRSample(ts: $0, bpm: 150) }
        let minutes = profile.minutes(rows, restingHR: 60, before: 240)
        let types: Set = [EnergyExport.resting, EnergyExport.active]
        let first = EnergyExport(Array(minutes.prefix(2)), allowed: types, existing: .init()).samples
        let workout = Date(timeIntervalSince1970: 60)..<Date(timeIntervalSince1970: 180)
        var history = EnergyExport.History(owned: first)
        history.recordWorkout(workout, fromThisApp: true, activeKcal: nil)
        XCTAssertFalse(history.covers(workout))
        history.recordWorkout(workout, fromThisApp: true, activeKcal: 25)
        let change = EnergyExport(minutes, allowed: types, existing: history)
        let replaced = try XCTUnwrap(first.first {
            $0.quantityType == EnergyExport.active && workout.contains($0.startDate)
        })
        XCTAssertEqual(change.obsolete.map(\.uuid), [replaced.uuid])
        XCTAssertEqual(change.samples.map(\.quantityType), [EnergyExport.resting, EnergyExport.resting, EnergyExport.active])
        XCTAssertEqual(change.samples.last?.startDate, workout.upperBound)
        XCTAssertNil(EnergyExport.workoutSample(kcal: 25, start: workout.lowerBound, end: workout.upperBound,
                                                setup: nil, existing: .init(ownedWorkouts: [workout])))
    }

    func testCopiedSyncMetadataCannotBlockActiveMinutesOrWorkoutOnlyExports() throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 80, heightCm: 180))
        let rows = (0..<180).map { HRSample(ts: $0, bpm: 150) }
        let minutes = profile.minutes(rows, restingHR: 60, before: 180)
        let types: Set = [EnergyExport.resting, EnergyExport.active]
        let first = EnergyExport(Array(minutes.prefix(1)), allowed: types, existing: .init()).samples
        let ourActive = try XCTUnwrap(first.first { $0.quantityType == EnergyExport.active })
        let watch = HKQuantitySample(
            type: EnergyExport.active, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 5),
            start: Date(timeIntervalSince1970: 59), end: Date(timeIntervalSince1970: 120),
            metadata: ourActive.metadata
        )
        var history = EnergyExport.History(owned: first)
        history.record(watch, fromThisApp: false)
        let change = EnergyExport(minutes, allowed: types, existing: history)
        XCTAssertTrue(change.obsolete.isEmpty)
        XCTAssertEqual(change.samples.map(\.quantityType), [EnergyExport.resting, EnergyExport.resting, EnergyExport.active, EnergyExport.active])
        XCTAssertEqual(change.samples.last?.startDate, watch.endDate)
        XCTAssertNotNil(EnergyExport.workoutSample(kcal: 5, start: Date(timeIntervalSince1970: 60),
                                               end: watch.endDate, setup: nil, existing: history))
    }

    private func sleep(_ stage: HKCategoryValueSleepAnalysis, _ start: TimeInterval, _ end: TimeInterval) -> HKCategorySample {
        HKCategorySample(type: HKCategoryType(.sleepAnalysis), value: stage.rawValue,
                         start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end))
    }

    func testAwakeCorrectionWithdrawsOnlyConfirmedSleepCredit() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: true, sleep: true, at: 0)
        let asleep = sleep(.asleepCore, 0, 60)
        var saved: [HKQuantitySample] = []
        var removed: [HKQuantitySample] = []
        func sync(_ stages: [HKCategorySample], over prior: [HKQuantitySample]) async throws {
            saved = []
            removed = []
            _ = try await EnergyExport.sync(
                .init(range: 0..<60), setup: setup, allowed: setup.exportTypes,
                creditDirectory: creditDirectory, readSleep: { _ in stages },
                existing: { _, _, _ in .init(owned: prior) }, save: { saved += $0 }, remove: { removed += $0 }
            )
        }
        try await sync([asleep], over: [])
        XCTAssertEqual(saved.map(\.quantityType), [EnergyExport.resting])
        let full = try XCTUnwrap(saved.first)
        for rows in [[], [sleep(.inBed, 0, 60)]] {
            try await sync(rows, over: [full])
            XCTAssertTrue(saved.isEmpty && removed.isEmpty, "Missing sleep is not evidence of wakefulness")
        }
        try await sync([asleep, sleep(.awake, 0, 59)], over: [full])
        let lastSecond = try XCTUnwrap(saved.first)
        XCTAssertEqual(lastSecond.quantity.doubleValue(for: .kilocalorie()),
                       full.quantity.doubleValue(for: .kilocalorie()) / 60, accuracy: 1e-8)
        XCTAssertTrue(removed.isEmpty)
        for prior in [full, lastSecond] {
            try await sync([sleep(.awake, 0, 60)], over: [prior])
            XCTAssertTrue(saved.isEmpty)
            XCTAssertEqual(removed.map(\.uuid), [prior.uuid])
        }
    }

    func testSwitchingStrapsPreservesMeasuredSecondsWhenSleepIsResynced() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: false, sleep: true, at: 0)
        let pulse = (Array(0..<60) + Array(90..<120)).map { HRSample(ts: $0, bpm: 65) }
        let stages = [sleep(.asleepCore, 0, 20), sleep(.asleepDeep, 70, 100)]
        var saved: [HKQuantitySample] = []
        func sync(_ readings: [HRSample], sleep rows: [HKCategorySample], over prior: [HKQuantitySample]) async throws {
            saved = []
            _ = try await EnergyExport.sync(
                .init(range: 0..<120, readings: readings), setup: setup, allowed: setup.exportTypes,
                creditDirectory: creditDirectory, readSleep: { _ in rows }, existing: { _, _, _ in .init(owned: prior) },
                save: { saved += $0 }, remove: { _ in XCTFail("Both minutes have measured time") }
            )
        }
        try await sync(pulse, sleep: stages, over: [])
        let original = saved
        XCTAssertEqual(original.count, 2)
        let full = try XCTUnwrap(original.first).quantity.doubleValue(for: .kilocalorie())
        XCTAssertEqual(try XCTUnwrap(original.last).quantity.doubleValue(for: .kilocalorie()), full * 50 / 60, accuracy: 1e-8)
        for readings in [[], Array(pulse.suffix(10)), pulse] {
            try await sync(readings, sleep: stages, over: original)
            XCTAssertTrue(saved.isEmpty, "Different strap coverage must not reprice the same minutes")
        }
        try await sync([], sleep: [sleep(.awake, 80, 120)], over: original)
        XCTAssertEqual(try XCTUnwrap(saved.first).quantity.doubleValue(for: .kilocalorie()), full * 40 / 60, accuracy: 1e-8)
        let awake = sleep(.awake, 0, 120)
        try await sync([], sleep: [awake], over: original)
        XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [60])
        let measured = try XCTUnwrap(saved.first)
        XCTAssertEqual(measured.quantity.doubleValue(for: .kilocalorie()), full / 2, accuracy: 1e-8)
        XCTAssertEqual(measured.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
        try await sync(pulse, sleep: [awake], over: [try XCTUnwrap(original.first), measured])
        XCTAssertTrue(saved.isEmpty)
    }

    func testOverlappingLiveAndFullSyncsKeepAllMeasuredSecondsAfterAwakeCorrection() async throws {
        var draft = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        draft.age = "33"
        draft.choose(resting: true, active: false, sleep: true, at: 0)
        let setup = draft
        let directory = creditDirectory
        let asleep = sleep(.asleepCore, 0, 120)
        var saved: [HKQuantitySample] = []
        _ = try await EnergyExport.sync(
            .init(range: 0..<120), setup: setup, allowed: setup.exportTypes, creditDirectory: directory,
            readSleep: { _ in [asleep] }, existing: { _, _, _ in .init() },
            save: { saved += $0 }, remove: { _ in XCTFail("No prior estimates") }
        )
        let original = saved
        XCTAssertEqual(original.count, 2)
        @Sendable func update(_ readings: [HRSample]) async throws {
            _ = try await EnergyExport.sync(
                .init(range: 0..<120, readings: readings), setup: setup, allowed: setup.exportTypes,
                creditDirectory: directory, readSleep: { _ in [asleep] }, existing: { _, _, _ in .init(owned: original) },
                save: { _ in XCTFail("The calorie total is unchanged") }, remove: { _ in XCTFail("No time was lost") }
            )
        }
        // Each sync has all 60 seconds for one minute but only 20 for the other.
        let pulse = (0..<120).map { HRSample(ts: $0, bpm: 65) }
        async let live: Void = update(Array(pulse.prefix(80)))
        async let full: Void = update(Array(pulse.prefix(20)) + pulse.suffix(60))
        _ = try await (live, full)
        _ = try await EnergyExport.sync(
            .init(range: 0..<120), setup: setup, allowed: setup.exportTypes, creditDirectory: directory,
            readSleep: { _ in [self.sleep(.awake, 0, 120)] }, existing: { _, _, _ in .init(owned: original) },
            save: { _ in XCTFail("Both minutes were fully measured") }, remove: { _ in XCTFail("Pulse wins over Awake") }
        )
    }

    @MainActor
    func testOverlappingSyncReadsHealthOnlyAfterThePreviousSaveFinishes() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: false, sleep: true, at: 0)
        let writing = expectation(description: "First save is in progress")
        let started = expectation(description: "Second sync started")
        let overtook = expectation(description: "Second sync read stale Health history")
        overtook.isInverted = true
        var resume: CheckedContinuation<Void, Never>?
        var saved: [HKQuantitySample] = []
        func sync(_ seconds: Range<Int>, pause: Bool) async throws {
            let pulse = seconds.map { HRSample(ts: $0, bpm: 65) }
            _ = try await EnergyExport.sync(
                .init(range: 0..<60, readings: pulse), setup: setup, allowed: setup.exportTypes,
                creditDirectory: creditDirectory, existing: { _, _, _ in
                    if resume != nil { overtook.fulfill() }
                    return .init(owned: saved)
                }, save: { samples in
                    if pause {
                        await withCheckedContinuation {
                            resume = $0
                            writing.fulfill()
                        }
                    }
                    saved += samples
                }, remove: { _ in XCTFail("Measured time only increases") }
            )
        }
        let first = Task { try await sync(0..<20, pause: true) }
        await fulfillment(of: [writing], timeout: 2)
        let second = Task {
            started.fulfill()
            try await sync(20..<60, pause: false)
        }
        await fulfillment(of: [started], timeout: 2)
        await fulfillment(of: [overtook], timeout: 0.1)
        let pending = resume
        resume = nil
        pending?.resume()
        try await first.value
        try await second.value
        XCTAssertEqual(saved.count, 2)
        let partial = try XCTUnwrap(saved.first)
        let full = try XCTUnwrap(saved.last)
        XCTAssertEqual(full.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
        XCTAssertEqual(full.quantity.doubleValue(for: .kilocalorie()),
                       partial.quantity.doubleValue(for: .kilocalorie()) * 3, accuracy: 1e-8)
    }

    func testLatePulseReplacesEqualSleepCreditEvenIfTheNextSaveFails() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: false, sleep: true, at: 0)
        var saved: [HKQuantitySample] = []
        func sync(_ readings: [HRSample], _ stages: [HKCategorySample], fail: Bool = false) async throws {
            _ = try await EnergyExport.sync(
                .init(range: 0..<60, readings: readings), setup: setup, allowed: setup.exportTypes,
                creditDirectory: creditDirectory, readSleep: { _ in stages }, existing: { _, _, _ in .init(owned: saved) },
                save: {
                    if fail { throw HKError(.errorDatabaseInaccessible) }
                    saved += $0
                },
                remove: { _ in XCTFail("Late pulse is evidence even when the energy total did not change") }
            )
        }
        let asleep = sleep(.asleepCore, 0, 60)
        try await sync([], [asleep])
        let original = try XCTUnwrap(saved.first)
        try await sync((0..<30).map { HRSample(ts: $0, bpm: 65) }, [])
        XCTAssertEqual(saved.map(\.uuid), [original.uuid])
        let awake = sleep(.awake, 0, 60)
        do {
            try await sync([], [awake], fail: true)
            XCTFail("Expected the failed save to propagate")
        } catch let error as HKError {
            XCTAssertEqual(error.code, .errorDatabaseInaccessible)
        }
        try await sync([], [awake])
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(try XCTUnwrap(saved.last).quantity.doubleValue(for: .kilocalorie()),
                       original.quantity.doubleValue(for: .kilocalorie()) / 2, accuracy: 1e-8)
    }

    func testUntrackedMeasuredMinuteCannotBecomeSleepOnAnotherStrap() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: false, sleep: true, at: 0)
        let pulse = (0..<60).map { HRSample(ts: $0, bpm: 65) }
        let minutes = try XCTUnwrap(setup.profile).minutes(pulse, restingHR: nil, before: 60)
        let legacy = EnergyExport(minutes, allowed: setup.exportTypes, existing: .init()).samples
        for stage in [sleep(.asleepDeep, 0, 60), sleep(.awake, 0, 60)] {
            _ = try await EnergyExport.sync(
                .init(range: 0..<60, readings: Array(pulse.prefix(10))), setup: setup, allowed: setup.exportTypes,
                creditDirectory: creditDirectory, readSleep: { _ in [stage] }, existing: { _, _, _ in .init(owned: legacy) },
                save: { _ in XCTFail("Missing prior coverage is not a correction") },
                remove: { _ in XCTFail("No confirmed sleep seconds") }
            )
        }
    }

    func testRecordedSleepFillsOnlyCompletedRestingTimeAfterConsentWithoutAStrap() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        let rows = [sleep(.inBed, 0, 360), sleep(.asleepCore, 50, 160), sleep(.asleepDeep, 140, 180),
                    sleep(.awake, 150, 160), sleep(.asleepREM, 190, 220), sleep(.asleepUnspecified, 285, 350)]
        var reads = 0
        var saved: [HKQuantitySample] = []
        func sync(allowed: Set<HKQuantityType>) async throws {
            _ = try await EnergyExport.sync(
                .init(range: 0..<359), setup: setup, allowed: allowed, creditDirectory: creditDirectory,
                readSleep: { window in
                    reads += 1
                    XCTAssertEqual(window.lowerBound.timeIntervalSince1970, 120)
                    XCTAssertEqual(window.upperBound.timeIntervalSince1970, 300)
                    return rows
                },
                existing: { _, _, _ in .init(owned: saved) }, save: { saved += $0 },
                remove: { _ in XCTFail("Repeating the same night should not delete anything") }
            )
        }
        setup.choose(resting: true, active: false, at: 0)
        try await sync(allowed: [EnergyExport.resting])
        setup.choose(resting: true, active: false, sleep: true, at: 75)
        try await sync(allowed: [EnergyExport.active])
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(saved.isEmpty)

        try await sync(allowed: [EnergyExport.resting])
        try await sync(allowed: [EnergyExport.resting])
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [120, 180, 240])
        let fullMinute = try XCTUnwrap(setup.profile?.minutes(
            [HRSample(ts: 0, bpm: 60), HRSample(ts: 30, bpm: 60)], restingHR: nil, before: 60
        ).first).restingKcal
        for (sample, seconds) in zip(saved, [50.0, 30.0, 15.0]) {
            XCTAssertEqual(sample.quantityType, EnergyExport.resting)
            XCTAssertEqual(sample.quantity.doubleValue(for: .kilocalorie()), fullMinute * seconds / 60, accuracy: 1e-8)
        }
    }

    func testOpenSleepDefersEarlierStagesButNotASeparateCompletedNap() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        let end = 1_800_000_000
        let start = end - 6 * 3600
        let t = TimeInterval(end)
        setup.choose(resting: true, active: false, sleep: true, at: start)
        let nap = sleep(.asleepUnspecified, TimeInterval(start), TimeInterval(start + 60))
        let early = sleep(.asleepCore, t - 10_800, t - 10_740)
        let current = sleep(.asleepREM, t - 60, t + 3600)
        for stages in [
            [current, early, sleep(.asleepDeep, t - 10_740, t - 60)],
            [early, sleep(.inBed, t - 11_000, t + 60)],
            [sleep(.asleepCore, t - 120, t - 60)]
        ] {
            var saved: [HKQuantitySample] = []
            _ = try await EnergyExport.sync(
                .init(range: start..<end), setup: setup, allowed: setup.exportTypes, now: Date(timeIntervalSince1970: t),
                creditDirectory: creditDirectory, readSleep: { _ in stages + [nap] }, existing: { _, _, _ in .init() },
                save: { saved += $0 }, remove: { _ in XCTFail("No existing samples") }
            )
            XCTAssertEqual(saved.map(\.startDate), [nap.startDate])
        }
    }

    func testSleepConfirmationBridgesShortGapsRegardlessOfStageOrder() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: false, sleep: true, at: 0)
        let stages = [sleep(.asleepREM, 13_800, 14_400), sleep(.asleepCore, 0, 60),
                      sleep(.asleepUnspecified, 3_660, 6_780), sleep(.asleepDeep, 10_320, 10_380)]
        for rows in [stages, Array(stages.reversed())] {
            var saved: [HKQuantitySample] = []
            _ = try await EnergyExport.sync(
                .init(range: 0..<14_400), setup: setup, allowed: setup.exportTypes,
                now: Date(timeIntervalSince1970: 14_400), creditDirectory: creditDirectory, readSleep: { _ in rows },
                existing: { _, _, _ in .init() }, save: { saved += $0 },
                remove: { _ in XCTFail("No previous estimates") }
            )
            XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [0], "A full hour separates the earlier nap")
        }
    }

    func testSleepAcrossMidnightWaitsForTheLastStageBeforeFillingThePriorDay() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let t = midnight.timeIntervalSince1970
        let start = Int(t) - 60
        setup.choose(resting: true, active: false, sleep: true, at: start)
        let stages = [sleep(.asleepCore, t - 60, t), sleep(.asleepDeep, t, t + 4 * 3600)]
        for elapsed in [3 * 3600, 6 * 3600 - 1, 6 * 3600] {
            var saved: [HKQuantitySample] = []
            _ = try await EnergyExport.sync(
                .init(range: start..<Int(t)), setup: setup, allowed: setup.exportTypes,
                now: midnight.addingTimeInterval(TimeInterval(elapsed)), creditDirectory: creditDirectory,
                readSleep: { window in
                    stages.filter { $0.startDate < window.upperBound && $0.endDate > window.lowerBound }
                },
                existing: { _, _, _ in .init() }, save: { saved += $0 }, remove: { _ in XCTFail("Nothing to remove") }
            )
            XCTAssertEqual(saved.map(\.startDate), elapsed == 6 * 3600 ? [stages[0].startDate] : [])
        }
    }

    @MainActor
    func testMorningPulseReleasesBothSidesOfMidnightWithoutAddingActivityDuringSleep() async throws {
        let store = try await WhoopStore.inMemory()
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let t = Int(midnight.timeIntervalSince1970)
        let wake = t + 4 * 3600
        let stages = [sleep(.asleepDeep, TimeInterval(t), TimeInterval(wake)),
                      sleep(.asleepCore, TimeInterval(t - 60), TimeInterval(t))]
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: true, sleep: true, at: t - 60)
        let pulse = [HRSample(ts: wake + 1199, bpm: 65), HRSample(ts: wake + 1200, bpm: 255),
                     HRSample(ts: wake + 1201, bpm: 67)]
        try await store.insert(Streams(hr: pulse), deviceId: "strap")
        for now in [wake + 1200, wake + 1201] {
            let latest = try await HealthKitWriter.postMidnightPulse(store: store, deviceId: "strap",
                                                                     midnight: t, through: now)
            let prior = EnergyExport.Day(range: (t - 60)..<t, nextDayPulse: latest)
            let today = EnergyExport.Day(range: t..<now, readings: pulse)
            var saved: [HKQuantitySample] = []
            for day in [prior, today] {
                _ = try await EnergyExport.sync(
                    day, setup: setup, allowed: setup.exportTypes, now: Date(timeIntervalSince1970: TimeInterval(now)),
                    creditDirectory: creditDirectory,
                    readSleep: { window in stages.filter { ($0.startDate..<$0.endDate).overlaps(window) } },
                    existing: { _, _, _ in .init() }, save: { saved += $0 },
                    remove: { _ in XCTFail("No previous samples") }
                )
            }
            let resting = saved.filter { $0.quantityType == EnergyExport.resting }
            XCTAssertEqual(resting.count, now == wake + 1200 ? 0 : 241)
            XCTAssertTrue(resting.allSatisfy { $0.endDate <= stages[0].endDate })
            let active = saved.filter { $0.quantityType == EnergyExport.active }
            XCTAssertEqual(active.map(\.startDate.timeIntervalSince1970), [Double(wake + 1140)])
        }
    }

    func testPrivateOrDisabledSleepStillSyncsOnlyMeasuredStrapEnergy() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: true, sleep: true, at: 0)
        let pulse = (60..<120).map { HRSample(ts: $0, bpm: 150) }
        func check(readSleep: (Range<Date>) async throws -> [HKCategorySample]) async throws {
            var saved: [HKQuantitySample] = []
            _ = try await EnergyExport.sync(
                .init(range: 0..<180, readings: pulse, restingHR: 60), setup: setup, allowed: setup.exportTypes,
                creditDirectory: creditDirectory, readSleep: readSleep, existing: { _, _, _ in .init() }, save: { saved += $0 },
                remove: { _ in XCTFail("Private sleep cannot disprove an earlier estimate") }
            )
            XCTAssertEqual(saved.map(\.quantityType), [EnergyExport.resting, EnergyExport.active])
            XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [60, 60])
        }
        try await check { _ in [] }
        try await check { _ in throw HKError(.errorAuthorizationDenied) }
        try await check { _ in throw HKError(.errorAuthorizationNotDetermined) }
        try await check { _ in throw HKError(.errorNoData) }
        setup.choose(resting: true, active: true, at: 180)
        try await check { _ in XCTFail("Strap only must stop reading Sleep"); return [] }
    }

    func testSleepFillsOnlyMissingRestingSecondsAndWithdrawsAnyOverlappingActiveMinute() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: true, sleep: true, at: 0)
        let profile = try XCTUnwrap(setup.profile)
        let pulse = (0..<30).map { HRSample(ts: $0, bpm: 150) }
        let earlier = pulse + (60..<120).map { HRSample(ts: $0, bpm: 150) }
        let minutes = profile.minutes(earlier, restingHR: 60, before: 180)
        let prior = EnergyExport(minutes, allowed: setup.exportTypes, existing: .init()).samples
        let first = try XCTUnwrap(prior.first)
        var saved: [HKQuantitySample] = []
        var removed: [HKQuantitySample] = []
        _ = try await EnergyExport.sync(
            .init(range: 0..<180, readings: pulse, restingHR: 60), setup: setup, allowed: setup.exportTypes,
            creditDirectory: creditDirectory, readSleep: { _ in [self.sleep(.asleepCore, 15, 50), self.sleep(.asleepDeep, 60, 120)] },
            existing: { _, _, _ in .init(owned: prior) }, save: { saved += $0 },
            remove: { removed += $0 }
        )
        XCTAssertEqual(removed.map(\.uuid), prior.filter { $0.quantityType == EnergyExport.active }.map(\.uuid))
        XCTAssertEqual(removed.count, 2)
        XCTAssertEqual(saved.map(\.quantityType), [EnergyExport.resting])
        let update = try XCTUnwrap(saved.first)
        XCTAssertEqual(update.metadata?[HKMetadataKeySyncIdentifier] as? String,
                       first.metadata?[HKMetadataKeySyncIdentifier] as? String)
        XCTAssertEqual(update.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
        XCTAssertEqual(update.quantity.doubleValue(for: .kilocalorie()),
                       first.quantity.doubleValue(for: .kilocalorie()) * 50 / 30, accuracy: 1e-8)
    }

    func testTimeInBedAloneDoesNotExpandTheActiveEnergySyncWindow() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: true, sleep: true, at: 0)
        let rows = (0..<180).map { HRSample(ts: $0, bpm: 150) }
        let minutes = try XCTUnwrap(setup.profile).minutes(rows, restingHR: 60, before: 180)
        let old = EnergyExport(minutes, allowed: setup.exportTypes, existing: .init()).samples
        let workout = Date(timeIntervalSince1970: 0)..<Date(timeIntervalSince1970: 120)
        for readings in [[], Array(rows.suffix(60))] {
            var activeWindows: [Range<TimeInterval>] = []
            _ = try await EnergyExport.sync(
                .init(range: 0..<180, readings: readings, restingHR: 60), setup: setup, allowed: setup.exportTypes,
                creditDirectory: creditDirectory, readSleep: { _ in [self.sleep(.inBed, 0, 60)] },
                existing: { start, end, types in
                    if types.contains(EnergyExport.active) {
                        activeWindows.append(start.timeIntervalSince1970..<end.timeIntervalSince1970)
                    }
                    return .init(owned: old.filter { types.contains($0.quantityType) }, ownedWorkouts: [workout])
                },
                save: { _ in XCTFail("Existing estimates match") },
                remove: { _ in XCTFail("Only resting estimates are being checked outside the strap window") }
            )
            XCTAssertEqual(activeWindows, readings.isEmpty ? [] : [120..<180])
        }
    }

    func testCancelledSleepSyncCannotWriteOrDeleteAfterReadingHealth() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: false, sleep: true, at: 0)
        let stage = sleep(.asleepCore, 0, 60)
        let task = Task {
            try await EnergyExport.sync(
                .init(range: 0..<60), setup: setup, allowed: setup.exportTypes,
                creditDirectory: self.creditDirectory, readSleep: { _ in [stage] },
                existing: { _, _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return .init()
                }, save: { _ in XCTFail("Cancelled before save") }, remove: { _ in XCTFail("Cancelled before removal") }
            )
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testAllDayIgnoresExternalZeroEnergy() {
        let start = Date(timeIntervalSince1970: 0)
        let zero = HKQuantitySample(type: EnergyExport.resting, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 0),
                                    start: start.addingTimeInterval(61), end: start.addingTimeInterval(80))
        var history = EnergyExport.History()
        history.record(zero, fromThisApp: false)
        let plan = EnergyExport([], allowed: [EnergyExport.resting], existing: history,
                                restingWindow: start..<start.addingTimeInterval(180), allDayRate: 1)
        XCTAssertEqual(plan.samples.map(\.startDate.timeIntervalSince1970), [0, 60, 120])
        XCTAssertTrue(plan.obsolete.isEmpty)
    }

    func testAllDayIgnoresWatchMinutesAndKeepsFullCreditAfterSwitchingBack() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: .allDay, active: false, at: 0)
        var saved: [HKQuantitySample] = []
        var removed: [HKQuantitySample] = []
        var history = EnergyExport.History()
        func sync(_ allowed: Set<HKQuantityType>, readings: [HRSample] = []) async throws {
            _ = try await EnergyExport.sync(
                .init(range: 0..<240, readings: readings), setup: setup, allowed: allowed, creditDirectory: creditDirectory,
                existing: { _, _, types in
                    XCTAssertEqual(types, [EnergyExport.resting])
                    return history
                }, save: { saved += $0 }, remove: { removed += $0 }
            )
        }
        try await sync([EnergyExport.active])
        XCTAssertTrue(saved.isEmpty)
        let watch = HKQuantitySample(type: EnergyExport.resting, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 1),
                                     start: Date(timeIntervalSince1970: 59), end: Date(timeIntervalSince1970: 120))
        history.record(watch, fromThisApp: false)
        try await sync(setup.exportTypes)
        XCTAssertEqual(saved.map(\.startDate.timeIntervalSince1970), [0, 60, 120, 180])
        for sample in saved { history.record(sample, fromThisApp: true) }
        try await sync(setup.exportTypes)
        XCTAssertEqual(saved.count, 4)
        let late = HKQuantitySample(type: EnergyExport.resting, quantity: watch.quantity,
                                    start: watch.endDate, end: Date(timeIntervalSince1970: 180),
                                    metadata: saved.first?.metadata)
        history.record(late, fromThisApp: false)
        try await sync(setup.exportTypes)
        XCTAssertTrue(removed.isEmpty)
        let full = try XCTUnwrap(saved.last)
        history = .init(owned: [full])
        setup.choose(resting: .strap, active: false, at: 240)
        try await sync(setup.exportTypes, readings: (180..<195).map { HRSample(ts: $0, bpm: 70) })
        XCTAssertEqual(saved.count, 4, "A shorter pulse replay must not replace the full minute")
        XCTAssertTrue(removed.isEmpty)
    }

    func testWatchRestCannotSuppressOrRemoveEstimatesEvenAfterPulseDropsOut() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: true, active: true, at: 0)
        let rows = (0..<180).map { HRSample(ts: $0, bpm: 150) }
        let minutes = try XCTUnwrap(setup.profile).minutes(rows, restingHR: 60, before: 180)
        let first = EnergyExport(minutes, allowed: setup.exportTypes, existing: .init()).samples
        let watch = HKQuantitySample(type: EnergyExport.resting, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 1),
                                     start: Date(timeIntervalSince1970: 59), end: Date(timeIntervalSince1970: 120),
                                     metadata: first.first?.metadata)
        var history = EnergyExport.History()
        history.record(watch, fromThisApp: false)
        let fresh = EnergyExport(minutes, allowed: setup.exportTypes, existing: history)
        XCTAssertEqual(fresh.samples.filter { $0.quantityType == EnergyExport.resting }.map(\.startDate.timeIntervalSince1970), [0, 60, 120])
        XCTAssertEqual(fresh.samples.filter { $0.quantityType == EnergyExport.active }.count, 3)
        XCTAssertTrue(fresh.obsolete.isEmpty)

        for sample in first { history.record(sample, fromThisApp: true) }
        var removed: [HKQuantitySample] = []
        _ = try await EnergyExport.sync(
            .init(range: 0..<180), setup: setup, allowed: [EnergyExport.resting], creditDirectory: creditDirectory,
            existing: { _, _, types in
                XCTAssertEqual(types, [EnergyExport.resting])
                return history
            }, save: { _ in XCTFail("A gap cannot create calories") }, remove: { removed += $0 }
        )
        XCTAssertTrue(removed.isEmpty)
    }

    func testLateWorkoutStillReplacesOverlappingEnergyWhenRestingPulseIsUnavailable() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.enabled = true
        let rows = (0..<120).map { HRSample(ts: $0, bpm: 150) }
        var prior: [HKQuantitySample] = []
        _ = try await EnergyExport.sync(
            .init(range: 0..<120, readings: rows, restingHR: 60), setup: setup, allowed: [EnergyExport.active],
            creditDirectory: creditDirectory, existing: { _, _, _ in .init() }, save: { prior += $0 },
            remove: { _ in XCTFail("No previous samples") }
        )
        let workout = Date(timeIntervalSince1970: 60)..<Date(timeIntervalSince1970: 120)
        let overlap = try XCTUnwrap(prior.first { workout.contains($0.startDate) })
        var removed: [HKQuantitySample] = []
        _ = try await EnergyExport.sync(
            .init(range: 0..<120, readings: rows), setup: setup, allowed: [EnergyExport.active],
            creditDirectory: creditDirectory, existing: { _, _, _ in .init(owned: prior, ownedWorkouts: [workout]) },
            save: { _ in XCTFail("A missing baseline cannot invalidate the earlier pulse estimate") },
            remove: { removed += $0 }
        )
        XCTAssertEqual(removed.map(\.uuid), [overlap.uuid])
    }

    func testLateLowPulseReducesOnlyOurSupersededActiveMinute() throws {
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 80, heightCm: 180))
        let rest = HKQuantityType(.basalEnergyBurned)
        let active = HKQuantityType(.activeEnergyBurned)
        let rows = (0..<120).map { HRSample(ts: $0, bpm: 150) }
        let first = EnergyExport(profile.minutes(rows, restingHR: 60, before: 120),
                                 allowed: [rest, active], existing: .init()).samples
        let revised = profile.minutes((0..<60).map { HRSample(ts: $0, bpm: 70) }, restingHR: 60, before: 120)
        let legacy = HKQuantitySample(type: active, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 12),
                                      start: Date(timeIntervalSince1970: 60), end: Date(timeIntervalSince1970: 120))
        let change = EnergyExport(revised, allowed: [rest, active], existing: .init(owned: first + [legacy]))
        let old = try XCTUnwrap(first.first { $0.quantityType == active })
        XCTAssertEqual(change.samples.count, 1)
        let replacement = try XCTUnwrap(change.samples.first)
        XCTAssertEqual(replacement.metadata?[HKMetadataKeySyncIdentifier] as? String,
                       old.metadata?[HKMetadataKeySyncIdentifier] as? String)
        XCTAssertLessThan(replacement.quantity.doubleValue(for: .kilocalorie()), old.quantity.doubleValue(for: .kilocalorie()))
        XCTAssertTrue(change.obsolete.isEmpty)
        XCTAssertTrue(EnergyExport(revised, allowed: [rest], existing: .init(owned: first)).obsolete.isEmpty)
        XCTAssertTrue(EnergyExport([], allowed: [rest, active], existing: .init(owned: first)).obsolete.isEmpty)
    }

    func testSyncRequiresConsentAndReconcilesOnlyCompleteObservedMinutes() async throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        let types: Set = [HKQuantityType(.basalEnergyBurned), HKQuantityType(.activeEnergyBurned)]
        var queries = 0
        var saved: [HKQuantitySample] = []
        var removed: [HKQuantitySample] = []
        func sync(_ bpm: Int, restingHR: Int? = 60) async throws -> Int {
            let rows = (60..<165).map { HRSample(ts: $0, bpm: bpm) }
            let day = EnergyExport.Day(range: 60..<165, readings: rows, restingHR: restingHR)
            return try await EnergyExport.sync(day, setup: setup, allowed: types, creditDirectory: creditDirectory, existing: { start, end, _ in
                queries += 1
                XCTAssertEqual(start.timeIntervalSince1970, 60)
                XCTAssertEqual(end.timeIntervalSince1970, 120)
                return .init(owned: saved)
            }, save: { saved += $0 }, remove: { removed += $0 })
        }
        let disabled = try await sync(150)
        XCTAssertEqual(disabled, 0)
        XCTAssertEqual(queries, 0)
        setup.enabled = true
        let first = try await sync(150)
        let replay = try await sync(150)
        XCTAssertEqual(first, 2)
        XCTAssertEqual(replay, 0)
        XCTAssertEqual(saved.count, 2)
        _ = try await sync(150, restingHR: nil)
        XCTAssertTrue(removed.isEmpty, "Missing sleep data is not a correction")
        XCTAssertEqual(saved.count, 2)
        _ = try await sync(70)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(saved.count, 3)
        XCTAssertEqual(saved.last?.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
    }

    @MainActor
    func testRestingSyncChecksForLateHealthRecordsEvenWhenTheStrapIsOffline() async throws {
        let store = try await WhoopStore.inMemory()
        var setup = EnergySetup()
        setup.choose(resting: true, active: false, at: 0)
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let start = Int(midnight.timeIntervalSince1970)
        let days = try await HealthKitWriter.liveEnergyDays(
            store: store, deviceId: "band", computedDeviceId: "computed", before: start + 90, setup: setup
        )
        XCTAssertEqual(days.map(\.range), [(start - 29 * 60)..<start, start..<(start + 60)])
    }

    @MainActor
    func testMidnightSyncUsesOnlyTheMeasuredPulseForEachLocalDay() async throws {
        let store = try await WhoopStore.inMemory()
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let start = Int(midnight.timeIntervalSince1970)
        let yesterday = HealthKitWriter.dayString(midnight.addingTimeInterval(-60))
        let today = HealthKitWriter.dayString(midnight)
        func daily(_ day: String, _ pulse: Int?) -> DailyMetric {
            DailyMetric(day: day, totalSleepMin: pulse == nil ? nil : 420, efficiency: nil, deepMin: nil,
                        remMin: nil, lightMin: nil, disturbances: nil, restingHr: pulse, avgHrv: nil,
                        recovery: nil, strain: nil, exerciseCount: nil)
        }
        let rows = (-60..<90).map { HRSample(ts: start + $0, bpm: 150) }
        _ = try await store.insert(Streams(hr: rows), deviceId: "band")
        try await store.upsertDailyMetrics([daily(yesterday, 55), daily(today, nil)], deviceId: "computed")
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.enabled = true
        var saved: [HKQuantitySample] = []
        func sync() async throws {
            let days = try await HealthKitWriter.liveEnergyDays(
                store: store, deviceId: "band", computedDeviceId: "computed", before: start + 90, setup: setup
            )
            for day in days {
                _ = try await EnergyExport.sync(
                    day, setup: setup, allowed: [EnergyExport.resting, EnergyExport.active], creditDirectory: creditDirectory,
                    existing: { _, _, _ in .init(owned: saved) }, save: { saved += $0 },
                    remove: { _ in XCTFail("A missing night is not a correction") }
                )
            }
        }
        try await sync()
        XCTAssertEqual(saved.map(\.quantityType), [EnergyExport.resting, EnergyExport.active, EnergyExport.resting, EnergyExport.active])
        XCTAssertEqual(saved.map { Int($0.startDate.timeIntervalSince1970) - start }, [-60, -60, 0, 0])
        XCTAssertEqual(try XCTUnwrap(saved.last).quantity.doubleValue(for: .kilocalorie()),
                       0.067 * (try XCTUnwrap(setup.profile)).restingKcalPerMinute, accuracy: 1e-8)
        try await store.upsertDailyMetrics([daily(today, 58)], deviceId: "computed")
        try await sync()
        try await sync()
        XCTAssertEqual(saved.count, 5)
        XCTAssertEqual(saved.last?.quantityType, EnergyExport.active)
        XCTAssertEqual(saved.last?.startDate, midnight)
        XCTAssertEqual(saved.last?.metadata?[HKMetadataKeySyncVersion] as? Int, 2)
    }

    @MainActor
    func testMidnightPreviewCountsOnlyTodaysIsolatedSteps() async throws {
        let store = try await WhoopStore.inMemory()
        let device = StrapProtocolAdapter.storeDeviceId(for: .whoop5)
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let start = Int(midnight.timeIntervalSince1970)
        let range = start..<(start + 60)
        var counter = 0
        let rows = (-61..<60).map { second -> StepSample in
            if second == -30 || second == 0 || second == 45 { counter += 1 }
            return StepSample(ts: start + second, counter: counter, activityClass: 0)
        }
        _ = try await store.insert(Streams(steps: rows), deviceId: device)
        let steps = try await HealthKitWriter.energySteps(store: store, deviceId: device, in: range)
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 80, heightCm: 180))
        let preview = EnergyExport.preview(.init(range: range, steps: steps), profile: profile)
        XCTAssertEqual(preview.activeKcal, profile.stepKcal(2), accuracy: 1e-8)
        XCTAssertEqual(preview.steps, 2)
    }

    @MainActor
    func testDayPreviewShowsAllCompletedWalkingMinutesWithoutHealthHistory() async throws {
        let store = try await WhoopStore.inMemory()
        let device = StrapProtocolAdapter.storeDeviceId(for: .whoop5)
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let start = Int(midnight.timeIntervalSince1970)
        let range = start..<(start + 50_355)
        let rows = (0..<50_355).map { second -> StepSample in
            let moving = second >= 50_100
            return StepSample(ts: start + second, counter: max(0, second - 50_099), activityClass: moving ? 1 : 0)
        }
        _ = try await store.insert(Streams(steps: rows), deviceId: device)
        let steps = try await HealthKitWriter.energySteps(store: store, deviceId: device, in: range)
        let day = EnergyExport.Day(range: range, steps: steps)
        let profile = try XCTUnwrap(EnergyProfile(age: 35, sex: "male", weightKg: 80, heightCm: 180))
        let preview = EnergyExport.preview(day, profile: profile)
        XCTAssertEqual(preview.activeKcal, profile.stepKcal(240), accuracy: 1e-8)
        XCTAssertEqual(preview.steps, 240)
        XCTAssertGreaterThan(preview.activeKcal, 0)
    }

    @MainActor
    func testLiveStepHistoryCountsIsolatedStepsAtWindowEdgeDespiteLateWatchCoverage() async throws {
        let store = try await WhoopStore.inMemory()
        let device = StrapProtocolAdapter.storeDeviceId(for: .whoop5)
        let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let start = Int(day.timeIntervalSince1970) + 18 * 3600
        let now = start + 30 * 60 + 15
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        setup.choose(resting: false, active: true, at: start - 3600)
        var counter = 0
        let rows = (-1..<180).map { offset -> StepSample in
            if offset == 0 || offset == 45 || offset >= 60 { counter += 1 }
            return StepSample(ts: start + offset, counter: counter, activityClass: offset >= 60 ? 1 : 0)
        }
        _ = try await store.insert(Streams(steps: rows), deviceId: device)
        var history = EnergyExport.History()
        var saved: [HKQuantitySample] = []
        var removed: [HKQuantitySample] = []
        func sync() async throws {
            let days = try await HealthKitWriter.liveEnergyDays(
                store: store, deviceId: device, computedDeviceId: "computed", before: now, setup: setup
            )
            for day in days {
                _ = try await EnergyExport.sync(day, setup: setup, allowed: [EnergyExport.active],
                                                creditDirectory: creditDirectory, existing: { _, _, _ in history },
                                                save: { saved += $0 }, remove: { removed += $0 })
            }
        }
        try await sync()
        XCTAssertEqual(saved.map { Int($0.startDate.timeIntervalSince1970) - start }, [0, 60, 120])
        let first = try XCTUnwrap(saved.first)
        let last = try XCTUnwrap(saved.last)
        let profile = try XCTUnwrap(setup.profile)
        let background = 0.067 * profile.restingKcalPerMinute
        XCTAssertEqual(first.quantity.doubleValue(for: .kilocalorie()), profile.stepKcal(2) + background, accuracy: 1e-8)
        XCTAssertEqual(last.quantity.doubleValue(for: .kilocalorie()), profile.stepKcal(60) + background, accuracy: 1e-8)
        history = .init(owned: saved)
        let watch = HKQuantitySample(type: EnergyExport.active, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 4),
                                     start: first.endDate, end: last.startDate)
        history.record(watch, fromThisApp: false)
        history.recordWorkout(last.startDate..<last.endDate, fromThisApp: false, activeKcal: nil)
        try await sync()
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(saved.count, 3)
    }

    func testWorkoutsCannotAddASecondEnergyStreamOrOverrideAnOptOut() throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        let start = Date(timeIntervalSince1970: 100)
        let end = Date(timeIntervalSince1970: 300)
        func workout(_ setup: EnergySetup?, _ existing: [HKQuantitySample] = []) -> HKQuantitySample? {
            EnergyExport.workoutSample(kcal: 30, start: start, end: end, setup: setup, existing: .init(owned: existing))
        }
        let legacy = try XCTUnwrap(workout(nil))
        XCTAssertEqual(legacy.quantity.doubleValue(for: .kilocalorie()), 30)
        XCTAssertNil(workout(nil, [legacy]))
        XCTAssertNil(workout(setup))
        setup.enabled = true
        XCTAssertNil(workout(setup))
        let rows = (60..<120).map { HRSample(ts: $0, bpm: 160) }
        let minutes = try XCTUnwrap(setup.activeProfile).minutes(rows, restingHR: 60, before: 120)
        let active = EnergyExport(minutes, allowed: [HKQuantityType(.activeEnergyBurned)], existing: .init()).samples
        XCTAssertNil(workout(nil, active))
    }

    func testProfileWarnsOnlyAboutMissingEnergyPermissionsWhenEnabled() throws {
        var setup = EnergySetup(weight: HKQuantity(unit: .pound(), doubleValue: 175),
                                height: HKQuantity(unit: .inch(), doubleValue: 69), sex: .male)
        setup.age = "33"
        let rest = HKQuantityType(.basalEnergyBurned)
        let active = HKQuantityType(.activeEnergyBurned)
        XCTAssertNil(setup.permissionNotice(allowed: []))
        setup.enabled = true
        XCTAssertNil(setup.permissionNotice(allowed: [rest, active]))
        let partial = try XCTUnwrap(setup.permissionNotice(allowed: [rest]))
        XCTAssertTrue(partial.contains("Active Energy"))
        XCTAssertFalse(partial.contains("Resting Energy"))
        let denied = try XCTUnwrap(setup.permissionNotice(allowed: []))
        XCTAssertTrue(denied.contains("Resting Energy") && denied.contains("Active Energy"))
    }
}
