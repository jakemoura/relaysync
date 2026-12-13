import Foundation
import WhoopProtocol
import WhoopStore
import StrandAnalytics

// MARK: - Shortcuts JSON Schema (designed for Apple Shortcuts `Get Dictionary from Input`)

/// One scalar biometric sample formatted for Apple Shortcuts `Log Health Sample`.
struct ShortcutMetricSample: Codable, Equatable {
    let value: Double
    let date: String   // local time "yyyy-MM-dd HH:mm"
}

/// One sleep segment formatted for Apple Shortcuts `Log Health Sample` (Sleep).
struct ShortcutSleepSample: Codable, Equatable {
    /// Apple Health / Shortcuts stage name:
    /// "In Bed", "Asleep Deep", "Asleep REM", "Asleep Core", "Awake", or "Asleep".
    let stage: String
    let start: String  // local time "yyyy-MM-dd HH:mm"
    let end: String    // local time "yyyy-MM-dd HH:mm"
}

/// Complete drop-file payload written to `Documents/relaysync_sync.json` AND returned
/// directly by `ExportRelaySyncDataIntent`.
///
/// Separate top-level arrays let Apple Shortcuts loop each metric with a single
/// `Get Dictionary Value` → `Repeat with Each` → `Log Health Sample` (no nested If trees).
/// When nothing new is available, every array is `[]` and `hasNewData == false` so
/// automated triggers ("When Bevel is Opened") never duplicate samples.
struct ShortcutHealthExportPayload: Codable, Equatable {
    let version: Int
    let generatedAt: String
    let hrvFormat: String
    let strapModel: String
    let hasNewData: Bool
    let sampleCount: Int
    let heartRate: [ShortcutMetricSample]
    let hrv: [ShortcutMetricSample]
    let steps: [ShortcutMetricSample]
    let restingHr: [ShortcutMetricSample]
    let spo2: [ShortcutMetricSample]
    let respiratoryRate: [ShortcutMetricSample]
    let bodyTempF: [ShortcutMetricSample]
    let sleep: [ShortcutSleepSample]

    enum CodingKeys: String, CodingKey {
        case version
        case generatedAt = "generated_at"
        case hrvFormat = "hrv_format"
        case strapModel = "strap_model"
        case hasNewData = "has_new_data"
        case sampleCount = "sample_count"
        case heartRate = "heart_rate"
        case hrv
        case steps
        case restingHr = "resting_hr"
        case spo2
        case respiratoryRate = "respiratory_rate"
        case bodyTempF = "body_temp_f"
        case sleep
    }

    static func empty(generatedAt: String, hrvFormat: String, strapModel: String) -> ShortcutHealthExportPayload {
        ShortcutHealthExportPayload(
            version: 1,
            generatedAt: generatedAt,
            hrvFormat: hrvFormat,
            strapModel: strapModel,
            hasNewData: false,
            sampleCount: 0,
            heartRate: [],
            hrv: [],
            steps: [],
            restingHr: [],
            spo2: [],
            respiratoryRate: [],
            bodyTempF: [],
            sleep: []
        )
    }
}

// MARK: - Data Source Abstraction (enables deterministic unit tests without SQLite)

protocol ShortcutHealthExportSource: Sendable {
    func hrBuckets(deviceId: String, from: Int, to: Int, bucketSeconds: Int) async throws -> [HRBucket]
    func rrIntervals(deviceId: String, from: Int, to: Int, limit: Int) async throws -> [RRInterval]
    func stepSamples(deviceId: String, from: Int, to: Int, limit: Int) async throws -> [StepSample]
    func dailyMetrics(deviceId: String, from: String, to: String) async throws -> [DailyMetric]
    func sleepSessions(deviceId: String, from: Int, to: Int, limit: Int) async throws -> [CachedSleepSession]
    func v18AuxSamples(deviceId: String, from: Int, to: Int, limit: Int) async throws -> [V18AuxSample]
}

extension ShortcutHealthExportSource {
    func v18AuxSamples(deviceId: String, from: Int, to: Int, limit: Int) async throws -> [V18AuxSample] {
        []
    }
}

extension WhoopStore: ShortcutHealthExportSource {}

// MARK: - Exporter

enum ShortcutHealthExporter {
    static let fileName = "relaysync_sync.json"
    static let hrBucketSeconds = 60               // 1-minute Heart Rate resolution (matches Direct HealthKit)
    static let hrMaxLookbackSeconds = 86_400      // 24h cold-start / pending cap (<= 1,440 samples) so Shortcuts stays fast
    static let windowSeconds = 900                // 15-minute completed windows for clean HRV & Steps
    static let defaultLookbackDays = 7
    static let defaultShortcutName = "RelaySyncImport"
    static let bundledShortcutResourceName = "RelaySyncImport"

    /// 1-tap iCloud Shortcut share link (`https://www.icloud.com/shortcuts/...`).
    /// Tapping "Install RelaySync Import Shortcut" jumps straight into Apple Shortcuts' Add screen.
    /// Falls back to the bundled Apple-signed `RelaySyncImport.shortcut` if cleared.
    static let iCloudShortcutURLString: String? = "https://www.icloud.com/shortcuts/a1b06d8a91984cf594bfeb1a881c031c"

    enum InstallDestination: Equatable {
        case iCloudURL(URL)
        case bundledSignedFile(URL)
        case manualOnly
    }

    /// Resolves the best available 1-tap install target for the pre-built `RelaySync Import` Shortcut.
    /// Rejects unsigned `.shortcut` files (missing Apple's `AEA1` archive header) because iOS 15+ refuses them.
    static func resolveInstallDestination(
        iCloudURLString: String? = iCloudShortcutURLString,
        bundledFileURL: URL? = Bundle.main.url(forResource: bundledShortcutResourceName, withExtension: "shortcut"),
        tempDirectory: URL = FileManager.default.temporaryDirectory
    ) -> InstallDestination {
        if let raw = iCloudURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = URL(string: raw),
           url.scheme == "https" {
            return .iCloudURL(url)
        }
        if let src = bundledFileURL,
           let header = try? Data(contentsOf: src, options: .mappedIfSafe).prefix(4),
           header == Data("AEA1".utf8) {
            let dst = tempDirectory.appendingPathComponent("RelaySync Import.shortcut")
            try? FileManager.default.removeItem(at: dst)
            if (try? FileManager.default.copyItem(at: src, to: dst)) != nil {
                return .bundledSignedFile(dst)
            }
            return .bundledSignedFile(src)
        }
        return .manualOnly
    }

    static func hrWatermarkKey(deviceId: String) -> String {
        "wbs.shortcut.hrWatermark.v1.\(deviceId)"
    }

    static func windowWatermarkKey(deviceId: String) -> String {
        "wbs.shortcut.windowWatermark.v1.\(deviceId)"
    }

    static func dailySignaturesKey(deviceId: String) -> String {
        "wbs.shortcut.dailySignatures.v1.\(deviceId)"
    }

    static let maxInlinePayloadBytes = 250_000
    static let completionCallbackHost = "shortcut-completed"

    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// Reads the app's configured custom URL scheme (`CFBundleURLSchemes`).
    static var configuredCallbackScheme: String? {
        guard let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] else {
            return nil
        }
        for entry in types {
            if let schemes = entry["CFBundleURLSchemes"] as? [String],
               let first = schemes.first?.trimmingCharacters(in: .whitespacesAndNewlines),
               !first.isEmpty {
                return first
            }
        }
        return nil
    }

    private static func percentEncodeQueryComponent(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? raw
    }

    /// URL scheme that launches the user's `RelaySyncImport` Shortcut from the foreground.
    /// When `jsonPayload` is provided, hands the JSON directly to `Shortcut Input` via `x-callback-url`
    /// (zero Files folder setup needed!) and clears the pending file on `x-success`.
    static func runShortcutURL(
        name: String = defaultShortcutName,
        jsonPayload: String? = nil,
        callbackScheme: String? = configuredCallbackScheme
    ) -> URL? {
        let encodedName = percentEncodeQueryComponent(name)
        let trimmedScheme = callbackScheme?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let callbackURLString = trimmedScheme.isEmpty ? nil : "\(trimmedScheme)://\(completionCallbackHost)"

        if let jsonPayload, jsonPayload.utf8.count <= maxInlinePayloadBytes {
            let encodedJson = percentEncodeQueryComponent(jsonPayload)
            if let callbackURLString {
                let encodedCallback = percentEncodeQueryComponent(callbackURLString)
                return URL(
                    string: "shortcuts://x-callback-url/run-shortcut?name=\(encodedName)&input=text&text=\(encodedJson)&x-success=\(encodedCallback)"
                )
            }
            return URL(string: "shortcuts://run-shortcut?name=\(encodedName)&input=text&text=\(encodedJson)")
        }

        if jsonPayload != nil, let callbackURLString {
            let encodedCallback = percentEncodeQueryComponent(callbackURLString)
            return URL(string: "shortcuts://x-callback-url/run-shortcut?name=\(encodedName)&x-success=\(encodedCallback)")
        }

        return URL(string: "shortcuts://run-shortcut?name=\(encodedName)")
    }

    /// Returns `true` when `url` is Apple Shortcuts' `x-success` completion callback (`<scheme>://shortcut-completed`).
    static func isShortcutCompletionCallback(
        _ url: URL,
        expectedScheme: String? = configuredCallbackScheme
    ) -> Bool {
        guard url.host?.caseInsensitiveCompare(completionCallbackHost) == .orderedSame else {
            return false
        }
        if let expected = expectedScheme?.trimmingCharacters(in: .whitespacesAndNewlines), !expected.isEmpty {
            return url.scheme?.caseInsensitiveCompare(expected) == .orderedSame
        }
        return !(url.scheme ?? "").isEmpty
    }

    /// Ensures `Documents/relaysync_sync.json` exists immediately on first launch so `On My iPhone -> RelaySync`
    /// and the JSON file are visible in iOS Files / Shortcuts before the first strap sync. Never overwrites existing data.
    @discardableResult
    static func seedInitialFileIfNeeded(
        directory: URL,
        family: DeviceFamily = .whoop4,
        exportHrvAsRmssd: Bool = true,
        now: Date = Date()
    ) throws -> URL {
        let fileURL = directory.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return fileURL
        }
        return try clearPendingFile(
            directory: directory,
            family: family,
            exportHrvAsRmssd: exportHrvAsRmssd,
            now: now
        )
    }

    /// Replaces `Documents/relaysync_sync.json` with a clean empty payload while keeping the file present on disk.
    @discardableResult
    static func clearPendingFile(
        directory: URL,
        family: DeviceFamily = .whoop4,
        exportHrvAsRmssd: Bool = true,
        now: Date = Date()
    ) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent(fileName)
        let iso = ISO8601DateFormatter()
        let emptyPayload = ShortcutHealthExportPayload.empty(
            generatedAt: iso.string(from: now),
            hrvFormat: exportHrvAsRmssd ? "RMSSD" : "SDNN",
            strapModel: StrapProtocolAdapter.displayName(for: family)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(emptyPayload)
        try data.write(to: fileURL, options: [.atomic])
        return fileURL
    }

    struct ExportResult: Equatable {
        let payload: ShortcutHealthExportPayload
        let jsonString: String
        let compactJsonString: String
        let fileURL: URL
        let newHrWatermark: Int?
        let newWindowWatermark: Int?
        let diagnostics: ExportDiagnostics
    }

    struct ExportDiagnostics: Equatable {
        let eligibleWindows: Int
        let hadWatermark: Bool
        let heartRateBuckets: Int
        let rrIntervals: Int
        let stepRows: Int
        let dailyRows: Int
        let sleepSessions: Int
    }

    /// Resets export watermarks so the next export emits the last 24h of 1-minute HR and 7 days of vitals/sleep.
    static func resetWatermarks(deviceId: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: hrWatermarkKey(deviceId: deviceId))
        defaults.removeObject(forKey: windowWatermarkKey(deviceId: deviceId))
        defaults.removeObject(forKey: dailySignaturesKey(deviceId: deviceId))
    }

    /// Formats a unix timestamp in local time (`yyyy-MM-dd HH:mm`), which Apple Shortcuts'
    /// `Log Health Sample` parses reliably across regions.
    static func formatLocalTimestamp(_ unixSeconds: Int, timeZone: TimeZone = .current) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df.string(from: Date(timeIntervalSince1970: TimeInterval(unixSeconds)))
    }

    static func formatDayString(_ date: Date, timeZone: TimeZone = .current) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: date)
    }

    /// Pure 1-minute Heart Rate aggregation over completed minutes `[minuteStart, minuteEnd)`.
    static func aggregateHeartRateMinutes(
        hr: [HRBucket],
        from minuteStart: Int,
        to minuteEnd: Int,
        timeZone: TimeZone = .current
    ) -> (samples: [ShortcutMetricSample], latestMinuteStart: Int?) {
        guard minuteEnd > minuteStart else { return ([], nil) }

        var hrByMinute: [Int: [Double]] = [:]
        for b in hr where b.ts >= minuteStart && b.ts < minuteEnd && b.bpm >= 30 && b.bpm <= 230 {
            let m = (b.ts / hrBucketSeconds) * hrBucketSeconds
            hrByMinute[m, default: []].append(b.bpm)
        }
        let sortedMinutes = hrByMinute.keys.sorted()
        let samples: [ShortcutMetricSample] = sortedMinutes.compactMap { m -> ShortcutMetricSample? in
            guard let vals = hrByMinute[m], !vals.isEmpty else { return nil }
            let mean = (vals.reduce(0, +) / Double(vals.count)).rounded()
            return ShortcutMetricSample(value: mean, date: formatLocalTimestamp(m, timeZone: timeZone))
        }
        return (samples, sortedMinutes.last)
    }

    /// Pure 15-minute window aggregation for clean RMSSD/SDNN HRV and wrapped u16 step deltas.
    static func aggregateWindows(
        rr: [RRInterval],
        steps: [StepSample],
        from windowStart: Int,
        to windowEnd: Int,
        exportHrvAsRmssd: Bool,
        supportsSteps: Bool,
        timeZone: TimeZone = .current
    ) -> (
        hrv: [ShortcutMetricSample],
        steps: [ShortcutMetricSample],
        latestWindowStart: Int?
    ) {
        guard windowEnd > windowStart else { return ([], [], nil) }

        var latestWindow: Int?
        func noteWindow(_ w: Int) {
            if let cur = latestWindow {
                if w > cur { latestWindow = w }
            } else {
                latestWindow = w
            }
        }

        // 1. Clean HRV per 15-min window (matches RelaySync's exact RMSSD / 60s-median SDNN filter)
        var rrByWindow: [Int: [RRInterval]] = [:]
        for r in rr where r.ts >= windowStart && r.ts < windowEnd {
            let w = (r.ts / windowSeconds) * windowSeconds
            rrByWindow[w, default: []].append(r)
        }
        let hrvOut: [ShortcutMetricSample] = rrByWindow.keys.sorted().compactMap { w -> ShortcutMetricSample? in
            guard let rows = rrByWindow[w], rows.count >= 20 else { return nil }
            let rawMs: Double?
            if exportHrvAsRmssd {
                rawMs = HRVExportPlanner.computeCleanRMSSD(rows: rows)
            } else {
                var subValues: [Double] = []
                for idx in 0..<3 {
                    let subStart = w + idx * 300
                    let subEnd = subStart + 300
                    let subRows = rows.filter { $0.ts >= subStart && $0.ts < subEnd }
                    if subRows.count >= 20,
                       let v = HRVExportPlanner.compute60sMedianSDNN(
                           rows: subRows,
                           bucketStart: subStart,
                           fallback: HRVAnalyzer.analyze(subRows).sdnn
                       ) {
                        subValues.append(v)
                    }
                }
                if !subValues.isEmpty {
                    let s = subValues.sorted()
                    rawMs = s[s.count / 2]
                } else {
                    rawMs = HRVExportPlanner.compute60sMedianSDNN(
                        rows: rows,
                        bucketStart: w,
                        fallback: HRVAnalyzer.analyze(rows).sdnn
                    )
                }
            }
            guard let ms = rawMs, ms >= 5, ms <= 300 else { return nil }
            noteWindow(w)
            let rounded = (ms * 10.0).rounded() / 10.0
            return ShortcutMetricSample(value: rounded, date: formatLocalTimestamp(w, timeZone: timeZone))
        }

        // 2. Cumulative u16 step counter deltas (WHOOP 5.0 / MG only; WHOOP 4.0 omits steps)
        var stepsOut: [ShortcutMetricSample] = []
        if supportsSteps && steps.count >= 2 {
            let sorted = steps.sorted { $0.ts < $1.ts }
            var deltaByWindow: [Int: Int] = [:]
            for idx in 1..<sorted.count {
                let prev = sorted[idx - 1]
                let curr = sorted[idx]
                guard curr.ts >= windowStart && curr.ts < windowEnd else { continue }
                let delta = (curr.counter - prev.counter) & 0xFFFF
                // Ignore zero movement and implausible single-step counter jumps (>= 10,000 steps)
                guard delta > 0 && delta < 10_000 else { continue }
                let w = (curr.ts / windowSeconds) * windowSeconds
                deltaByWindow[w, default: 0] += delta
            }
            stepsOut = deltaByWindow.keys.sorted().compactMap { w -> ShortcutMetricSample? in
                guard let total = deltaByWindow[w], total > 0 else { return nil }
                noteWindow(w)
                return ShortcutMetricSample(value: Double(total), date: formatLocalTimestamp(w, timeZone: timeZone))
            }
        }

        return (hrvOut, stepsOut, latestWindow)
    }

    /// Exports newly completed windows and newly scored / extended sleep nights to
    /// `<directory>/relaysync_sync.json`.
    ///
    /// Guarantees:
    /// - **Advance-only-on-success:** If reading or writing fails, watermarks are untouched.
    /// - **No 60-second self-wipe (`consumePendingFile == false`):** Background/live/UI exports
    ///   merge newly completed samples into any unconsumed batch already waiting in
    ///   `relaysync_sync.json` and NEVER overwrite a non-empty file with an empty payload.
    /// - **Direct Shortcuts consumption (`consumePendingFile == true`):** Used by
    ///   `ExportRelaySyncDataIntent` when Apple Shortcuts pulls the payload directly; returns
    ///   pending + new samples and flushes `relaysync_sync.json` to empty so repeated Shortcut
    ///   automations never duplicate.
    static func export(
        source: ShortcutHealthExportSource,
        deviceId: String,
        computedDeviceId: String,
        family: DeviceFamily,
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        directory: URL,
        timeZone: TimeZone = .current,
        exportHrvAsRmssd: Bool = true,
        includeBodyTemp: Bool = false,
        includeSpo2: Bool = true,
        includeSleep: Bool = true,
        consumePendingFile: Bool = false
    ) async throws -> ExportResult {
        let nowTs = Int(now.timeIntervalSince1970)
        // Heart Rate uses completed 1-minute buckets (`hrBucketSeconds = 60`) capped to 24 hours on cold start.
        let hrCompleteEnd = (nowTs / hrBucketSeconds) * hrBucketSeconds
        let hrLookbackStart = hrCompleteEnd - hrMaxLookbackSeconds

        // HRV & Steps use completed 15-minute windows (`windowSeconds = 900`) with a 7-day lookback.
        let completeEnd = (nowTs / windowSeconds) * windowSeconds
        let lookbackStart = completeEnd - (defaultLookbackDays * 86_400)

        let hrWmKey = hrWatermarkKey(deviceId: deviceId)
        let savedHrWatermark = defaults.integer(forKey: hrWmKey)
        let wmKey = windowWatermarkKey(deviceId: deviceId)
        let savedWatermark = defaults.integer(forKey: wmKey)

        // Seamless upgrade: if `hrWatermark` has never been written yet on an install that already
        // exported 15-minute windows, resume 1-minute HR from `savedWatermark` without duplicating.
        let seedHrWatermark = savedHrWatermark > 0 ? savedHrWatermark : savedWatermark
        let hrFromTs = max(seedHrWatermark, hrLookbackStart)
        let fromTs = max(savedWatermark, lookbackStart)

        let hrBuckets: [HRBucket]
        if hrCompleteEnd > hrFromTs {
            hrBuckets = try await source.hrBuckets(
                deviceId: deviceId,
                from: hrFromTs,
                to: hrCompleteEnd,
                bucketSeconds: hrBucketSeconds
            )
        } else {
            hrBuckets = []
        }

        let rrRows: [RRInterval]
        let stepRows: [StepSample]
        if completeEnd > fromTs {
            rrRows = try await source.rrIntervals(deviceId: deviceId, from: fromTs, to: completeEnd, limit: 300_000)
            // Pull one window earlier for steps so we have the prior counter reference for the first delta.
            stepRows = StrapProtocolAdapter.supportsSteps(for: family)
                ? try await source.stepSamples(deviceId: deviceId, from: max(0, fromTs - windowSeconds), to: completeEnd, limit: 150_000)
                : []
        } else {
            rrRows = []
            stepRows = []
        }

        let hrAgg = aggregateHeartRateMinutes(
            hr: hrBuckets,
            from: hrFromTs,
            to: hrCompleteEnd,
            timeZone: timeZone
        )

        let windowed = aggregateWindows(
            rr: rrRows,
            steps: stepRows,
            from: fromTs,
            to: completeEnd,
            exportHrvAsRmssd: exportHrvAsRmssd,
            supportsSteps: StrapProtocolAdapter.supportsSteps(for: family),
            timeZone: timeZone
        )

        // Overnight vitals & staged sleep (deduped by per-day signature)
        let fromDayDate = Date(timeIntervalSince1970: TimeInterval(lookbackStart))
        let fromDayStr = formatDayString(fromDayDate, timeZone: timeZone)
        let toDayStr = formatDayString(now, timeZone: timeZone)
        let dailies = try await source.dailyMetrics(deviceId: computedDeviceId, from: fromDayStr, to: toDayStr)
        // Load cached sleep sessions so overnight vitals stamp strictly inside the sleep cycle
        // and WHOOP 5.0 / MG `SpO₂` waits until sleep has ended.
        let sessions = try await source.sleepSessions(deviceId: computedDeviceId, from: lookbackStart, to: nowTs, limit: 100)

        // Probe recent Heart Rate only when a sleep session ended within the 2-hour open-night hold window.
        let newestHeartRateTs: Int?
        if sessions.contains(where: { nowTs - $0.endTs < Spo2Scoring.openNightMaxHoldSeconds }) {
            let recentHr = try await source.hrBuckets(
                deviceId: deviceId,
                from: max(0, nowTs - hrMaxLookbackSeconds),
                to: nowTs,
                bucketSeconds: hrBucketSeconds
            )
            newestHeartRateTs = recentHr.last?.ts
        } else {
            newestHeartRateTs = hrBuckets.last?.ts
        }

        let sigKey = dailySignaturesKey(deviceId: deviceId)
        let savedSigs = defaults.dictionary(forKey: sigKey) as? [String: String] ?? [:]
        var updatedSigs = savedSigs

        var restingOut: [ShortcutMetricSample] = []
        var spo2Out: [ShortcutMetricSample] = []
        var respOut: [ShortcutMetricSample] = []
        var tempOut: [ShortcutMetricSample] = []
        var sleepOut: [ShortcutSleepSample] = []

        // Group sleep sessions by wake-day local date so each night's vitals anchor cleanly to wake morning.
        var sessionsByDay: [String: [CachedSleepSession]] = [:]
        for s in sessions where s.endTs > s.effectiveStartTs {
            let wakeDay = formatDayString(Date(timeIntervalSince1970: TimeInterval(s.endTs)), timeZone: timeZone)
            sessionsByDay[wakeDay, default: []].append(s)
        }

        let allDays = Set(dailies.map(\.day)).union(sessionsByDay.keys).sorted()
        let dailyMap = Dictionary(uniqueKeysWithValues: dailies.map { ($0.day, $0) })

        // Load WHOOP 5.0 / MG `@82` sleep-window samples for any unexported morning that has a sleep session.
        let needsAuxSamples = includeSpo2 && allDays.contains { day in
            guard !(sessionsByDay[day] ?? []).isEmpty else { return false }
            let prevSpo2 = savedSigs[day]?
                .split(separator: "|", omittingEmptySubsequences: false)
                .dropFirst()
                .first
                .map(String.init) ?? "-"
            return prevSpo2 == "-" && (family == .whoop5 || dailyMap[day]?.spo2Pct == nil)
        }
        let v18AuxRows: [V18AuxSample]
        if needsAuxSamples,
           let minStart = sessions.map(\.effectiveStartTs).min(),
           let maxEnd = sessions.map(\.endTs).max(),
           maxEnd > minStart {
            v18AuxRows = (try? await source.v18AuxSamples(deviceId: deviceId, from: minStart, to: maxEnd, limit: 650_000)) ?? []
        } else {
            v18AuxRows = []
        }

        for day in allDays {
            let d = dailyMap[day]
            let daySessions = (sessionsByDay[day] ?? []).sorted { $0.effectiveStartTs < $1.effectiveStartTs }
            let exportSessions = includeSleep ? daySessions : []
            let primarySession = daySessions.max {
                ($0.endTs - $0.effectiveStartTs) < ($1.endTs - $1.effectiveStartTs)
            }
            let primaryEnd = daySessions.last?.endTs
            let sleepEndedForDay: Bool = primaryEnd.map {
                Spo2Scoring.isSleepEnded(endTs: $0, newestHeartRateTs: newestHeartRateTs, nowTs: nowTs)
            } ?? false

            let prevParts: [String]? = {
                guard let raw = savedSigs[day] else { return nil }
                let split = raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                return split.count == 6 ? split : nil
            }()
            let prevSpo2Str = prevParts?[1] ?? "-"
            let spo2AlreadyExported = prevSpo2Str != "-"

            let computedAuxSpo2: Double?
            if includeSpo2, !spo2AlreadyExported, sleepEndedForDay, !daySessions.isEmpty, !v18AuxRows.isEmpty {
                let spans = daySessions.map { (start: $0.effectiveStartTs, end: $0.endTs) }
                computedAuxSpo2 = Spo2Scoring.nightlySummary(sleepSpans: spans, aux: v18AuxRows)?.meanPct
            } else {
                computedAuxSpo2 = nil
            }

            // Hold Blood Oxygen until sleep has ended and require an actual sleep cycle on `day`.
            let spo2Val: Double?
            if includeSpo2, primarySession != nil, sleepEndedForDay {
                if family == .whoop5 {
                    spo2Val = computedAuxSpo2 ?? d?.spo2Pct
                } else {
                    spo2Val = d?.spo2Pct ?? computedAuxSpo2
                }
            } else {
                spo2Val = nil
            }

            let tempC: Double? = includeBodyTemp ? d?.skinTempC : nil
            let rhrPart: String = d?.restingHr.map(String.init) ?? "-"
            let spo2Part: String = spo2Val.map { String(format: "%.1f", $0) } ?? "-"
            let respPart: String = d?.respRateBpm.map { String(format: "%.1f", $0) } ?? "-"
            let tempPart: String = tempC.map { String(format: "%.2f", $0) } ?? "-"
            let endPart: String = primaryEnd.map(String.init) ?? "-"
            let countPart: String = String(exportSessions.count)

            // Same wake anchor holds when the sleep end timestamp matches (or when a pre-upgrade
            // signature recorded `|-|0` with `includeSleep == false`), preventing duplicate exports
            // when individual metric toggles (`includeSpo2`, `includeBodyTemp`, `includeSleep`) change.
            let sameWake = prevParts != nil && (
                prevParts?[4] == endPart || (prevParts?[4] == "-" && prevParts?[5] == "0")
            )
            let prevSleepCount = Int(prevParts?[5] ?? "0") ?? 0

            let nextRhr = sameWake ? (rhrPart != "-" ? rhrPart : (prevParts?[0] ?? "-")) : rhrPart
            // Lock `spo2` to a single overnight write per morning once exported (Shortcuts `Log Health Sample` is append-only).
            let nextSpo2 = spo2AlreadyExported ? prevSpo2Str : spo2Part
            let nextResp = sameWake ? (respPart != "-" ? respPart : (prevParts?[2] ?? "-")) : respPart
            let nextTemp = sameWake ? (tempPart != "-" ? tempPart : (prevParts?[3] ?? "-")) : tempPart
            let nextEnd = sameWake ? (endPart != "-" ? endPart : (prevParts?[4] ?? "-")) : endPart
            let nextCount = sameWake ? String(max(exportSessions.count, prevSleepCount)) : countPart
            let nextSig = "\(nextRhr)|\(nextSpo2)|\(nextResp)|\(nextTemp)|\(nextEnd)|\(nextCount)"

            guard savedSigs[day] != nextSig else { continue }
            guard d?.restingHr != nil || spo2Val != nil || d?.respRateBpm != nil || tempC != nil || !exportSessions.isEmpty else {
                updatedSigs[day] = nextSig
                continue
            }

            // Stamp overnight scalar vitals strictly inside the sleep cycle (`< sleep.end`) so Bevel's
            // `"Entire Sleep"` filter picks them up (falling back to 07:00 local only for non-SpO2 days without sleep).
            let inSleepDateStr: String?
            if let session = primarySession,
               let inSleepTs = Spo2Scoring.sleepCycleSampleTimestamp(
                   sessionStartTs: session.effectiveStartTs,
                   sessionEndTs: session.endTs,
                   timeZone: timeZone
               ) {
                inSleepDateStr = formatLocalTimestamp(inSleepTs, timeZone: timeZone)
            } else {
                inSleepDateStr = nil
            }
            let anchorDateStr = inSleepDateStr ?? "\(day) 07:00"

            if !sameWake || prevParts?[0] != rhrPart,
               let rhr = d?.restingHr, rhr >= 30, rhr <= 120 {
                restingOut.append(ShortcutMetricSample(value: Double(rhr), date: anchorDateStr))
            }
            if !spo2AlreadyExported,
               let spo2DateStr = inSleepDateStr,
               let spo2 = spo2Val, spo2 >= 70, spo2 <= 100 {
                let r = (spo2 * 10.0).rounded() / 10.0
                spo2Out.append(ShortcutMetricSample(value: r, date: spo2DateStr))
            }
            if !sameWake || prevParts?[2] != respPart,
               let resp = d?.respRateBpm, resp >= 6, resp <= 40 {
                let r = (resp * 10.0).rounded() / 10.0
                respOut.append(ShortcutMetricSample(value: r, date: anchorDateStr))
            }
            if !sameWake || prevParts?[3] != tempPart,
               let c = tempC, c >= 30.0, c <= 42.0 {
                let f = ((c * 9.0 / 5.0 + 32.0) * 10.0).rounded() / 10.0
                tempOut.append(ShortcutMetricSample(value: f, date: anchorDateStr))
            }

            if !sameWake || exportSessions.count > prevSleepCount {
                for s in exportSessions {
                    sleepOut.append(contentsOf: decodeSleepSamples(session: s, timeZone: timeZone))
                }
            }

            updatedSigs[day] = nextSig
        }

        let totalSamples = hrAgg.samples.count + windowed.hrv.count + windowed.steps.count
            + restingOut.count + spo2Out.count + respOut.count + tempOut.count + sleepOut.count

        let generatedAt = formatLocalTimestamp(nowTs, timeZone: timeZone)
        let hrvLabel = exportHrvAsRmssd ? "RMSSD" : "SDNN"
        let modelLabel = StrapProtocolAdapter.displayName(for: family)
        let hrCutoffDate = formatLocalTimestamp(hrLookbackStart, timeZone: timeZone)
        let cutoffDate = formatLocalTimestamp(lookbackStart, timeZone: timeZone)

        let freshPayload: ShortcutHealthExportPayload
        if totalSamples > 0 {
            freshPayload = ShortcutHealthExportPayload(
                version: 1,
                generatedAt: generatedAt,
                hrvFormat: hrvLabel,
                strapModel: modelLabel,
                hasNewData: true,
                sampleCount: totalSamples,
                heartRate: hrAgg.samples,
                hrv: windowed.hrv,
                steps: windowed.steps,
                restingHr: restingOut,
                spo2: spo2Out,
                respiratoryRate: respOut,
                bodyTempF: tempOut,
                sleep: sleepOut
            )
        } else {
            freshPayload = .empty(generatedAt: generatedAt, hrvFormat: hrvLabel, strapModel: modelLabel)
        }

        let fileURL = directory.appendingPathComponent(fileName)
        let existingPending = readPendingPayload(from: fileURL)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let returnedPayload: ShortcutHealthExportPayload
        let returnedJsonString: String

        if consumePendingFile {
            if let existingPending {
                returnedPayload = mergePayloads(
                    existing: existingPending,
                    incoming: freshPayload,
                    generatedAt: generatedAt,
                    hrvFormat: hrvLabel,
                    strapModel: modelLabel,
                    hrCutoffDate: hrCutoffDate,
                    cutoffDate: cutoffDate
                )
            } else {
                returnedPayload = freshPayload
            }
            let returnedData = try encoder.encode(returnedPayload)
            guard let str = String(data: returnedData, encoding: .utf8) else {
                throw NSError(domain: "RelaySync.ShortcutExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "UTF-8 encode failed"])
            }
            returnedJsonString = str

            // Flush drop file to empty so subsequent Shortcut runs never duplicate this consumed batch.
            let emptyData = try encoder.encode(ShortcutHealthExportPayload.empty(
                generatedAt: generatedAt,
                hrvFormat: hrvLabel,
                strapModel: modelLabel
            ))
            try emptyData.write(to: fileURL, options: [.atomic])
        } else if totalSamples > 0 {
            if let existingPending {
                returnedPayload = mergePayloads(
                    existing: existingPending,
                    incoming: freshPayload,
                    generatedAt: generatedAt,
                    hrvFormat: hrvLabel,
                    strapModel: modelLabel,
                    hrCutoffDate: hrCutoffDate,
                    cutoffDate: cutoffDate
                )
            } else {
                returnedPayload = freshPayload
            }
            let jsonData = try encoder.encode(returnedPayload)
            guard let str = String(data: jsonData, encoding: .utf8) else {
                throw NSError(domain: "RelaySync.ShortcutExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "UTF-8 encode failed"])
            }
            returnedJsonString = str
            // Atomic write — if destination directory doesn't exist or fails, throw BEFORE advancing watermarks.
            try jsonData.write(to: fileURL, options: [.atomic])
        } else if let existingPending {
            // Preserve unconsumed samples on disk — background timers, syncNow(), and Run Shortcut
            // must NEVER wipe a ready batch with an empty payload before Shortcuts reads it.
            returnedPayload = existingPending
            let jsonData = try encoder.encode(existingPending)
            guard let str = String(data: jsonData, encoding: .utf8) else {
                throw NSError(domain: "RelaySync.ShortcutExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "UTF-8 encode failed"])
            }
            returnedJsonString = str
        } else {
            returnedPayload = freshPayload
            let jsonData = try encoder.encode(freshPayload)
            guard let str = String(data: jsonData, encoding: .utf8) else {
                throw NSError(domain: "RelaySync.ShortcutExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "UTF-8 encode failed"])
            }
            returnedJsonString = str
            try jsonData.write(to: fileURL, options: [.atomic])
        }

        // Advance watermarks ONLY up to the latest exported minute/window (never `now`) so
        // historical strap-flash minutes awaiting the next BLE offload are never skipped.
        let advancedHrWatermark: Int?
        if let latestHrMinute = hrAgg.latestMinuteStart {
            let nextHr = latestHrMinute + hrBucketSeconds
            defaults.set(nextHr, forKey: hrWmKey)
            advancedHrWatermark = nextHr
        } else {
            advancedHrWatermark = savedHrWatermark > 0 ? savedHrWatermark : nil
        }

        let advancedWatermark: Int?
        if let latestWin = windowed.latestWindowStart {
            let nextWin = latestWin + windowSeconds
            defaults.set(nextWin, forKey: wmKey)
            advancedWatermark = nextWin
        } else {
            advancedWatermark = savedWatermark > 0 ? savedWatermark : nil
        }

        if updatedSigs != savedSigs {
            // Keep only recent 21 days in UserDefaults to avoid unbounded growth
            let sortedEntries = updatedSigs.sorted { $0.key > $1.key }
            let recentEntries = Array(sortedEntries.prefix(21))
            let pruned = Dictionary(uniqueKeysWithValues: recentEntries)
            defaults.set(pruned, forKey: sigKey)
        }

        let compactEncoder = JSONEncoder()
        compactEncoder.outputFormatting = [.sortedKeys]
        let compactData = try compactEncoder.encode(returnedPayload)
        guard let compactStr = String(data: compactData, encoding: .utf8) else {
            throw NSError(domain: "RelaySync.ShortcutExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "UTF-8 encode failed"])
        }

        return ExportResult(
            payload: returnedPayload,
            jsonString: returnedJsonString,
            compactJsonString: compactStr,
            fileURL: fileURL,
            newHrWatermark: advancedHrWatermark,
            newWindowWatermark: advancedWatermark,
            diagnostics: ExportDiagnostics(
                eligibleWindows: max(0, (completeEnd - fromTs) / windowSeconds),
                hadWatermark: savedHrWatermark > 0 || savedWatermark > 0,
                heartRateBuckets: hrBuckets.count,
                rrIntervals: rrRows.count,
                stepRows: stepRows.count,
                dailyRows: dailies.count,
                sleepSessions: sessions.count
            )
        )
    }

    // MARK: - Pending File Preservation & Merging

    private static func readPendingPayload(from fileURL: URL) -> ShortcutHealthExportPayload? {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(ShortcutHealthExportPayload.self, from: data),
              decoded.hasNewData,
              decoded.sampleCount > 0 else {
            return nil
        }
        return decoded
    }

    private static func mergeMetricSamples(
        _ existing: [ShortcutMetricSample],
        _ incoming: [ShortcutMetricSample],
        cutoffDate: String
    ) -> [ShortcutMetricSample] {
        var byDate: [String: ShortcutMetricSample] = [:]
        for s in existing where s.date >= cutoffDate {
            byDate[s.date] = s
        }
        for s in incoming where s.date >= cutoffDate {
            byDate[s.date] = s
        }
        return byDate.keys.sorted().compactMap { byDate[$0] }
    }

    /// Deduplicates once-per-morning vitals (`spo2`) by local calendar day (`yyyy-MM-dd`) so an
    /// unconsumed drop file never accumulates multiple Blood Oxygen samples for the same morning.
    private static func mergeSingleDailyMetricSamples(
        _ existing: [ShortcutMetricSample],
        _ incoming: [ShortcutMetricSample],
        cutoffDate: String
    ) -> [ShortcutMetricSample] {
        var byDay: [String: ShortcutMetricSample] = [:]
        for s in existing where s.date >= cutoffDate {
            let dayKey = String(s.date.prefix(10))
            byDay[dayKey] = s
        }
        for s in incoming where s.date >= cutoffDate {
            let dayKey = String(s.date.prefix(10))
            if byDay[dayKey] == nil {
                byDay[dayKey] = s
            }
        }
        return byDay.keys.sorted().compactMap { byDay[$0] }
    }

    private static func mergeSleepSamples(
        _ existing: [ShortcutSleepSample],
        _ incoming: [ShortcutSleepSample],
        cutoffDate: String
    ) -> [ShortcutSleepSample] {
        var byKey: [String: ShortcutSleepSample] = [:]
        for s in existing where s.end >= cutoffDate {
            byKey["\(s.stage)|\(s.start)|\(s.end)"] = s
        }
        for s in incoming where s.end >= cutoffDate {
            byKey["\(s.stage)|\(s.start)|\(s.end)"] = s
        }
        return byKey.values.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.end != $1.end { return $0.end < $1.end }
            return $0.stage < $1.stage
        }
    }

    private static func mergePayloads(
        existing: ShortcutHealthExportPayload,
        incoming: ShortcutHealthExportPayload,
        generatedAt: String,
        hrvFormat: String,
        strapModel: String,
        hrCutoffDate: String,
        cutoffDate: String
    ) -> ShortcutHealthExportPayload {
        let hr = mergeMetricSamples(existing.heartRate, incoming.heartRate, cutoffDate: hrCutoffDate)
        let hrv = mergeMetricSamples(existing.hrv, incoming.hrv, cutoffDate: cutoffDate)
        let steps = mergeMetricSamples(existing.steps, incoming.steps, cutoffDate: cutoffDate)
        let resting = mergeMetricSamples(existing.restingHr, incoming.restingHr, cutoffDate: cutoffDate)
        let spo2 = mergeSingleDailyMetricSamples(existing.spo2, incoming.spo2, cutoffDate: cutoffDate)
        let resp = mergeMetricSamples(existing.respiratoryRate, incoming.respiratoryRate, cutoffDate: cutoffDate)
        let temp = mergeMetricSamples(existing.bodyTempF, incoming.bodyTempF, cutoffDate: cutoffDate)
        let sleep = mergeSleepSamples(existing.sleep, incoming.sleep, cutoffDate: cutoffDate)
        let count = hr.count + hrv.count + steps.count + resting.count + spo2.count + resp.count + temp.count + sleep.count
        if count == 0 {
            return .empty(generatedAt: generatedAt, hrvFormat: hrvFormat, strapModel: strapModel)
        }
        return ShortcutHealthExportPayload(
            version: 1,
            generatedAt: generatedAt,
            hrvFormat: hrvFormat,
            strapModel: strapModel,
            hasNewData: true,
            sampleCount: count,
            heartRate: hr,
            hrv: hrv,
            steps: steps,
            restingHr: resting,
            spo2: spo2,
            respiratoryRate: resp,
            bodyTempF: temp,
            sleep: sleep
        )
    }

    // MARK: - Sleep Stage Decoding

    private struct RawStageSegment: Decodable {
        let start: Int
        let end: Int
        let stage: String
    }

    static func decodeSleepSamples(session: CachedSleepSession, timeZone: TimeZone = .current) -> [ShortcutSleepSample] {
        var result: [ShortcutSleepSample] = []
        guard session.endTs > session.effectiveStartTs else { return result }

        // Always include the outer In Bed envelope
        result.append(ShortcutSleepSample(
            stage: "In Bed",
            start: formatLocalTimestamp(session.effectiveStartTs, timeZone: timeZone),
            end: formatLocalTimestamp(session.endTs, timeZone: timeZone)
        ))

        if let json = session.stagesJSON,
           let data = json.data(using: .utf8),
           let segments = try? JSONDecoder().decode([RawStageSegment].self, from: data),
           !segments.isEmpty {
            for seg in segments where seg.end > seg.start {
                let stageLabel: String
                switch seg.stage.lowercased() {
                case "deep", "sws": stageLabel = "Asleep Deep"
                case "rem":         stageLabel = "Asleep REM"
                case "light", "core": stageLabel = "Asleep Core"
                case "awake", "wake": stageLabel = "Awake"
                default:            stageLabel = "Asleep"
                }
                result.append(ShortcutSleepSample(
                    stage: stageLabel,
                    start: formatLocalTimestamp(seg.start, timeZone: timeZone),
                    end: formatLocalTimestamp(seg.end, timeZone: timeZone)
                ))
            }
        } else {
            result.append(ShortcutSleepSample(
                stage: "Asleep",
                start: formatLocalTimestamp(session.effectiveStartTs, timeZone: timeZone),
                end: formatLocalTimestamp(session.endTs, timeZone: timeZone)
            ))
        }
        return result
    }
}
