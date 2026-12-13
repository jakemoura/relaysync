import XCTest
import WhoopProtocol
import WhoopStore
@testable import RelaySync

/// Deterministic tests for the Free-Apple-ID Apple Shortcuts Bridge (`ShortcutHealthExporter`):
/// - Exact JSON schema & local-timezone formatting (`yyyy-MM-dd HH:mm`)
/// - 1-minute HR buckets (`hrBucketSeconds = 60`), 15-minute clean RMSSD/SDNN HRV, and u16-wraparound step deltas
/// - Trailing HR watermark advancement (`latestMinute + 60`) so late-offloaded strap flash minutes are never skipped
/// - 24-hour cold-start / pending-merge HR cap (`<= 1,440` samples) so Apple Shortcuts never stalls, while keeping 7-day vitals
/// - Seamless upgrade from legacy `windowWatermark` when `hrWatermark == 0`
/// - WHOOP 4.0 omits steps while preserving HR, HRV, overnight vitals, and sleep stages
/// - Watermark advances ONLY after a successful atomic file write
/// - Anti-duplicate empty-flush when "When Bevel is Opened" triggers repeatedly with no new data
final class ShortcutHealthExporterTests: XCTestCase {

    private final class FakeExportSource: ShortcutHealthExportSource, @unchecked Sendable {
        var hr: [HRBucket] = []
        var rr: [RRInterval] = []
        var steps: [StepSample] = []
        var dailies: [DailyMetric] = []
        var sleeps: [CachedSleepSession] = []
        var v18Aux: [V18AuxSample] = []
        var shouldThrowReadError = false
        var lastRequestedHrBucketSeconds: Int?

        struct ReadBoom: Error {}

        func hrBuckets(deviceId: String, from: Int, to: Int, bucketSeconds: Int) async throws -> [HRBucket] {
            if shouldThrowReadError { throw ReadBoom() }
            lastRequestedHrBucketSeconds = bucketSeconds
            let bucket = max(1, bucketSeconds)
            var grouped: [Int: [HRBucket]] = [:]
            // Mirror WhoopStore.hrBuckets SQL (`ts >= from AND ts <= to`, `GROUP BY ts / bucketSeconds`)
            for row in hr where row.ts >= from && row.ts <= to {
                let b = (row.ts / bucket) * bucket
                grouped[b, default: []].append(row)
            }
            return grouped.keys.sorted().compactMap { b -> HRBucket? in
                guard let rows = grouped[b], !rows.isEmpty else { return nil }
                let avg = rows.map(\.bpm).reduce(0, +) / Double(rows.count)
                let minB = rows.map(\.minBpm).min() ?? avg
                let maxB = rows.map(\.maxBpm).max() ?? avg
                let minC = rows.map(\.conf).min() ?? 1.0
                return HRBucket(ts: b, bpm: avg, minBpm: minB, maxBpm: maxB, conf: minC)
            }
        }

        func rrIntervals(deviceId: String, from: Int, to: Int, limit: Int) async throws -> [RRInterval] {
            if shouldThrowReadError { throw ReadBoom() }
            return rr.filter { $0.ts >= from && $0.ts < to }
        }

        func stepSamples(deviceId: String, from: Int, to: Int, limit: Int) async throws -> [StepSample] {
            if shouldThrowReadError { throw ReadBoom() }
            return steps.filter { $0.ts >= from && $0.ts < to }
        }

        func dailyMetrics(deviceId: String, from: String, to: String) async throws -> [DailyMetric] {
            if shouldThrowReadError { throw ReadBoom() }
            return dailies.filter { $0.day >= from && $0.day <= to }
        }

        func sleepSessions(deviceId: String, from: Int, to: Int, limit: Int) async throws -> [CachedSleepSession] {
            if shouldThrowReadError { throw ReadBoom() }
            return sleeps.filter { $0.endTs >= from && $0.startTs <= to }
        }

        func v18AuxSamples(deviceId: String, from: Int, to: Int, limit: Int) async throws -> [V18AuxSample] {
            if shouldThrowReadError { throw ReadBoom() }
            return v18Aux.filter { $0.ts >= from && $0.ts <= to }
        }
    }

    private var tempDir: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let utc = TimeZone(secondsFromGMT: 0)!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("relaysync-shortcut-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "relaysync.shortcut.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    private func makeCleanRR(startTs: Int, count: Int, baseMs: Int = 900, deltaMs: Int = 20) -> [RRInterval] {
        (0..<count).map { i in
            let rr = i.isMultiple(of: 2) ? baseMs : (baseMs + deltaMs)
            return RRInterval(ts: startTs + i, rrMs: rr, srcChannel: .whoop5Standard)
        }
    }

    private func makeDaily(
        day: String,
        rhr: Int? = 58,
        spo2: Double? = 97.4,
        resp: Double? = 14.2,
        skinTempC: Double? = 36.6
    ) -> DailyMetric {
        DailyMetric(
            day: day,
            totalSleepMin: 450,
            efficiency: 92,
            deepMin: 90,
            remMin: 110,
            lightMin: 250,
            disturbances: 2,
            restingHr: rhr,
            avgHrv: 42.0,
            recovery: 78,
            strain: 10.5,
            exerciseCount: 0,
            spo2Pct: spo2,
            skinTempDevC: 0.1,
            respRateBpm: resp,
            steps: 6400,
            activeKcalEst: 420,
            spo2Red: nil,
            spo2Ir: nil,
            avgSdnn: 45.0,
            skinTempC: skinTempC
        )
    }

    // MARK: - 1. 1-Minute Heart Rate + 15-Minute HRV/Steps Aggregation & WHOOP 4.0 Step Omission

    func testMinuteHeartRateAndFifteenMinuteHRVAndStepsAggregation() async throws {
        // Real-world repro: 9 consecutive 1-minute readings (114, 106, 85, 84, 82, 81, 80, 80, 80)
        // inside a single 15-minute block must emit 9 individual 1-minute samples rather than
        // collapsing into a single 88 bpm average at the 15-minute floor.
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        let bpms: [Double] = [114, 106, 85, 84, 82, 81, 80, 80, 80]
        let source = FakeExportSource()
        source.hr = bpms.enumerated().map { offset, bpm in
            let ts = baseTs + (4 + offset) * 60
            return HRBucket(ts: ts, bpm: bpm, minBpm: bpm, maxBpm: bpm)
        }
        // Also add an in-progress sample at the exact minute boundary `nowMinute` (baseTs + 960);
        // WhoopStore.hrBuckets includes `ts <= to`, so the exporter must exclude `ts == hrCompleteEnd`.
        source.hr.append(HRBucket(ts: baseTs + 960, bpm: 130, minBpm: 130, maxBpm: 130))
        source.rr = makeCleanRR(startTs: baseTs + 10, count: 40, baseMs: 900, deltaMs: 24)
        // u16 wraparound: 65530 -> 10 = +16 steps; bogus jump 10 -> 50000 ignored
        source.steps = [
            StepSample(ts: baseTs + 10, counter: 65_530),
            StepSample(ts: baseTs + 200, counter: 10),
            StepSample(ts: baseTs + 400, counter: 50_000),
        ]

        let exported = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 975)), // 16m15s -> hrCompleteEnd = baseTs + 960
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: true
        )
        XCTAssertEqual(source.lastRequestedHrBucketSeconds, 60)
        XCTAssertEqual(exported.payload.heartRate.map(\.value), bpms)
        XCTAssertEqual(
            exported.payload.heartRate.first?.date,
            ShortcutHealthExporter.formatLocalTimestamp(baseTs + 4 * 60, timeZone: utc)
        )
        XCTAssertEqual(
            exported.payload.heartRate.last?.date,
            ShortcutHealthExporter.formatLocalTimestamp(baseTs + 12 * 60, timeZone: utc)
        )
        XCTAssertEqual(exported.payload.hrv.count, 1)
        XCTAssertEqual(exported.payload.hrv[0].value, 24.0, accuracy: 0.5)
        XCTAssertEqual(exported.payload.steps.count, 1)
        XCTAssertEqual(exported.payload.steps[0].value, 16.0)

        // Sub-minute buckets within the same minute average cleanly to 1 sample, and WHOOP 4.0 omits steps
        let hrMinute = ShortcutHealthExporter.aggregateHeartRateMinutes(
            hr: [
                HRBucket(ts: baseTs + 65, bpm: 60, minBpm: 58, maxBpm: 62),
                HRBucket(ts: baseTs + 95, bpm: 64, minBpm: 61, maxBpm: 66),
            ],
            from: baseTs,
            to: baseTs + 180,
            timeZone: utc
        )
        XCTAssertEqual(hrMinute.samples.count, 1)
        XCTAssertEqual(hrMinute.samples[0].value, 62.0)
        XCTAssertEqual(hrMinute.latestMinuteStart, baseTs + 60)

        let w4 = ShortcutHealthExporter.aggregateWindows(
            rr: source.rr,
            steps: source.steps,
            from: baseTs,
            to: baseTs + 900,
            exportHrvAsRmssd: true,
            supportsSteps: false,
            timeZone: utc
        )
        XCTAssertEqual(w4.hrv.count, 1)
        XCTAssertTrue(w4.steps.isEmpty, "WHOOP 4.0 must not emit steps")
    }

    // MARK: - 2. Pending File Preservation (No 60s Self-Wipe) & AppIntent Consume-Flush

    func testLiveTimerExportPreservesPendingFileInsteadOfSelfWiping() async throws {
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        let now = Date(timeIntervalSince1970: TimeInterval(baseTs + 930)) // 30s past window close
        let source = FakeExportSource()
        source.hr = [HRBucket(ts: baseTs + 60, bpm: 84, minBpm: 80, maxBpm: 88)]
        source.rr = makeCleanRR(startTs: baseTs + 20, count: 40, baseMs: 880, deltaMs: 30)

        // First live-timer export writes the completed window to relaysync_sync.json
        let first = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: now,
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: false
        )
        XCTAssertTrue(first.payload.hasNewData)
        XCTAssertEqual(first.payload.heartRate.count, 1)
        XCTAssertEqual(first.payload.hrv.count, 1)

        // 60 seconds later, flushLiveToHealth / syncNow / Run Shortcut runs with 0 new windows
        let sixtySecondsLater = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 990)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: false
        )
        XCTAssertTrue(sixtySecondsLater.payload.hasNewData)
        XCTAssertEqual(sixtySecondsLater.payload.heartRate.count, 1)
        XCTAssertEqual(sixtySecondsLater.payload.heartRate[0].value, 84.0)
        XCTAssertEqual(sixtySecondsLater.payload.hrv.count, 1)

        // On-disk relaysync_sync.json MUST still contain the unconsumed batch
        let diskData = try Data(contentsOf: sixtySecondsLater.fileURL)
        let decoded = try JSONDecoder().decode(ShortcutHealthExportPayload.self, from: diskData)
        XCTAssertTrue(decoded.hasNewData)
        XCTAssertEqual(decoded.heartRate.count, 1)
        XCTAssertEqual(decoded.hrv.count, 1)
    }

    func testRepeatedExportWithNoNewDataFlushesEmptyPayloadSoShortcutNeverDuplicates() async throws {
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        let now = Date(timeIntervalSince1970: TimeInterval(baseTs + 1_000)) // completeEnd = baseTs + 900
        let source = FakeExportSource()
        source.hr = [HRBucket(ts: baseTs + 60, bpm: 65, minBpm: 65, maxBpm: 65)]
        source.rr = makeCleanRR(startTs: baseTs + 20, count: 40, baseMs: 880, deltaMs: 30)

        // App-side staging writes to relaysync_sync.json first
        _ = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: now,
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: false
        )

        // AppIntent export (e.g. first time Bevel opens) consumes pending + flushes file empty
        let first = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 1_060)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: true
        )
        XCTAssertTrue(first.payload.hasNewData)
        XCTAssertEqual(first.payload.heartRate.count, 1)
        XCTAssertEqual(first.payload.hrv.count, 1)
        XCTAssertEqual(defaults.integer(forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5")), baseTs + 900)

        // Second AppIntent export 2 minutes later (Bevel opened again, no new completed 15-min window)
        let second = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 1_120)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: true
        )
        XCTAssertFalse(second.payload.hasNewData)
        XCTAssertEqual(second.payload.sampleCount, 0)
        XCTAssertTrue(second.payload.heartRate.isEmpty)
        XCTAssertTrue(second.payload.hrv.isEmpty)

        // On-disk drop file MUST ALSO be flushed empty after AppIntent consumption
        let diskData = try Data(contentsOf: second.fileURL)
        let decoded = try JSONDecoder().decode(ShortcutHealthExportPayload.self, from: diskData)
        XCTAssertFalse(decoded.hasNewData)
        XCTAssertTrue(decoded.heartRate.isEmpty)
    }

    // MARK: - 3. Incremental Export Merges Unconsumed Windows & Consumes Cleanly

    func testEmptyFirstExportDoesNotSkipHistoryThatArrivesLater() async throws {
        let window = ShortcutHealthExporter.windowSeconds
        let start = 1_797_000_000 / window * window
        let now = Date(timeIntervalSince1970: TimeInterval(start + window + 60))
        let source = FakeExportSource()

        func export() async throws -> ShortcutHealthExporter.ExportResult {
            try await ShortcutHealthExporter.export(
                source: source,
                deviceId: "whoop-5",
                computedDeviceId: "whoop-5-noop",
                family: .whoop5,
                now: now,
                defaults: defaults,
                directory: tempDir,
                timeZone: utc
            )
        }

        let first = try await export()
        XCTAssertEqual(first.payload.sampleCount, 0)
        XCTAssertNil(first.newHrWatermark)
        XCTAssertNil(first.newWindowWatermark)
        XCTAssertEqual(first.diagnostics.heartRateBuckets, 0)
        XCTAssertFalse(first.diagnostics.hadWatermark)

        source.hr = [HRBucket(ts: start + 60, bpm: 65, minBpm: 65, maxBpm: 65)]
        let second = try await export()
        let onDisk = try JSONDecoder().decode(ShortcutHealthExportPayload.self, from: Data(contentsOf: second.fileURL))
        XCTAssertEqual(onDisk.heartRate.count, 1)
        XCTAssertEqual(second.newHrWatermark, start + 120)
        XCTAssertNil(second.newWindowWatermark, "Un-offloaded RR/steps window watermark must not advance on HR-only data")
        XCTAssertEqual(second.diagnostics.heartRateBuckets, 1)
        XCTAssertFalse(second.diagnostics.hadWatermark)
        XCTAssertGreaterThan(second.diagnostics.eligibleWindows, 0)
    }

    func testTrailingHeartRateWatermarkPreservesLateOffloadedMinutes() async throws {
        // Suppose it is 23:35:40, but strap flash has only offloaded HR through 23:27 so far
        // (minutes 23:28..23:34 are still on the strap awaiting the next 10-minute BLE offload).
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        let source = FakeExportSource()
        source.hr = [
            HRBucket(ts: baseTs + 11 * 60, bpm: 80, minBpm: 80, maxBpm: 80),
            HRBucket(ts: baseTs + 12 * 60, bpm: 81, minBpm: 81, maxBpm: 81),
        ]

        let first = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 20 * 60 + 40)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: true
        )
        XCTAssertEqual(first.payload.heartRate.map(\.value), [80.0, 81.0])
        // Watermark MUST stop at `latestMinute + 60` (13m), NOT `hrCompleteEnd` (20m),
        // so late-offloaded minutes 13m..19m are picked up on the next run!
        XCTAssertEqual(first.newHrWatermark, baseTs + 13 * 60)

        // Strap offloads the missing minutes 13m, 14m, 19m, and 20m completes two minutes later
        source.hr.append(contentsOf: [
            HRBucket(ts: baseTs + 13 * 60, bpm: 78, minBpm: 78, maxBpm: 78),
            HRBucket(ts: baseTs + 14 * 60, bpm: 76, minBpm: 76, maxBpm: 76),
            HRBucket(ts: baseTs + 19 * 60, bpm: 74, minBpm: 74, maxBpm: 74),
            HRBucket(ts: baseTs + 20 * 60, bpm: 72, minBpm: 72, maxBpm: 72),
        ])
        let second = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 22 * 60 + 10)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: true
        )
        XCTAssertEqual(second.payload.heartRate.map(\.value), [78.0, 76.0, 74.0, 72.0])
        XCTAssertEqual(second.newHrWatermark, baseTs + 21 * 60)
    }

    func testColdStartAndPendingMergeCapHeartRateTo24HoursWhileKeeping7DayVitals() async throws {
        let nowTs = 1_797_200_000 - (1_797_200_000 % 900) + 120
        let fiveDaysAgoTs = nowTs - 5 * 86_400
        let twentyFiveHoursAgoTs = nowTs - 25 * 3600
        let twoHoursAgoTs = nowTs - 2 * 3600
        let fiveDaysAgoStr = ShortcutHealthExporter.formatDayString(
            Date(timeIntervalSince1970: TimeInterval(fiveDaysAgoTs)),
            timeZone: utc
        )

        let source = FakeExportSource()
        source.hr = [
            HRBucket(ts: fiveDaysAgoTs, bpm: 59, minBpm: 59, maxBpm: 59),
            HRBucket(ts: twentyFiveHoursAgoTs, bpm: 63, minBpm: 63, maxBpm: 63),
            HRBucket(ts: twoHoursAgoTs, bpm: 71, minBpm: 71, maxBpm: 71),
        ]
        source.dailies = [makeDaily(day: fiveDaysAgoStr, rhr: 54, spo2: 98.0, resp: 14.0, skinTempC: nil)]

        let coldStart = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(nowTs + 30)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: false
        )
        // Cold-start HR is capped to 24h (<= 1,440 samples) so Shortcuts never times out,
        // while 5-day-old overnight vitals still backfill cleanly within the 7-day window.
        XCTAssertEqual(coldStart.payload.heartRate.map(\.value), [71.0])
        XCTAssertEqual(coldStart.payload.restingHr.map(\.value), [54.0])

        // 23 hours later (`twoHoursAgoTs` is now 25h old), an unconsumed pending file trims >24h HR
        // when consumed while still preserving the 6-day-old `resting_hr` sample.
        let laterTs = nowTs + 23 * 3600
        source.hr.append(HRBucket(ts: laterTs - 60, bpm: 79, minBpm: 79, maxBpm: 79))
        let mergedConsume = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(laterTs + 20)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: true
        )
        XCTAssertEqual(mergedConsume.payload.heartRate.map(\.value), [79.0])
        XCTAssertEqual(mergedConsume.payload.restingHr.map(\.value), [54.0])
    }

    func testUpgradeSeedsHrWatermarkFromExistingWindowWatermarkAndResetClearsBoth() async throws {
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        // Simulate existing install upgrading with windowWatermark already at `baseTs + 900` and hrWatermark unset (0)
        defaults.set(baseTs + 900, forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5"))

        let source = FakeExportSource()
        source.hr = [
            HRBucket(ts: baseTs + 300, bpm: 66, minBpm: 66, maxBpm: 66),   // pre-upgrade (already exported as 15m)
            HRBucket(ts: baseTs + 960, bpm: 88, minBpm: 88, maxBpm: 88),   // post-upgrade minute 1
            HRBucket(ts: baseTs + 1020, bpm: 92, minBpm: 92, maxBpm: 92),  // post-upgrade minute 2
        ]

        let upgraded = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 1100)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: true
        )
        XCTAssertEqual(upgraded.payload.heartRate.map(\.value), [88.0, 92.0])
        XCTAssertEqual(
            defaults.integer(forKey: ShortcutHealthExporter.hrWatermarkKey(deviceId: "whoop-5")),
            baseTs + 1080
        )

        ShortcutHealthExporter.resetWatermarks(deviceId: "whoop-5", defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: ShortcutHealthExporter.hrWatermarkKey(deviceId: "whoop-5")), 0)
        XCTAssertEqual(defaults.integer(forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5")), 0)
    }

    func testSecondExportContainsOnlyNewWindowAfterConsumeAndMergesWhenUnconsumed() async throws {
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        let source = FakeExportSource()
        source.hr = [
            HRBucket(ts: baseTs + 60, bpm: 60, minBpm: 60, maxBpm: 60),
            HRBucket(ts: baseTs + 960, bpm: 74, minBpm: 74, maxBpm: 74),
        ]

        // Window 1 staged (unconsumed)
        _ = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 950)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: false
        )

        // Window 2 staged while window 1 is still unconsumed -> both preserved on disk
        let merged = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 1_850)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: false
        )
        XCTAssertTrue(merged.payload.hasNewData)
        XCTAssertEqual(merged.payload.heartRate.map(\.value), [60.0, 74.0])

        // AppIntent consumes both and flushes disk empty
        let consumed = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 1_860)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: true
        )
        XCTAssertEqual(consumed.payload.heartRate.map(\.value), [60.0, 74.0])

        // Window 3 after consume contains ONLY window 3
        source.hr.append(HRBucket(ts: baseTs + 1_860, bpm: 81, minBpm: 81, maxBpm: 81))
        let third = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 2_750)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            consumePendingFile: true
        )
        XCTAssertEqual(third.payload.heartRate.map(\.value), [81.0])
    }

    // MARK: - 4. Watermark Does Not Advance on Write or Read Failure

    func testFailedWriteLeavesWatermarkUnchanged() async {
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        let source = FakeExportSource()
        source.hr = [HRBucket(ts: baseTs + 60, bpm: 62, minBpm: 62, maxBpm: 62)]

        let missingDir = tempDir.appendingPathComponent("does-not-exist", isDirectory: true)
        do {
            _ = try await ShortcutHealthExporter.export(
                source: source,
                deviceId: "whoop-5",
                computedDeviceId: "whoop-5-noop",
                family: .whoop5,
                now: Date(timeIntervalSince1970: TimeInterval(baseTs + 1_000)),
                defaults: defaults,
                directory: missingDir,
                timeZone: utc
            )
            XCTFail("Expected atomic write into missing directory to throw")
        } catch {
            XCTAssertEqual(
                defaults.integer(forKey: ShortcutHealthExporter.hrWatermarkKey(deviceId: "whoop-5")),
                0,
                "HR watermark must never advance when file write fails"
            )
            XCTAssertEqual(
                defaults.integer(forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5")),
                0,
                "Window watermark must never advance when file write fails"
            )
        }
    }

    // MARK: - 5. Overnight Vitals, Optional Skin Temp & Sleep Stages Dedup + Extension

    func testOvernightVitalsAndSleepStagesExportOnceAndReexportIfSleepExtends() async throws {
        // 2026-12-12 07:00 UTC
        let wakeTs = 1_797_058_800
        let sleepStart = wakeTs - 8 * 3600
        let stages = """
        [
          {"start": \(sleepStart), "end": \(sleepStart + 3600), "stage": "light"},
          {"start": \(sleepStart + 3600), "end": \(sleepStart + 7200), "stage": "deep"},
          {"start": \(sleepStart + 7200), "end": \(sleepStart + 10800), "stage": "rem"}
        ]
        """
        let dayStr = ShortcutHealthExporter.formatDayString(Date(timeIntervalSince1970: TimeInterval(wakeTs)), timeZone: utc)

        let source = FakeExportSource()
        source.dailies = [makeDaily(day: dayStr, rhr: 56, spo2: 97.6, resp: 13.8, skinTempC: 36.5)]
        source.sleeps = [CachedSleepSession(startTs: sleepStart, endTs: wakeTs, efficiency: 93, restingHr: 56, avgHrv: 42, stagesJSON: stages)]

        let first = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 600)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeBodyTemp: true,
            includeSleep: true,
            consumePendingFile: true
        )

        XCTAssertTrue(first.payload.hasNewData)
        XCTAssertEqual(first.payload.restingHr.first?.value, 56)
        XCTAssertEqual(first.payload.spo2.first?.value, 97.6)
        XCTAssertEqual(first.payload.respiratoryRate.first?.value, 13.8)
        XCTAssertEqual(first.payload.bodyTempF.first?.value ?? 0, 97.7, accuracy: 0.1)
        XCTAssertEqual(first.payload.sleep.map(\.stage), ["In Bed", "Asleep Core", "Asleep Deep", "Asleep REM"])

        // Repeat with unchanged night -> deduped (empty)
        let repeatRun = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 700)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeBodyTemp: true,
            includeSleep: true,
            consumePendingFile: true
        )
        XCTAssertFalse(repeatRun.payload.hasNewData)
        XCTAssertTrue(repeatRun.payload.sleep.isEmpty)

        // Sleep extends by 30 min -> signature changes -> re-exported cleanly
        source.sleeps = [CachedSleepSession(startTs: sleepStart, endTs: wakeTs + 1800, efficiency: 94, restingHr: 56, avgHrv: 42, stagesJSON: stages)]
        let extended = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 2400)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeBodyTemp: true,
            includeSleep: true,
            consumePendingFile: true
        )
        XCTAssertTrue(extended.payload.hasNewData)
        XCTAssertFalse(extended.payload.sleep.isEmpty)
    }

    func testUpgradeNewlyScoredSpo2AndIncludeSpo2ToggleDoNotDuplicateSleepOrOtherVitals() async throws {
        let wakeTs = 1_797_058_800
        let sleepStart = wakeTs - 8 * 3600
        let stages = """
        [
          {"start": \(sleepStart), "end": \(sleepStart + 3600), "stage": "light"},
          {"start": \(sleepStart + 3600), "end": \(wakeTs), "stage": "deep"}
        ]
        """
        let dayStr = ShortcutHealthExporter.formatDayString(Date(timeIntervalSince1970: TimeInterval(wakeTs)), timeZone: utc)

        let source = FakeExportSource()
        // Build 29 state: sleep + RHR + respiratory rate already exported when `spo2Pct` was nil
        source.dailies = [makeDaily(day: dayStr, rhr: 56, spo2: nil, resp: 13.8, skinTempC: nil)]
        source.sleeps = [CachedSleepSession(startTs: sleepStart, endTs: wakeTs, efficiency: 93, restingHr: 56, avgHrv: 42, stagesJSON: stages)]

        let preUpgrade = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 600)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: true,
            consumePendingFile: true
        )
        XCTAssertEqual(preUpgrade.payload.restingHr.count, 1)
        XCTAssertTrue(preUpgrade.payload.spo2.isEmpty)
        XCTAssertEqual(preUpgrade.payload.respiratoryRate.count, 1)
        XCTAssertEqual(preUpgrade.payload.sleep.count, 3)

        // Build 30 scores `spo2Pct = 97.4` on the existing sleep session:
        // ONLY `spo2` should emit — Sleep, Resting HR, and Respiratory Rate must NOT duplicate!
        source.dailies = [makeDaily(day: dayStr, rhr: 56, spo2: 97.4, resp: 13.8, skinTempC: nil)]

        // When `includeSpo2: false`, nothing new should emit
        let disabledSpo2 = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 660)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: false,
            includeSleep: true,
            consumePendingFile: true
        )
        XCTAssertFalse(disabledSpo2.payload.hasNewData)
        XCTAssertTrue(disabledSpo2.payload.spo2.isEmpty)

        // With `includeSpo2: true`, `spo2` emits cleanly while sleep/RHR/resp stay empty
        let upgradedSpo2Only = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 720)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: true,
            consumePendingFile: true
        )
        XCTAssertTrue(upgradedSpo2Only.payload.hasNewData)
        XCTAssertEqual(upgradedSpo2Only.payload.spo2.map(\.value), [97.4])
        XCTAssertTrue(upgradedSpo2Only.payload.restingHr.isEmpty, "Already-exported RHR must not duplicate")
        XCTAssertTrue(upgradedSpo2Only.payload.respiratoryRate.isEmpty, "Already-exported Resp Rate must not duplicate")
        XCTAssertTrue(upgradedSpo2Only.payload.sleep.isEmpty, "Already-exported Sleep stages must not duplicate")

        // Headless AppIntent fallback: next night has `spo2Pct == nil` on DailyMetric,
        // while `v18Aux` holds valid `@82` sleep samples -> exporter still computes & emits `spo2`!
        let nextWakeTs = wakeTs + 86_400
        let nextSleepStart = nextWakeTs - 7 * 3600
        let nextDayStr = ShortcutHealthExporter.formatDayString(Date(timeIntervalSince1970: TimeInterval(nextWakeTs)), timeZone: utc)
        source.dailies.append(makeDaily(day: nextDayStr, rhr: 55, spo2: nil, resp: 14.0, skinTempC: nil))
        source.sleeps.append(CachedSleepSession(startTs: nextSleepStart, endTs: nextWakeTs, efficiency: 94, restingHr: 55, avgHrv: 44, stagesJSON: "[]"))
        source.v18Aux = (0..<8).map { V18AuxSample(ts: nextSleepStart + 1_200 + $0, auxByte82: 98) }

        let headless = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(nextWakeTs + 600)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: false,
            consumePendingFile: true
        )
        XCTAssertEqual(headless.payload.spo2.map(\.value), [98.0])
        XCTAssertEqual(headless.payload.restingHr.map(\.value), [55.0], "Earlier night RHR must not re-emit when includeSleep toggles off")
        XCTAssertTrue(headless.payload.sleep.isEmpty, "includeSleep=false must omit sleep while keeping wake-anchored SpO2")

        // Turning `includeSleep` back ON exports only the new night's sleep without duplicating vitals
        let reenabledSleep = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(nextWakeTs + 660)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: true,
            consumePendingFile: true
        )
        XCTAssertTrue(reenabledSleep.payload.spo2.isEmpty)
        XCTAssertTrue(reenabledSleep.payload.restingHr.isEmpty)
        XCTAssertEqual(reenabledSleep.payload.sleep.map(\.stage), ["In Bed", "Asleep"], "Only the unexported second night's sleep envelope should emit")
    }

    func testSpo2HoldsWhileSleepIsOpenWritesSingleSampleInsideSleepCycleAndNeverDuplicatesOnMorningShifts() async throws {
        // Reproduces Dec 13 morning: sleep 23:37 -> 07:37 UTC, with morning BLE offloads at
        // 07:40, 07:50, 08:00, and 08:10 UTC.
        let wakeTs = 1_797_147_420 // 2026-12-13 07:37:00 UTC
        let sleepStart = wakeTs - 8 * 3_600 // 2026-12-12 23:37:00 UTC
        let dayStr = ShortcutHealthExporter.formatDayString(Date(timeIntervalSince1970: TimeInterval(wakeTs)), timeZone: utc)

        let source = FakeExportSource()
        // Two valid sleep bursts: median 96% and median 97% -> 96.5% overnight aggregate
        var aux: [V18AuxSample] = []
        for idx in 0..<6 {
            aux.append(V18AuxSample(ts: sleepStart + 1_800 + idx, auxByte82: 96))
            aux.append(V18AuxSample(ts: sleepStart + 5_400 + idx, auxByte82: 97))
        }
        source.v18Aux = aux
        source.dailies = [makeDaily(day: dayStr, rhr: 54, spo2: 96.5, resp: 14.2, skinTempC: nil)]
        source.sleeps = [CachedSleepSession(startTs: sleepStart, endTs: wakeTs, efficiency: 93, restingHr: 54, avgHrv: 45, stagesJSON: "[]")]

        // 1) 07:40 AM (only 3 min of post-sleep HR -> sleep may still be open): SpO2 MUST NOT write yet
        source.hr = [HRBucket(ts: wakeTs + 180, bpm: 58, minBpm: 56, maxBpm: 60)]
        let at740 = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 240)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: true,
            consumePendingFile: false
        )
        XCTAssertTrue(at740.payload.spo2.isEmpty, "SpO2 must hold while post-sleep HR is < 20 minutes (07:40 AM)")

        // 2) 07:50 AM (sleep end briefly shifts to 07:45 AM with HR at 07:50 AM -> 5 min post-sleep): still held!
        source.sleeps = [CachedSleepSession(startTs: sleepStart, endTs: wakeTs + 480, efficiency: 93, restingHr: 54, avgHrv: 45, stagesJSON: "[]")]
        source.hr.append(HRBucket(ts: wakeTs + 780, bpm: 60, minBpm: 58, maxBpm: 62))
        let at750 = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 840)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: true,
            consumePendingFile: false
        )
        XCTAssertTrue(at750.payload.spo2.isEmpty, "SpO2 must stay held while wake boundary is still settling (07:50 AM)")

        // 3) 08:00 AM (sleep settled at 07:37 AM, HR now at 08:00 AM = 23 min post-sleep -> sleep has ended!):
        // Writes ONE aggregated overnight SpO2 stamped inside the sleep cycle (< 07:37 AM).
        source.sleeps = [CachedSleepSession(startTs: sleepStart, endTs: wakeTs, efficiency: 93, restingHr: 54, avgHrv: 45, stagesJSON: "[]")]
        source.hr.append(HRBucket(ts: wakeTs + 1_380, bpm: 72, minBpm: 68, maxBpm: 76))
        let at800 = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 1_440)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: true,
            consumePendingFile: false
        )
        XCTAssertEqual(at800.payload.spo2.count, 1, "Exactly one overnight SpO2 sample should stage once sleep has ended")
        XCTAssertEqual(at800.payload.spo2.first?.value, 96.5)
        let stagedDate = at800.payload.spo2.first?.date ?? ""
        XCTAssertTrue(stagedDate.hasPrefix("2026-12-13 "), "Sample must fall on wake morning, got \(stagedDate)")
        XCTAssertLessThan(stagedDate, "2026-12-13 07:37", "Sample timestamp must be strictly before 07:37 sleep end for Bevel")

        // 4) 08:10 AM (even if sleep end or SpO2 shifts before Shortcuts consumes the pending file):
        // Pending payload STILL contains only ONE SpO2 entry for the day, and post-consume runs emit zero duplicates.
        source.sleeps = [CachedSleepSession(startTs: sleepStart, endTs: wakeTs + 600, efficiency: 93, restingHr: 54, avgHrv: 45, stagesJSON: "[]")]
        source.dailies = [makeDaily(day: dayStr, rhr: 54, spo2: 96.6, resp: 14.2, skinTempC: nil)]
        source.hr.append(HRBucket(ts: wakeTs + 1_980, bpm: 75, minBpm: 70, maxBpm: 80))

        let at810Unconsumed = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 2_040)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: true,
            consumePendingFile: false
        )
        XCTAssertEqual(at810Unconsumed.payload.spo2.count, 1, "Unconsumed morning syncs must never accumulate multiple SpO2 entries")

        let consumed = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 2_100)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: true,
            consumePendingFile: true
        )
        XCTAssertEqual(consumed.payload.spo2.count, 1)
        XCTAssertLessThan(consumed.payload.spo2.first?.date ?? "", "2026-12-13 07:37")

        // Subsequent morning sync after another wake-end tweak must emit 0 SpO2 entries
        source.sleeps = [CachedSleepSession(startTs: sleepStart, endTs: wakeTs + 720, efficiency: 93, restingHr: 54, avgHrv: 45, stagesJSON: "[]")]
        source.hr.append(HRBucket(ts: wakeTs + 2_580, bpm: 74, minBpm: 70, maxBpm: 78))
        let afterConsume = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(wakeTs + 2_640)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc,
            includeSpo2: true,
            includeSleep: true,
            consumePendingFile: true
        )
        XCTAssertTrue(afterConsume.payload.spo2.isEmpty, "Once overnight SpO2 is exported for the morning, later shifts must never write a second sample")
    }

    // MARK: - 6. Shortcut URL Helper, 1-Tap Installer Resolution & Watermark Reset

    func testRunShortcutURLAndWatermarkReset() throws {
        let plainURL = ShortcutHealthExporter.runShortcutURL(jsonPayload: nil, callbackScheme: nil)
        XCTAssertEqual(plainURL?.absoluteString, "shortcuts://run-shortcut?name=RelaySyncImport")

        let samplePayload = #"{"generatedAt":"2026-04-07T08:00:00Z","hasNewData":true,"heart_rate":[{"date":"2026-04-07 07:59","value":62.5}],"note":"a&b=c+d"}"#
        let handoffURL = try XCTUnwrap(
            ShortcutHealthExporter.runShortcutURL(
                name: "RelaySyncImport",
                jsonPayload: samplePayload,
                callbackScheme: "relaysync"
            )
        )
        XCTAssertEqual(handoffURL.scheme, "shortcuts")
        XCTAssertEqual(handoffURL.host, "x-callback-url")
        XCTAssertEqual(handoffURL.path, "/run-shortcut")
        let comps = try XCTUnwrap(URLComponents(url: handoffURL, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["name"], "RelaySyncImport")
        XCTAssertEqual(items["input"], "text")
        XCTAssertEqual(items["text"], samplePayload, "Special JSON characters (&, =, +) must round-trip intact")
        XCTAssertEqual(items["x-success"], "relaysync://shortcut-completed")

        let callbackURL = try XCTUnwrap(URL(string: "relaysync://shortcut-completed"))
        XCTAssertTrue(ShortcutHealthExporter.isShortcutCompletionCallback(callbackURL, expectedScheme: "relaysync"))
        XCTAssertFalse(ShortcutHealthExporter.isShortcutCompletionCallback(callbackURL, expectedScheme: "other"))

        defaults.set(1_797_000_060, forKey: ShortcutHealthExporter.hrWatermarkKey(deviceId: "whoop-5"))
        defaults.set(1_797_000_000, forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5"))
        defaults.set(["2026-12-12": "sig"], forKey: ShortcutHealthExporter.dailySignaturesKey(deviceId: "whoop-5"))
        ShortcutHealthExporter.resetWatermarks(deviceId: "whoop-5", defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: ShortcutHealthExporter.hrWatermarkKey(deviceId: "whoop-5")), 0)
        XCTAssertEqual(defaults.integer(forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5")), 0)
        XCTAssertNil(defaults.dictionary(forKey: ShortcutHealthExporter.dailySignaturesKey(deviceId: "whoop-5")))
    }

    func testSeedInitialFileIfNeededCreatesFileOnceAndClearPendingFileResetsToEmpty() throws {
        // 1. First app launch creates relaysync_sync.json immediately so On My iPhone -> RelaySync is visible in Files
        let seededURL = try ShortcutHealthExporter.seedInitialFileIfNeeded(
            directory: tempDir,
            family: .whoop5,
            exportHrvAsRmssd: true
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: seededURL.path))
        let initialDecoded = try JSONDecoder().decode(ShortcutHealthExportPayload.self, from: Data(contentsOf: seededURL))
        XCTAssertFalse(initialDecoded.hasNewData)
        XCTAssertEqual(initialDecoded.sampleCount, 0)

        // 2. Subsequent seedInitialFileIfNeeded must NEVER overwrite an existing pending batch
        let pending = ShortcutHealthExportPayload(
            version: 1,
            generatedAt: "2026-04-07T08:05:00Z",
            hrvFormat: "RMSSD",
            strapModel: "5.0",
            hasNewData: true,
            sampleCount: 1,
            heartRate: [ShortcutMetricSample(value: 68.0, date: "2026-04-07 08:04")],
            hrv: [],
            steps: [],
            restingHr: [],
            spo2: [],
            respiratoryRate: [],
            bodyTempF: [],
            sleep: []
        )
        try JSONEncoder().encode(pending).write(to: seededURL, options: [.atomic])

        _ = try ShortcutHealthExporter.seedInitialFileIfNeeded(
            directory: tempDir,
            family: .whoop5,
            exportHrvAsRmssd: true
        )
        let preserved = try JSONDecoder().decode(ShortcutHealthExportPayload.self, from: Data(contentsOf: seededURL))
        XCTAssertTrue(preserved.hasNewData)
        XCTAssertEqual(preserved.heartRate.map(\.value), [68.0])

        // 3. x-success completion (or watermark reset) clears pending samples while keeping relaysync_sync.json on disk
        _ = try ShortcutHealthExporter.clearPendingFile(
            directory: tempDir,
            family: .whoop5,
            exportHrvAsRmssd: true
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: seededURL.path))
        let cleared = try JSONDecoder().decode(ShortcutHealthExportPayload.self, from: Data(contentsOf: seededURL))
        XCTAssertFalse(cleared.hasNewData)
        XCTAssertTrue(cleared.heartRate.isEmpty)
    }

    func testResolveInstallDestinationPrefersICloudThenSignedBundleAndRejectsUnsigned() throws {
        let signedURL = tempDir.appendingPathComponent("signed.shortcut")
        try (Data("AEA1".utf8) + Data([0x01, 0x02, 0x03])).write(to: signedURL)

        let unsignedURL = tempDir.appendingPathComponent("unsigned.shortcut")
        try Data("bplist00".utf8).write(to: unsignedURL)

        // 1. iCloud URL takes top priority
        let icloud = ShortcutHealthExporter.resolveInstallDestination(
            iCloudURLString: "https://www.icloud.com/shortcuts/abc123",
            bundledFileURL: signedURL,
            tempDirectory: tempDir
        )
        XCTAssertEqual(icloud, .iCloudURL(URL(string: "https://www.icloud.com/shortcuts/abc123")!))

        // 2. Signed AEA1 bundled file resolves when iCloud URL is nil
        let bundled = ShortcutHealthExporter.resolveInstallDestination(
            iCloudURLString: nil,
            bundledFileURL: signedURL,
            tempDirectory: tempDir
        )
        if case .bundledSignedFile(let resolved) = bundled {
            XCTAssertTrue(FileManager.default.fileExists(atPath: resolved.path))
        } else {
            XCTFail("Expected .bundledSignedFile for AEA1-signed .shortcut, got \(bundled)")
        }

        // 3. Unsigned bplist must be rejected cleanly (iOS 15+ refuses unsigned .shortcut files)
        let rejected = ShortcutHealthExporter.resolveInstallDestination(
            iCloudURLString: nil,
            bundledFileURL: unsignedURL,
            tempDirectory: tempDir
        )
        XCTAssertEqual(rejected, .manualOnly)

        // 4. Default configured iCloud Shortcut URL resolves cleanly to the universal v1.4.2 link
        XCTAssertEqual(
            ShortcutHealthExporter.iCloudShortcutURLString,
            "https://www.icloud.com/shortcuts/0fbc4aa7e9334052aa0fb755e319c12f"
        )
        XCTAssertEqual(
            ShortcutHealthExporter.resolveInstallDestination(tempDirectory: tempDir),
            .iCloudURL(URL(string: "https://www.icloud.com/shortcuts/0fbc4aa7e9334052aa0fb755e319c12f")!)
        )
    }
}
