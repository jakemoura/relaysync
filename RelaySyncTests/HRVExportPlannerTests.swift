import XCTest
import WhoopProtocol
import StrandAnalytics
@testable import RelaySync

final class HRVExportPlannerTests: XCTestCase {

    // Helper: generates synthetic R-R intervals for a 5-min bucket with controllable base RR and jitter.
    private func makeBucket(startTs: Int, baseRRMs: Int, jitterMs: Int, count: Int = 280) -> [RRInterval] {
        var rows: [RRInterval] = []
        rows.reserveCapacity(count)
        var tMs = 0
        for i in 0..<count {
            let delta = (i % 2 == 0) ? jitterMs : -jitterMs
            let rr = max(350, min(1800, baseRRMs + delta))
            rows.append(RRInterval(ts: startTs + tMs / 1000, rrMs: rr))
            tMs += rr
            if tMs >= 295_000 { break }
        }
        return rows
    }

    // Helper: computes raw RMSSD directly from BeatEvent timestamps ignoring `precededByGap`
    // (models worst-case downstream readers like Bevel).
    private func rawSeriesRMSSD(_ events: [HRVExportPlanner.BeatEvent]) -> Double {
        guard events.count >= 3 else { return 0 }
        var rrs: [Double] = []
        for i in 1..<events.count {
            rrs.append((events[i].elapsedSec - events[i - 1].elapsedSec) * 1000.0)
        }
        var sumSq = 0.0
        for i in 1..<rrs.count {
            let d = rrs[i] - rrs[i - 1]
            sumSq += d * d
        }
        return (sumSq / Double(rrs.count - 1)).squareRoot()
    }

    func testMalikFilterDrops500msFillAndMotionSpikesWithoutTimestampHoles() {
        let start = 1_700_000_000
        var rows = makeBucket(startTs: start, baseRRMs: 850, jitterMs: 14, count: 260)
        // Inject 10 WHOOP 500ms rest-fill beats and 6 motion spikes
        for idx in stride(from: 10, to: 160, by: 15) {
            rows[idx] = RRInterval(ts: rows[idx].ts, rrMs: 500)
        }
        for idx in stride(from: 20, to: 140, by: 20) {
            rows[idx] = RRInterval(ts: rows[idx].ts, rrMs: 1450)
        }

        let events = HRVExportPlanner.buildCleanBeatSeries(rows: rows, windowSec: 300)
        XCTAssertGreaterThanOrEqual(events.count, 200)

        // Verify NO synthetic >1.2s holes exist between consecutive BeatEvents
        for i in 1..<events.count {
            let dt = events[i].elapsedSec - events[i - 1].elapsedSec
            XCTAssertLessThan(dt, 1.15, "Rejected beat left a synthetic timestamp hole (\(dt)s)")
            XCTAssertGreaterThan(dt, 0.55)
        }

        // Even if a downstream reader ignores precededByGap, RMSSD must stay near true ~28ms (not 95ms!)
        let downstreamRMSSD = rawSeriesRMSSD(events)
        XCTAssertLessThan(downstreamRMSSD, 36.0, "Expected ~28ms RMSSD, got \(downstreamRMSSD)ms")
        XCTAssertGreaterThan(downstreamRMSSD, 20.0)
    }

    func test60sMedianSDNNResistsRemHRDrift() {
        let start = 1_700_000_000
        // Simulate a 5-min REM window where HR drifts smoothly from 62 bpm (968ms) to 86 bpm (698ms)
        var rows: [RRInterval] = []
        var tMs = 0
        var beatIdx = 0
        while tMs < 295_000 {
            let frac = Double(tMs) / 295_000.0
            let driftRR = 968.0 - 270.0 * frac
            let jitter = (beatIdx % 2 == 0) ? 12.0 : -12.0
            let rr = Int((driftRR + jitter).rounded())
            rows.append(RRInterval(ts: start + tMs / 1000, rrMs: rr))
            tMs += rr
            beatIdx += 1
        }

        let full5MinSDNN = HRVAnalyzer.analyze(rows).sdnn ?? 0
        let sub60SDNN = HRVExportPlanner.compute60sMedianSDNN(rows: rows, bucketStart: start, fallback: full5MinSDNN) ?? 0

        XCTAssertGreaterThan(full5MinSDNN, 65.0, "Full 5-min SDNN should reflect the large REM HR drift")
        XCTAssertLessThan(sub60SDNN, 32.0, "60s median SDNN should reject slow REM HR drift (got \(sub60SDNN)ms)")
    }

    func testCoexistHROnlyNightPrunesToFlatHR30PercentAndPreservesDaytime() {
        let nightStart = 1_700_000_000 // e.g. 11:00 PM
        let nightEnd = nightStart + 8 * 3600 // 7:00 AM (96 five-minute buckets)
        let span = HRVExportPlanner.SleepSpan(start: nightStart, end: nightEnd)

        var buckets: [Int: [RRInterval]] = [:]
        // 30 calm deep-sleep buckets (~30ms RMSSD, steady 64 bpm = 937ms)
        for i in 0..<30 {
            let bStart = nightStart + i * 300
            buckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 937, jitterMs: 15)
        }
        // 66 restless/REM buckets (~85ms RMSSD, faster 76 bpm = 790ms)
        for i in 30..<96 {
            let bStart = nightStart + i * 300
            buckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 790, jitterMs: 42)
        }
        // 12 daytime awake buckets after 7:00 AM
        for i in 0..<12 {
            let bStart = nightEnd + i * 300
            buckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 720, jitterMs: 25)
        }

        // Sparse-deep fallback: deepSpans is EMPTY
        let result = HRVExportPlanner.filterSleepBuckets(
            buckets: buckets,
            sleepSpans: [span],
            deepSpans: [],
            windowSec: 300,
            deepSleepHrvOnly: true
        )

        // ~30% of 96 = 29 sleep buckets kept, 67 dropped
        XCTAssertEqual(result.keptSleepCount, 29)
        XCTAssertEqual(result.droppedSleepCount, 67)

        // All 12 daytime awake buckets MUST survive untouched
        for i in 0..<12 {
            let bStart = nightEnd + i * 300
            XCTAssertNotNil(result.kept[bStart], "Daytime awake bucket \(bStart) should never be pruned")
        }

        // Every kept sleep bucket should come from the calm ~30ms deep-sleep pool
        let keptSleepRMSSDs = result.kept.keys
            .filter { $0 >= nightStart && $0 < nightEnd }
            .compactMap { HRVAnalyzer.analyze(result.kept[$0]!).rmssd }
        let meanSleepRMSSD = keptSleepRMSSDs.reduce(0, +) / Double(keptSleepRMSSDs.count)
        XCTAssertLessThan(meanSleepRMSSD, 38.0, "Kept sleep HRV should match calm ~30ms deep sleep, got \(meanSleepRMSSD)ms")
    }

    func testMidNightRescoreThenWakeExtensionTriggersRePrune() {
        let bedtime = 1_700_000_000
        let midNightSpan = HRVExportPlanner.SleepSpan(start: bedtime, end: bedtime + 3 * 3600 + 45 * 60) // 2:45 AM
        let fullWakeSpan = HRVExportPlanner.SleepSpan(start: bedtime, end: bedtime + 7 * 3600 + 54 * 60) // 6:54 AM

        var pruned: [String: String] = [:]

        // Pass 1: Mid-night rescore at 2:45 AM
        let pass1 = HRVExportPlanner.nightsNeedingPrune(sleepSpans: [midNightSpan], alreadyPruned: pruned)
        XCTAssertEqual(pass1.count, 1)
        pruned[pass1[0].key] = pass1[0].filter

        // Pass 2: Same 2:45 AM bounds -> no redundant re-prune
        let pass2 = HRVExportPlanner.nightsNeedingPrune(sleepSpans: [midNightSpan], alreadyPruned: pruned)
        XCTAssertEqual(pass2.count, 0)

        // Pass 3: User wakes at 6:54 AM, sleep extends -> MUST trigger re-prune!
        let pass3 = HRVExportPlanner.nightsNeedingPrune(sleepSpans: [fullWakeSpan], alreadyPruned: pruned)
        XCTAssertEqual(pass3.count, 1, "Extending sleep from 2:45 AM to 6:54 AM must re-prune the full night")
    }

    func testExplicitDeepStagesKeepOnlyDeepBuckets() {
        let nightStart = 1_700_000_000
        let nightEnd = nightStart + 4 * 3600
        let span = HRVExportPlanner.SleepSpan(start: nightStart, end: nightEnd)
        let deepSpan = HRVExportPlanner.SleepSpan(start: nightStart + 3600, end: nightStart + 2 * 3600) // 1h deep

        var buckets: [Int: [RRInterval]] = [:]
        for i in 0..<48 {
            let bStart = nightStart + i * 300
            buckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 850, jitterMs: 16)
        }

        let result = HRVExportPlanner.filterSleepBuckets(
            buckets: buckets,
            sleepSpans: [span],
            deepSpans: [deepSpan],
            windowSec: 300,
            deepSleepHrvOnly: true
        )

        XCTAssertEqual(result.keptSleepCount, 12) // 1 hour / 5 min = 12 buckets
        XCTAssertEqual(result.droppedSleepCount, 36)
    }

    func testDeepSleepFilterOffKeepsAllSleepBuckets() {
        let nightStart = 1_700_000_000
        let nightEnd = nightStart + 2 * 3600
        let span = HRVExportPlanner.SleepSpan(start: nightStart, end: nightEnd)

        var buckets: [Int: [RRInterval]] = [:]
        for i in 0..<24 {
            let bStart = nightStart + i * 300
            buckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 850, jitterMs: 20)
        }

        let result = HRVExportPlanner.filterSleepBuckets(
            buckets: buckets,
            sleepSpans: [span],
            deepSpans: [],
            windowSec: 300,
            deepSleepHrvOnly: false
        )

        XCTAssertEqual(result.kept.count, 24)
        XCTAssertTrue(result.droppedKeys.isEmpty)
    }

    func testSparseDeepSleepUnder20MinFallsBackToFlatHR30Percent() {
        let nightStart = 1_700_000_000
        let nightEnd = nightStart + 8 * 3600 // 96 buckets
        let span = HRVExportPlanner.SleepSpan(start: nightStart, end: nightEnd)
        // Reproduces sparse deep staging (<20 min): SleepStager only tagged 9 min of Deep sleep (1 bucket)
        let tinyDeepSpan = HRVExportPlanner.SleepSpan(start: nightStart + 9000, end: nightStart + 9540)

        var buckets: [Int: [RRInterval]] = [:]
        for i in 0..<30 {
            let bStart = nightStart + i * 300
            buckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 940, jitterMs: 14)
        }
        for i in 30..<96 {
            let bStart = nightStart + i * 300
            buckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 780, jitterMs: 42)
        }

        let result = HRVExportPlanner.filterSleepBuckets(
            buckets: buckets,
            sleepSpans: [span],
            deepSpans: [tinyDeepSpan],
            windowSec: 300,
            deepSleepHrvOnly: true
        )

        // Must NOT pin the entire night to 1 tiny Deep bucket; must fall back to flattest-HR 30% (29 buckets)
        XCTAssertEqual(result.keptSleepCount, 29)
        XCTAssertEqual(result.droppedSleepCount, 67)
    }

    func testFullInteriorDeepStagesExcludeBoundaryTransitionBuckets() {
        let nightStart = 1_700_000_000
        let nightEnd = nightStart + 4 * 3600
        let span = HRVExportPlanner.SleepSpan(start: nightStart, end: nightEnd)
        // Deep block starts 120s into bucket 12 and ends 180s into bucket 17:
        // buckets 13, 14, 15, 16 are fully interior (4 buckets = 20 min);
        // buckets 12 and 17 straddle transitions (their midpoint is inside, but half the bucket is outside).
        let deepSpan = HRVExportPlanner.SleepSpan(
            start: nightStart + 12 * 300 + 120,
            end: nightStart + 17 * 300 + 180
        )

        var buckets: [Int: [RRInterval]] = [:]
        for i in 0..<48 {
            let bStart = nightStart + i * 300
            let isBoundary = (i == 12 || i == 17)
            buckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 880, jitterMs: isBoundary ? 46 : 16)
        }

        let result = HRVExportPlanner.filterSleepBuckets(
            buckets: buckets,
            sleepSpans: [span],
            deepSpans: [deepSpan],
            windowSec: 300,
            deepSleepHrvOnly: true
        )

        XCTAssertEqual(result.keptSleepCount, 4)
        XCTAssertNil(result.kept[nightStart + 12 * 300], "Leading transition bucket should be excluded")
        XCTAssertNil(result.kept[nightStart + 17 * 300], "Trailing transition bucket should be excluded")
        for i in 13...16 {
            XCTAssertNotNil(result.kept[nightStart + i * 300], "Interior deep bucket \(i) should be kept")
        }
    }

    func testUpperTailArousalSpikeTrimmedWhilePreservingHighHRVNights() {
        let nightStart = 1_700_000_000
        let nightEnd = nightStart + 4 * 3600
        let span = HRVExportPlanner.SleepSpan(start: nightStart, end: nightEnd)
        let deepSpan = HRVExportPlanner.SleepSpan(start: nightStart + 3600, end: nightStart + 2 * 3600) // 12 deep buckets

        var buckets: [Int: [RRInterval]] = [:]
        for i in 0..<48 {
            let bStart = nightStart + i * 300
            // 10 steady ~35ms deep buckets (jitter 35 -> ~35ms SDNN), plus 2 cycle-end arousal spikes (~50ms)
            let isSpike = (i == 22 || i == 23)
            buckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 870, jitterMs: isSpike ? 52 : 35)
        }

        let result = HRVExportPlanner.filterSleepBuckets(
            buckets: buckets,
            sleepSpans: [span],
            deepSpans: [deepSpan],
            windowSec: 300,
            deepSleepHrvOnly: true
        )

        XCTAssertEqual(result.keptSleepCount, 10, "2 upper-tail arousal spikes should be trimmed")
        XCTAssertNil(result.kept[nightStart + 22 * 300])
        XCTAssertNil(result.kept[nightStart + 23 * 300])

        // Scale invariance: a genuinely high-HRV night (~85ms across all 12 deep buckets) keeps all 12!
        var highBuckets: [Int: [RRInterval]] = [:]
        for i in 0..<48 {
            let bStart = nightStart + i * 300
            highBuckets[bStart] = makeBucket(startTs: bStart, baseRRMs: 1020, jitterMs: 85)
        }
        let highResult = HRVExportPlanner.filterSleepBuckets(
            buckets: highBuckets,
            sleepSpans: [span],
            deepSpans: [deepSpan],
            windowSec: 300,
            deepSleepHrvOnly: true
        )
        XCTAssertEqual(highResult.keptSleepCount, 12, "Scale-invariant spike trimmer must keep genuinely high-HRV nights intact")
    }

    func testConsecutive500msRestFillBurstRejectedInBothBeatSeriesAndSDNN() {
        let start = 1_700_000_000
        var rows = makeBucket(startTs: start, baseRRMs: 880, jitterMs: 13, count: 260)
        // Inject a burst of 6 consecutive WHOOP 5.0 500ms rest-fill beats (which fools a 5-beat local median!)
        for idx in 80..<86 {
            rows[idx] = RRInterval(ts: rows[idx].ts, rrMs: 500)
        }

        let events = HRVExportPlanner.buildCleanBeatSeries(rows: rows, windowSec: 300)
        let rmssd = rawSeriesRMSSD(events)
        XCTAssertLessThan(rmssd, 34.0, "Consecutive 500ms fill burst inflated beat-series RMSSD to \(rmssd)ms")

        let sdnn = HRVExportPlanner.compute60sMedianSDNN(rows: rows, bucketStart: start, fallback: nil) ?? 0
        XCTAssertLessThan(sdnn, 25.0, "Consecutive 500ms fill burst inflated 60s SDNN to \(sdnn)ms")

        let cleanRMSSD = HRVExportPlanner.computeCleanRMSSD(rows: rows) ?? 0
        XCTAssertLessThan(cleanRMSSD, 34.0, "Consecutive 500ms fill burst inflated clean RMSSD to \(cleanRMSSD)ms")
        XCTAssertGreaterThan(cleanRMSSD, 20.0, "Expected ~26ms clean RMSSD, got \(cleanRMSSD)ms")
    }

    func testRecoveryRMSSDRejectsWindowsWithMoreThanTwentyPercentRestFill() throws {
        var rows = makeBucket(startTs: 1_700_000_000, baseRRMs: 900, jitterMs: 15, count: 250)
        for index in 90..<140 {
            rows[index] = RRInterval(ts: rows[index].ts, rrMs: 500)
        }
        XCTAssertEqual(try XCTUnwrap(HRVExportPlanner.computeCleanRMSSD(rows: rows)), 30, accuracy: 0.01)

        rows[140] = RRInterval(ts: rows[140].ts, rrMs: 500)
        XCTAssertNil(HRVExportPlanner.computeCleanRMSSD(rows: rows))
    }
}
