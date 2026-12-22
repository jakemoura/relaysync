import Foundation
import WhoopProtocol
import WhoopStore
import StrandAnalytics
import StrandImport

actor HistoryTransferLog {
    // Only typed transfer events belong here, never raw frames, identifiers or free-form logs.
    enum Event: Codable, Equatable, Sendable {
        case launch, storeReady, storeUnavailable, unreadableLogReset
        case appState(active: Bool, bufferedFrames: Int, secondsSinceFrame: Int?, secondsSinceHistory: Int?)
        case restored, connected, connectionFailed, manualDisconnect, bluetoothOff, directRetry, emptyChunk
        case disconnected(autoReconnect: Bool)
        case silentLink(seconds: Int)
        case stalledHistory(seconds: Int)
        case gap(missingRecords: Int, expectedUnix: Int?, resumedUnix: Int?)
        case unsupported(version: Int)
        case unidentifiedLoss
        case repeatedRecords(duplicates: Int, conflicts: Int)
        case cursorUnavailable
        case saveFailed(frames: Int)
        case partialSave(frames: Int, damaged: Int, rejectedTimes: Int, sawStart: Bool, sawEnd: Bool)
        case incomplete(completeChunks: Int)
        case complete(chunks: Int)
    }

    struct Entry: Codable, Equatable, Sendable {
        let atUnix: Int
        let preserveStrapHistory: Bool
        let event: Event
    }

    static let shared = HistoryTransferLog(directory: URL.applicationSupportDirectory.appending(path: "Diagnostics"))
    static let filename = "strap-history.json"
    private static let capacity = 256
    private let directory: URL
    private var recent: [Entry]?

    init(directory: URL) {
        self.directory = directory
    }

    func entries() throws -> [Entry] {
        if let recent { return recent }
        let decoded: [Entry]
        do {
            let data = try Data(contentsOf: directory.appending(path: Self.filename))
            decoded = Array(try JSONDecoder().decode([Entry].self, from: data).suffix(Self.capacity))
        } catch CocoaError.fileReadNoSuchFile {
            decoded = []
        }
        recent = decoded
        return decoded
    }

    func record(_ entry: Entry) throws {
        var events: [Entry]
        do {
            events = try entries()
        } catch is DecodingError {
            events = [.init(atUnix: entry.atUnix, preserveStrapHistory: entry.preserveStrapHistory, event: .unreadableLogReset)]
        }
        // Normal minute-by-minute transfers shouldn't crowd an interruption out of the log.
        if case .complete = entry.event, let last = events.last, case .complete = last.event,
           entry.preserveStrapHistory == last.preserveStrapHistory,
           last.atUnix <= entry.atUnix, last.atUnix > entry.atUnix - 900 { return }
        events.append(entry)
        if events.count > Self.capacity { events.removeFirst() }
        try EnergySetup.saveProtected(events, named: Self.filename, in: directory)
        recent = events
    }
}

/// Builds a self-contained `.zip` diagnostic bundle containing:
/// 1. The full local SQLite database (`RelaySync.sqlite`, WAL-checkpointed) with every raw
///    1 Hz heart rate, beat-to-beat R-R interval, sleep session & stage hypnogram, gravity/motion,
///    step counter, SpO₂, respiratory rate, skin temperature, band sleep state, event, and workout row.
/// 2. `summary.json` with 14-day daily metrics, sleep sessions, 7-day 5-minute HRV bucket breakdown
///    (raw vs cleaned RMSSD, 60s-median SDNN, full-bucket SDNN, deep/calm filter decisions), app
///    settings, strap metadata, and sync logs.
/// 3. `strap-history.json` with recent transfer outcomes, separate from the sensitive summary.
///
/// Contains zero credentials or cloud tokens. Uses Foundation's native `NSFileCoordinator`
/// `.forUploading` zip compression with no third-party dependencies.
enum DiagnosticExporter {

    struct SettingsSnapshot: Codable {
        let preserveStrapHistory: Bool
        let deepSleepHrvOnly: Bool
        let includeSleep: Bool
        let includeSpo2: Bool
        let includeBodyTemp: Bool
        let includeWorkouts: Bool
        let liveCadenceSeconds: Int
    }

    struct StrapSnapshot: Codable {
        let name: String?
        let family: String
        let state: String
        let firmware: String?
        let serial: String?
        let batteryPct: Int?
        let lastOffloadAt: String?
    }

    struct ActiveEnergyWindow: Codable {
        let fromUnix: Int
        let beforeUnix: Int
        let completed: Bool
        let totals: EnergyExport.ActiveTotals
    }

    struct HealthSyncSnapshot: Codable {
        let authState: String
        let lastHRVFilterSummary: String
        let writtenHRVBucketCount: Int
        let lastLiveWriteAt: String?
        let lastFullWriteAt: String?
        let lastError: String?
        var lastLiveActiveEnergy: ActiveEnergyWindow?
        var lastDailyActiveEnergy: ActiveEnergyWindow?
    }

    struct StreamCounts14d: Codable {
        let hrSamples: Int
        let rrIntervals: Int
        let gravitySamples: Int
        let stepSamples: Int
        let spo2Samples: Int
        let respSamples: Int
        let skinTempSamples: Int
        let bandSleepSamples: Int
        let events: Int
        let sqliteBytes: Int64?
    }

    struct HRVBucketDiag: Codable {
        let ts: Int
        let isoLocal: String
        let inSleep: Bool
        let inFullDeep: Bool
        let inMidDeep: Bool
        let keptByFilter: Bool
        let rawBeatCount: Int
        let fill500Count: Int
        let cleanSeriesBeatCount: Int
        let seriesRMSSD: Double?
        let analyzerRMSSD: Double?
        let sdnn60sMedian: Double?
        let fullBucketSDNN: Double?
        let meanHR: Double?
    }

    struct SummaryPayload: Codable {
        let exportedAt: String
        let timezone: String
        let tzOffsetSeconds: Int
        let appVersion: String
        let appBuild: String
        let bundleId: String
        let strap: StrapSnapshot
        let settings: SettingsSnapshot
        let healthSync: HealthSyncSnapshot
        let counts14d: StreamCounts14d
        let dailyMetrics14d: [DailyMetric]
        let sleepSessions14d: [CachedSleepSession]
        let hrvBuckets7d: [HRVBucketDiag]
        let syncLogs: [String]
    }

    static func exportBundle(
        store: WhoopStore,
        dbURL: URL,
        deviceId: String,
        computedDeviceId: String,
        strap: StrapSnapshot,
        settings: SettingsSnapshot,
        healthSync: HealthSyncSnapshot,
        logs: [String],
        transfers: [HistoryTransferLog.Entry]?
    ) async throws -> URL {
        // 1. Flush SQLite WAL so the single .sqlite file holds all recent writes.
        try? await store.checkpointWAL()

        let now = Date()
        let nowTs = Int(now.timeIntervalSince1970)
        let from14dTs = nowTs - 14 * 86_400
        let from7dTs = nowTs - 7 * 86_400

        let cal = Calendar.current
        let toDay = Self.dayString(now)
        let from14dDate = cal.date(byAdding: .day, value: -14, to: now) ?? now
        let from14dDay = Self.dayString(from14dDate)

        // 2. Gather 14-day derived metrics, sleep sessions, and stream counts.
        let dailies = (try? await store.dailyMetrics(deviceId: computedDeviceId, from: from14dDay, to: toDay)) ?? []
        let sleeps = (try? await store.sleepSessions(deviceId: computedDeviceId, from: from14dTs, to: nowTs, limit: 200)) ?? []

        let hrCount = (try? await store.hrSamples(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 1_500_000).count) ?? 0
        let rr7d = (try? await store.rrIntervals(deviceId: deviceId, from: from7dTs, to: nowTs, limit: 1_000_000)) ?? []
        let rr14dCount = (try? await store.rrIntervals(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 2_000_000).count) ?? rr7d.count
        let gravCount = (try? await store.gravitySamples(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 1_500_000).count) ?? 0
        let stepCount = (try? await store.stepSamples(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 500_000).count) ?? 0
        let opticalSpo2Count = (try? await store.spo2Samples(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 500_000).count) ?? 0
        let spo2Count: Int
        if opticalSpo2Count > 0 {
            spo2Count = opticalSpo2Count
        } else {
            let v18Aux = (try? await store.v18AuxSamples(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 1_500_000)) ?? []
            spo2Count = v18Aux.filter { Spo2Scoring.validRange.contains($0.auxByte82 ?? 0) }.count
        }
        let respCount = (try? await store.respSamples(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 500_000).count) ?? 0
        let tempCount = (try? await store.skinTempSamples(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 500_000).count) ?? 0
        let bandSleepCount = (try? await store.sleepStateSamples(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 500_000).count) ?? 0
        let eventCount = (try? await store.events(deviceId: deviceId, from: from14dTs, to: nowTs, limit: 50_000).count) ?? 0
        let dbBytes = await store.databaseFileSizeBytes()

        // 3. Reconstruct sleep spans & per-bucket 5-min HRV diagnostics for the last 7 days.
        let windowSec = 300
        let tzOffset = TimeZone.current.secondsFromGMT()
        var sleepSpans: [HRVExportPlanner.SleepSpan] = []
        var deepSpans: [HRVExportPlanner.SleepSpan] = []
        if !sleeps.isEmpty {
            let sortedSleeps = sleeps.sorted { $0.startTs < $1.startTs }
            let blocks = sortedSleeps.map { SleepStageTotals.NightBlock(start: $0.effectiveStartTs, end: $0.endTs) }
            let groups = SleepStageTotals.bridgedNightGroups(blocks, offsetSec: tzOffset).map { g in
                g.indices.map { i -> HealthWriteback.SleepFragment in
                    let s = sortedSleeps[i]
                    return .init(
                        startTs: s.startTs,
                        effectiveStartTs: s.effectiveStartTs,
                        endTs: s.endTs,
                        stagesJSON: s.stagesJSON
                    )
                }
            }
            for entry in HealthWriteback.mergedSleepPlan(groups: groups) {
                sleepSpans.append(HRVExportPlanner.SleepSpan(start: entry.spanStart, end: entry.spanEnd))
                for seg in entry.intervals where seg.kind == .deep {
                    deepSpans.append(HRVExportPlanner.SleepSpan(start: seg.start, end: seg.end))
                }
            }
        }

        var rawBuckets: [Int: [RRInterval]] = [:]
        for row in rr7d where (300...2000).contains(row.rrMs) {
            let bStart = (row.ts / windowSec) * windowSec
            rawBuckets[bStart, default: []].append(row)
        }

        let filtered = HRVExportPlanner.filterSleepBuckets(
            buckets: rawBuckets,
            sleepSpans: sleepSpans,
            deepSpans: deepSpans,
            windowSec: windowSec,
            deepSleepHrvOnly: settings.deepSleepHrvOnly
        )

        let isoFmt = ISO8601DateFormatter()
        isoFmt.timeZone = .current
        isoFmt.formatOptions = [.withInternetDateTime]

        var bucketDiags: [HRVBucketDiag] = []
        bucketDiags.reserveCapacity(rawBuckets.count)
        for bStart in rawBuckets.keys.sorted() {
            guard let rawRows = rawBuckets[bStart], rawRows.count >= HRVAnalyzer.minBeats else { continue }
            let rows = rawRows.sorted { $0.ts < $1.ts }
            let bMid = bStart + windowSec / 2
            let inSleep = sleepSpans.contains { bMid >= $0.start && bMid < $0.end }
            let inFullDeep = deepSpans.contains { bStart >= $0.start && (bStart + windowSec) <= $0.end }
            let inMidDeep = deepSpans.contains { bMid >= $0.start && bMid < $0.end }
            let keptByFilter = filtered.kept[bStart] != nil

            let analysis = HRVAnalyzer.analyze(rows)
            let events = HRVExportPlanner.buildCleanBeatSeries(rows: rows, windowSec: windowSec)
            let seriesRmssd = Self.beatSeriesRMSSD(events)
            let sdnn60 = HRVExportPlanner.compute60sMedianSDNN(rows: rows, bucketStart: bStart, fallback: analysis.sdnn)
            let fillCount = rows.reduce(0) { $0 + ($1.rrMs == 500 ? 1 : 0) }
            let meanHR = analysis.meanNN.flatMap { $0 > 0 ? 60_000.0 / $0 : nil }

            bucketDiags.append(HRVBucketDiag(
                ts: bStart,
                isoLocal: isoFmt.string(from: Date(timeIntervalSince1970: TimeInterval(bStart))),
                inSleep: inSleep,
                inFullDeep: inFullDeep,
                inMidDeep: inMidDeep,
                keptByFilter: keptByFilter,
                rawBeatCount: rows.count,
                fill500Count: fillCount,
                cleanSeriesBeatCount: events.count,
                seriesRMSSD: seriesRmssd.map { Self.round2($0) },
                analyzerRMSSD: analysis.rmssd.map { Self.round2($0) },
                sdnn60sMedian: sdnn60.map { Self.round2($0) },
                fullBucketSDNN: analysis.sdnn.map { Self.round2($0) },
                meanHR: meanHR.map { Self.round2($0) }
            ))
        }

        let summary = SummaryPayload(
            exportedAt: isoFmt.string(from: now),
            timezone: TimeZone.current.identifier,
            tzOffsetSeconds: tzOffset,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1",
            bundleId: Bundle.main.bundleIdentifier ?? "com.relaysync.app",
            strap: strap,
            settings: settings,
            healthSync: healthSync,
            counts14d: StreamCounts14d(
                hrSamples: hrCount,
                rrIntervals: rr14dCount,
                gravitySamples: gravCount,
                stepSamples: stepCount,
                spo2Samples: spo2Count,
                respSamples: respCount,
                skinTempSamples: tempCount,
                bandSleepSamples: bandSleepCount,
                events: eventCount,
                sqliteBytes: dbBytes
            ),
            dailyMetrics14d: dailies,
            sleepSessions14d: sleeps.map(Self.sleepSummary),
            hrvBuckets7d: bucketDiags,
            syncLogs: logs
        )

        // 4. Stage the summary and a copy of the database without renaming the live store.
        let fm = FileManager.default
        let stampFmt = DateFormatter()
        stampFmt.dateFormat = "yyyyMMdd-HHmm"
        stampFmt.locale = Locale(identifier: "en_US_POSIX")
        let stamp = stampFmt.string(from: now)

        let stagingDir = fm.temporaryDirectory.appendingPathComponent("RelaySync-diagnostics-\(stamp)", isDirectory: true)
        try? fm.removeItem(at: stagingDir)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let summaryData = try encoder.encode(summary)
        try summaryData.write(to: stagingDir.appendingPathComponent("summary.json"), options: .atomic)
        if let transfers {
            try encoder.encode(transfers).write(to: stagingDir.appendingPathComponent(HistoryTransferLog.filename), options: .atomic)
        }

        if fm.fileExists(atPath: dbURL.path) {
            try fm.copyItem(at: dbURL, to: stagingDir.appendingPathComponent("RelaySync.sqlite"))
        }
        // Include -wal sidecar only if a concurrent reader prevented full WAL truncation.
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        if let attrs = try? fm.attributesOfItem(atPath: walURL.path),
           let walSize = attrs[.size] as? Int64, walSize > 0 {
            try fm.copyItem(at: walURL, to: stagingDir.appendingPathComponent("RelaySync.sqlite-wal"))
        }

        // 5. Zip natively via Foundation NSFileCoordinator(.forUploading).
        let finalZipURL = fm.temporaryDirectory.appendingPathComponent("RelaySync-diagnostics-\(stamp).zip")
        try? fm.removeItem(at: finalZipURL)
        return try zipFolder(stagingDir, to: finalZipURL)
    }

    static func zipFolder(_ stagingDir: URL, to finalZipURL: URL) throws -> URL {
        var coordError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: stagingDir, options: [.forUploading], error: &coordError) { zippedURL in
            do {
                try FileManager.default.copyItem(at: zippedURL, to: finalZipURL)
            } catch {
                copyError = error
            }
        }
        if let err = coordError ?? copyError {
            throw err
        }
        return finalZipURL
    }

    static func sleepSummary(_ session: CachedSleepSession) -> CachedSleepSession {
        // The summary identifies the strap once. Keep database keys in the raw SQLite copy.
        CachedSleepSession(
            startTs: session.startTs, endTs: session.endTs, efficiency: session.efficiency,
            restingHr: session.restingHr, avgHrv: session.avgHrv, stagesJSON: session.stagesJSON,
            userEdited: session.userEdited, startTsAdjusted: session.startTsAdjusted,
            stagingSparse: session.stagingSparse
        )
    }

    private static func beatSeriesRMSSD(_ events: [HRVExportPlanner.BeatEvent]) -> Double? {
        guard events.count >= 3 else { return nil }
        var sumSq = 0.0
        var count = 0
        var prevRR: Double?
        for i in 1..<events.count {
            if events[i].precededByGap {
                prevRR = nil
                continue
            }
            let rr = (events[i].elapsedSec - events[i - 1].elapsedSec) * 1000.0
            if let p = prevRR {
                let d = rr - p
                sumSq += d * d
                count += 1
            }
            prevRR = rr
        }
        return count > 0 ? (sumSq / Double(count)).squareRoot() : nil
    }

    private static func round2(_ v: Double) -> Double {
        (v * 100.0).rounded() / 100.0
    }

    private static func dayString(_ date: Date) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df.string(from: date)
    }
}
