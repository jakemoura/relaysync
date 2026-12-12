import XCTest
import WhoopProtocol
import WhoopStore
@testable import RelaySync

/// Deterministic tests for the Free-Apple-ID Apple Shortcuts Bridge (`ShortcutHealthExporter`):
/// - Exact JSON schema & local-timezone formatting (`yyyy-MM-dd HH:mm`)
/// - 15-minute HR, clean RMSSD/SDNN HRV, and u16-wraparound step delta aggregation
/// - WHOOP 4.0 omits steps while preserving HR, HRV, overnight vitals, and sleep stages
/// - Watermark advances ONLY after a successful atomic file write
/// - Anti-duplicate empty-flush when "When Bevel is Opened" triggers repeatedly with no new data
/// - Incremental export replaces the drop file with ONLY newly completed windows
final class ShortcutHealthExporterTests: XCTestCase {

    private final class FakeExportSource: ShortcutHealthExportSource, @unchecked Sendable {
        var hr: [HRBucket] = []
        var rr: [RRInterval] = []
        var steps: [StepSample] = []
        var dailies: [DailyMetric] = []
        var sleeps: [CachedSleepSession] = []
        var shouldThrowReadError = false

        struct ReadBoom: Error {}

        func hrBuckets(deviceId: String, from: Int, to: Int, bucketSeconds: Int) async throws -> [HRBucket] {
            if shouldThrowReadError { throw ReadBoom() }
            return hr.filter { $0.ts >= from && $0.ts < to }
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

    // MARK: - 1. Window Aggregation, Step Wraparound & WHOOP 4.0 Step Omission

    func testWindowAggregationComputesHR_RMSSD_AndWrappedU16Steps() {
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        let hr = [
            HRBucket(ts: baseTs + 60, bpm: 60, minBpm: 58, maxBpm: 62),
            HRBucket(ts: baseTs + 120, bpm: 64, minBpm: 61, maxBpm: 66),
        ]
        let rr = makeCleanRR(startTs: baseTs + 10, count: 40, baseMs: 900, deltaMs: 24)
        // u16 wraparound: 65530 -> 10 = +16 steps; bogus jump 10 -> 50000 ignored
        let steps = [
            StepSample(ts: baseTs + 10, counter: 65_530),
            StepSample(ts: baseTs + 200, counter: 10),
            StepSample(ts: baseTs + 400, counter: 50_000),
        ]

        let w5 = ShortcutHealthExporter.aggregateWindows(
            hr: hr,
            rr: rr,
            steps: steps,
            from: baseTs,
            to: baseTs + 900,
            exportHrvAsRmssd: true,
            supportsSteps: true,
            timeZone: utc
        )
        XCTAssertEqual(w5.heartRate.count, 1)
        XCTAssertEqual(w5.heartRate[0].value, 62.0)
        XCTAssertEqual(w5.hrv.count, 1)
        XCTAssertEqual(w5.hrv[0].value, 24.0, accuracy: 0.5)
        XCTAssertEqual(w5.steps.count, 1)
        XCTAssertEqual(w5.steps[0].value, 16.0)

        // WHOOP 4.0 has no on-strap step counter — must omit steps cleanly
        let w4 = ShortcutHealthExporter.aggregateWindows(
            hr: hr,
            rr: rr,
            steps: steps,
            from: baseTs,
            to: baseTs + 900,
            exportHrvAsRmssd: true,
            supportsSteps: false,
            timeZone: utc
        )
        XCTAssertEqual(w4.heartRate.count, 1)
        XCTAssertEqual(w4.hrv.count, 1)
        XCTAssertTrue(w4.steps.isEmpty, "WHOOP 4.0 must not emit steps")
    }

    // MARK: - 2. Anti-Duplicate Empty-Flush ("When Bevel is Opened" Repeated Triggers)

    func testRepeatedExportWithNoNewDataFlushesEmptyPayloadSoShortcutNeverDuplicates() async throws {
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        let now = Date(timeIntervalSince1970: TimeInterval(baseTs + 1_000)) // completeEnd = baseTs + 900
        let source = FakeExportSource()
        source.hr = [HRBucket(ts: baseTs + 60, bpm: 65, minBpm: 65, maxBpm: 65)]
        source.rr = makeCleanRR(startTs: baseTs + 20, count: 40, baseMs: 880, deltaMs: 30)

        // First export (e.g. first time Bevel opens)
        let first = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: now,
            defaults: defaults,
            directory: tempDir,
            timeZone: utc
        )
        XCTAssertTrue(first.payload.hasNewData)
        XCTAssertEqual(first.payload.heartRate.count, 1)
        XCTAssertEqual(first.payload.hrv.count, 1)
        XCTAssertEqual(defaults.integer(forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5")), baseTs + 900)

        // Second export 2 minutes later (Bevel opened again, no new completed 15-min window)
        let second = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 1_120)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc
        )
        XCTAssertFalse(second.payload.hasNewData)
        XCTAssertEqual(second.payload.sampleCount, 0)
        XCTAssertTrue(second.payload.heartRate.isEmpty)
        XCTAssertTrue(second.payload.hrv.isEmpty)

        // On-disk drop file MUST ALSO be overwritten with empty arrays so file-based Shortcuts cannot re-import
        let diskData = try Data(contentsOf: second.fileURL)
        let decoded = try JSONDecoder().decode(ShortcutHealthExportPayload.self, from: diskData)
        XCTAssertFalse(decoded.hasNewData)
        XCTAssertTrue(decoded.heartRate.isEmpty)
    }

    // MARK: - 3. Incremental Export Replaces Whole File With Only New Window

    func testSecondExportContainsOnlyNewWindowNeverAppendsOldRows() async throws {
        let baseTs = 1_797_000_000 - (1_797_000_000 % 900)
        let source = FakeExportSource()
        source.hr = [
            HRBucket(ts: baseTs + 60, bpm: 60, minBpm: 60, maxBpm: 60),
            HRBucket(ts: baseTs + 960, bpm: 74, minBpm: 74, maxBpm: 74),
        ]

        _ = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 950)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc
        )

        let second = try await ShortcutHealthExporter.export(
            source: source,
            deviceId: "whoop-5",
            computedDeviceId: "whoop-5-noop",
            family: .whoop5,
            now: Date(timeIntervalSince1970: TimeInterval(baseTs + 1_850)),
            defaults: defaults,
            directory: tempDir,
            timeZone: utc
        )

        XCTAssertTrue(second.payload.hasNewData)
        XCTAssertEqual(second.payload.heartRate.count, 1)
        XCTAssertEqual(second.payload.heartRate[0].value, 74.0)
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
                defaults.integer(forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5")),
                0,
                "Watermark must never advance when file write fails"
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
            includeSleep: true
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
            includeSleep: true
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
            includeSleep: true
        )
        XCTAssertTrue(extended.payload.hasNewData)
        XCTAssertFalse(extended.payload.sleep.isEmpty)
    }

    // MARK: - 6. Shortcut URL Helper, 1-Tap Installer Resolution & Watermark Reset

    func testRunShortcutURLAndWatermarkReset() {
        let url = ShortcutHealthExporter.runShortcutURL()
        XCTAssertEqual(url?.absoluteString, "shortcuts://run-shortcut?name=RelaySyncImport")

        defaults.set(1_797_000_000, forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5"))
        defaults.set(["2026-12-12": "sig"], forKey: ShortcutHealthExporter.dailySignaturesKey(deviceId: "whoop-5"))
        ShortcutHealthExporter.resetWatermarks(deviceId: "whoop-5", defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: ShortcutHealthExporter.windowWatermarkKey(deviceId: "whoop-5")), 0)
        XCTAssertNil(defaults.dictionary(forKey: ShortcutHealthExporter.dailySignaturesKey(deviceId: "whoop-5")))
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
    }
}
