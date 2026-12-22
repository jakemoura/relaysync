import XCTest
import WhoopProtocol
import WhoopStore
import StrandAnalytics
@testable import RelaySync

/// Deterministic tests for WHOOP 5.0 / MG Blood Oxygen (`SpO2`) scoring (`Spo2Scoring`):
/// - Sleep-windowed 20-minute measurement burst detection (`windowMaxGapSec = 2`, `windowMinValidSec = 5`)
/// - Status / sentinel byte rejection (`0`, `1...69`, `128`, `160`, `255`) while keeping burst continuity
/// - Daytime / out-of-sleep `@82` exclusion
/// - Median per burst + 0.1%-rounded mean across bursts (matches upstream NOOP #103 / PR #2825)
/// - `DailyMetric` enrichment without mutating existing `spo2Pct` or other daily columns
/// - Post-midnight dashboard carry-forward (`resolveDashboardDaily`) without altering persisted rows
final class Spo2ScoringTests: XCTestCase {

    private func makeSleep(start: Int, end: Int) -> SleepSession {
        SleepSession(
            start: start,
            end: end,
            efficiency: 0.92,
            stages: [],
            restingHR: 56,
            avgHRV: 44.0
        )
    }

    private func makeDaily(
        day: String,
        totalSleepMin: Double? = nil,
        restingHr: Int? = nil,
        spo2Pct: Double? = nil,
        respRateBpm: Double? = nil,
        skinTempC: Double? = nil,
        steps: Int = 0
    ) -> DailyMetric {
        DailyMetric(
            day: day,
            totalSleepMin: totalSleepMin,
            efficiency: totalSleepMin == nil ? nil : 92.0,
            deepMin: totalSleepMin == nil ? nil : 85.0,
            remMin: totalSleepMin == nil ? nil : 105.0,
            lightMin: totalSleepMin == nil ? nil : 230.0,
            disturbances: totalSleepMin == nil ? nil : 2,
            restingHr: restingHr,
            avgHrv: restingHr == nil ? nil : 42.0,
            recovery: restingHr == nil ? nil : 78,
            strain: 8.4,
            exerciseCount: 0,
            spo2Pct: spo2Pct,
            skinTempDevC: skinTempC == nil ? nil : 0.1,
            respRateBpm: respRateBpm,
            steps: steps,
            activeKcalEst: 250,
            spo2Red: nil,
            spo2Ir: nil,
            avgSdnn: restingHr == nil ? nil : 46.0,
            skinTempC: skinTempC
        )
    }

    func testNightlySummaryComputesMeanOfSleepBurstMediansAndFiltersSentinels() {
        let sleepStart = 1_775_444_400 // 23:00 UTC
        let sleepEnd = sleepStart + 8 * 3_600
        let session = makeSleep(start: sleepStart, end: sleepEnd)

        var aux: [V18AuxSample] = []

        // Daytime burst before sleep (must be ignored even though values are in 70...100)
        for offset in 0..<10 {
            aux.append(V18AuxSample(ts: sleepStart - 1_800 + offset, auxByte82: 88))
        }

        // Burst 1 inside sleep: [96, 97, 3 (status), 97, 128 (0x80 sentinel), 98, 72 (single motion dip)]
        // Valid readings = [72, 96, 97, 97, 98] -> median = 97.0 (outlier dip does not drag down burst!)
        let burst1Base = sleepStart + 1_200
        let burst1Raw = [96, 97, 3, 97, 128, 98, 72]
        for (idx, val) in burst1Raw.enumerated() {
            aux.append(V18AuxSample(ts: burst1Base + idx, auxByte82: val))
        }

        // Short noisy burst (< 5 valid samples) 20 minutes later -> must be rejected
        let noisyBase = burst1Base + 1_200
        for (idx, val) in [95, 96, 95, 96].enumerated() {
            aux.append(V18AuxSample(ts: noisyBase + idx, auxByte82: val))
        }

        // Sentinel-only diagnostic burst (`3`, `160`) -> must be rejected
        let statusBase = noisyBase + 1_200
        for idx in 0..<8 {
            aux.append(V18AuxSample(ts: statusBase + idx, auxByte82: idx.isMultiple(of: 2) ? 3 : 160))
        }

        // Burst 2 (20 minutes later, with 2-second gap inside the same burst + duplicate timestamp):
        // Valid readings = [96, 96, 97, 97, 97, 98] -> even-count median = (97 + 97) / 2 = 97.0?
        // Let's use [95, 96, 96, 97, 97, 98] -> median = (96 + 97) / 2 = 96.5!
        let burst2Base = statusBase + 1_200
        let burst2Pairs: [(Int, Int)] = [
            (0, 95),
            (1, 96),
            (3, 96), // 2s gap (`<= windowMaxGapSec`) stays in the same burst
            (4, 97),
            (4, 97), // duplicate timestamp deduplicated cleanly
            (5, 97),
            (6, 98),
        ]
        for (offset, val) in burst2Pairs {
            aux.append(V18AuxSample(ts: burst2Base + offset, auxByte82: val))
        }

        let summary = Spo2Scoring.nightlySummary(sessions: [session], aux: aux)
        XCTAssertNotNil(summary)
        XCTAssertEqual(summary?.windows.count, 2)
        XCTAssertEqual(summary?.windows.first?.medianPct ?? 0, 97.0, accuracy: 0.001)
        XCTAssertEqual(summary?.windows.last?.medianPct ?? 0, 96.5, accuracy: 0.001)
        // Mean of [97.0, 96.5] = 96.75 -> rounded to 0.1% = 96.8%
        XCTAssertEqual(summary?.meanPct ?? 0, 96.8, accuracy: 0.001)
        XCTAssertEqual(summary?.totalValidSamples, 11)
    }

    func testEnrichDailyMetricPopulatesNilSpo2AndPreservesExistingWhoop4OpticalSpo2() {
        let session = makeSleep(start: 1_000, end: 5_000)
        let aux = (0..<6).map { V18AuxSample(ts: 2_000 + $0, auxByte82: 98) }

        let whoop5Daily = makeDaily(day: "2026-04-06", totalSleepMin: 420, restingHr: 55, spo2Pct: nil, respRateBpm: 14.1, steps: 4_120)
        let enriched = Spo2Scoring.enrichDailyMetric(whoop5Daily, sessions: [session], aux: aux)
        XCTAssertEqual(enriched.spo2Pct, 98.0)
        XCTAssertEqual(enriched.restingHr, 55)
        XCTAssertEqual(enriched.respRateBpm, 14.1)
        XCTAssertEqual(enriched.steps, 4_120)

        // WHOOP 4.0 row that already has optical `spo2Pct` must never be overwritten
        let whoop4Daily = makeDaily(day: "2026-04-06", totalSleepMin: 420, restingHr: 55, spo2Pct: 95.4, respRateBpm: 14.1, steps: 0)
        let preserved = Spo2Scoring.enrichDailyMetric(whoop4Daily, sessions: [session], aux: aux)
        XCTAssertEqual(preserved.spo2Pct, 95.4)
    }

    func testResolveDashboardDailyCarriesForwardPriorNightVitalsAfterMidnight() {
        let yesterday = makeDaily(
            day: "2026-04-06",
            totalSleepMin: 445,
            restingHr: 54,
            spo2Pct: 97.2,
            respRateBpm: 13.9,
            skinTempC: 36.4,
            steps: 9_850
        )
        // At 12:15 AM, today's row exists with 45 steps, while tonight's sleep hasn't finished yet
        let afterMidnightToday = makeDaily(
            day: "2026-04-07",
            totalSleepMin: nil,
            restingHr: nil,
            spo2Pct: nil,
            respRateBpm: nil,
            skinTempC: nil,
            steps: 45
        )

        let resolved = Spo2Scoring.resolveDashboardDaily(days: [yesterday, afterMidnightToday], today: "2026-04-07")
        XCTAssertEqual(resolved.today, afterMidnightToday)
        XCTAssertEqual(resolved.overnight, yesterday)
    }

    func testDashboardDoesNotFillAPartialNightWithOlderReadings() {
        let previous = makeDaily(
            day: "2026-04-06", totalSleepMin: 415, restingHr: 56,
            spo2Pct: 97, respRateBpm: 13, skinTempC: 33
        )
        let partial = makeDaily(day: "2026-04-07", totalSleepMin: 95, steps: 30)

        let resolved = Spo2Scoring.resolveDashboardDaily(days: [previous, partial], today: partial.day)

        XCTAssertEqual(resolved.today, partial)
        XCTAssertEqual(resolved.overnight, partial)
    }

    @MainActor
    func testSkippedRecordsDuringSleepKeepTheAffectedWakeDateEvenWithoutAScore() async throws {
        let store = try await WhoopStore.inMemory()
        let yesterday = makeDaily(day: "2026-04-06", totalSleepMin: 420, spo2Pct: 97)
        let today = makeDaily(day: "2026-04-07", steps: 35)
        let midnight = Int(try XCTUnwrap(HealthKitWriter.date(from: today.day)).timeIntervalSince1970)
        let before = midnight + 1_610
        let after = before + 18_618
        _ = try await store.insert(Streams(
            sleepState: [.init(ts: before, state: 2), .init(ts: after, state: 2)],
            v18Aux: [.init(ts: before, recordIndex: 100), .init(ts: after, recordIndex: 18_717)]
        ), deviceId: "whoop-5")

        let days = [yesterday, today]
        let gap = try await Spo2Scoring.incompleteNight(days: days, today: today.day, store: store, deviceId: "whoop-5")
        let resolved = Spo2Scoring.resolveDashboardDaily(days: days, today: today.day, incompleteNight: gap)
        XCTAssertTrue(resolved.incomplete)
        XCTAssertEqual(resolved.overnight?.day, today.day)
        XCTAssertNil(resolved.overnight?.spo2Pct)
        XCTAssertEqual(resolved.today?.steps, 35)
    }

    func testMidnightCarryUsesOneNightEvenWhenThatNightIsIncomplete() {
        let older = makeDaily(day: "2026-04-05", spo2Pct: 97, respRateBpm: 13, skinTempC: 33)
        let yesterday = makeDaily(day: "2026-04-06", totalSleepMin: 395, restingHr: 58)
        let today = makeDaily(day: "2026-04-07", steps: 30)

        let resolved = Spo2Scoring.resolveDashboardDaily(days: [older, yesterday, today], today: today.day)

        XCTAssertEqual(resolved.today, today)
        XCTAssertEqual(resolved.overnight, yesterday)
    }

    func testCachedNightDoesNotSupplyStepsToday() {
        let yesterday = makeDaily(day: "2026-04-06", totalSleepMin: 405, steps: 7500)

        let resolved = Spo2Scoring.resolveDashboardDaily(days: [yesterday], today: "2026-04-07")

        XCTAssertEqual(resolved.overnight, yesterday)
        XCTAssertNil(resolved.today)
    }

    func testSleepEndedGateHoldsOpenNightAndStampsStrictlyBeforeSleepEnd() {
        let utc = TimeZone(secondsFromGMT: 0)!
        // 2026-12-12 23:37:00 UTC -> 2026-12-13 07:37:00 UTC (7:37 AM wake)
        let sleepEnd = 1_797_147_420 // 2026-12-13 07:37:00 UTC
        let sleepStart = sleepEnd - 8 * 3_600

        // 1. Open night: only 3 minutes and 13 minutes of post-sleep HR -> still open (`false`)
        XCTAssertFalse(Spo2Scoring.isSleepEnded(endTs: sleepEnd, newestHeartRateTs: sleepEnd + 180, nowTs: sleepEnd + 180))
        XCTAssertFalse(Spo2Scoring.isSleepEnded(endTs: sleepEnd, newestHeartRateTs: sleepEnd + 780, nowTs: sleepEnd + 780))

        // 2. Sleep ended: >= 20 minutes of post-sleep HR OR >= 2h wall-clock elapsed -> ended (`true`)
        XCTAssertTrue(Spo2Scoring.isSleepEnded(endTs: sleepEnd, newestHeartRateTs: sleepEnd + 1_200, nowTs: sleepEnd + 1_200))
        XCTAssertTrue(Spo2Scoring.isSleepEnded(endTs: sleepEnd, newestHeartRateTs: sleepEnd + 60, nowTs: sleepEnd + 7_200))

        // 3. enrichDailyMetric holds `spo2Pct == nil` while sleep is still open, then populates once sleep ends
        let session = makeSleep(start: sleepStart, end: sleepEnd)
        let aux = (0..<8).map { V18AuxSample(ts: sleepStart + 3_600 + $0, auxByte82: 96) }
        let rawDaily = makeDaily(day: "2026-12-13", totalSleepMin: 480, restingHr: 54, spo2Pct: nil)

        let heldDaily = Spo2Scoring.enrichDailyMetric(
            rawDaily,
            sessions: [session],
            aux: aux,
            newestHeartRateTs: sleepEnd + 300,
            nowTs: sleepEnd + 300
        )
        XCTAssertNil(heldDaily.spo2Pct, "Mid-sleep / waking night must not bake partial SpO2 before sleep ends")

        let completedDaily = Spo2Scoring.enrichDailyMetric(
            rawDaily,
            sessions: [session],
            aux: aux,
            newestHeartRateTs: sleepEnd + 1_200,
            nowTs: sleepEnd + 1_200
        )
        XCTAssertEqual(completedDaily.spo2Pct, 96.0)

        // 4. Sample timestamp must fall on the wake morning (AM) and strictly BEFORE 7:37 AM (`< sleepEnd`)
        guard let sampleTs = Spo2Scoring.sleepCycleSampleTimestamp(
            sessionStartTs: sleepStart,
            sessionEndTs: sleepEnd,
            timeZone: utc
        ) else {
            return XCTFail("Expected valid in-sleep timestamp")
        }
        XCTAssertGreaterThanOrEqual(sampleTs, sleepStart)
        XCTAssertLessThan(sampleTs, sleepEnd)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let wakeDay = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(sleepEnd)))
        XCTAssertGreaterThanOrEqual(sampleTs, Int(wakeDay.timeIntervalSince1970))
        XCTAssertLessThan(sampleTs / 60, sleepEnd / 60)

        // Even an early sleeper (20:00 -> 02:00) stays on the 02:00 wake morning strictly before 02:00
        let earlyWake = 1_797_127_200 // 2026-12-13 02:00:00 UTC
        let earlyStart = earlyWake - 6 * 3_600 // 2026-12-12 20:00:00 UTC
        if let earlyTs = Spo2Scoring.sleepCycleSampleTimestamp(sessionStartTs: earlyStart, sessionEndTs: earlyWake, timeZone: utc) {
            XCTAssertGreaterThanOrEqual(earlyTs, Int(wakeDay.timeIntervalSince1970))
            XCTAssertLessThan(earlyTs / 60, earlyWake / 60)
        } else {
            XCTFail("Expected valid early-wake timestamp")
        }
    }
}
