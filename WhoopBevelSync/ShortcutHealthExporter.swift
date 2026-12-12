import Foundation
import WhoopProtocol
import WhoopStore
import StrandAnalytics

/// Compile-time edition flag so `RelaySyncFree` (Free Apple ID / AltStore / SideStore)
/// runs with zero HealthKit or App Group entitlements while sharing 100% of the BLE,
/// SQLite, sleep-staging, HRV, and smart-alarm engine.
enum RelaySyncBuild {
    #if RELAYSYNC_FREE
    static let isFreeEdition = true
    #else
    static let isFreeEdition = false
    #endif
}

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
}

extension WhoopStore: ShortcutHealthExportSource {}

// MARK: - Exporter

enum ShortcutHealthExporter {
    static let fileName = "relaysync_sync.json"
    static let windowSeconds = 900          // 15-minute completed windows
    static let defaultLookbackDays = 7
    static let defaultShortcutName = "RelaySyncImport"
    static let bundledShortcutResourceName = "RelaySyncImport"

    /// 1-tap iCloud Shortcut share link (`https://www.icloud.com/shortcuts/...`).
    /// Tapping "Install RelaySync Import Shortcut" jumps straight into Apple Shortcuts' Add screen.
    /// Falls back to the bundled Apple-signed `RelaySyncImport.shortcut` if cleared.
    static let iCloudShortcutURLString: String? = "https://www.icloud.com/shortcuts/46de7b2caa65431eb151fe542471be1b"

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

    static func windowWatermarkKey(deviceId: String) -> String {
        "wbs.shortcut.windowWatermark.v1.\(deviceId)"
    }

    static func dailySignaturesKey(deviceId: String) -> String {
        "wbs.shortcut.dailySignatures.v1.\(deviceId)"
    }

    /// URL scheme that launches the user's "RelaySync Import" Shortcut from the foreground.
    static func runShortcutURL(name: String = defaultShortcutName) -> URL? {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        return URL(string: "shortcuts://run-shortcut?name=\(encoded)")
    }

    struct ExportResult: Equatable {
        let payload: ShortcutHealthExportPayload
        let jsonString: String
        let fileURL: URL
        let newWindowWatermark: Int?
    }

    /// Resets export watermarks so the next export emits the last 7 days cleanly.
    static func resetWatermarks(deviceId: String, defaults: UserDefaults = .standard) {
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

    /// Pure 15-minute window aggregation for HR, clean RMSSD/SDNN HRV, and wrapped u16 step deltas.
    static func aggregateWindows(
        hr: [HRBucket],
        rr: [RRInterval],
        steps: [StepSample],
        from windowStart: Int,
        to windowEnd: Int,
        exportHrvAsRmssd: Bool,
        supportsSteps: Bool,
        timeZone: TimeZone = .current
    ) -> (
        heartRate: [ShortcutMetricSample],
        hrv: [ShortcutMetricSample],
        steps: [ShortcutMetricSample]
    ) {
        guard windowEnd > windowStart else { return ([], [], []) }

        // 1. Heart rate per 15-min window
        var hrByWindow: [Int: [Double]] = [:]
        for b in hr where b.ts >= windowStart && b.ts < windowEnd && b.bpm >= 30 && b.bpm <= 230 {
            let w = (b.ts / windowSeconds) * windowSeconds
            hrByWindow[w, default: []].append(b.bpm)
        }
        let hrOut: [ShortcutMetricSample] = hrByWindow.keys.sorted().compactMap { w -> ShortcutMetricSample? in
            guard let vals = hrByWindow[w], !vals.isEmpty else { return nil }
            let mean = (vals.reduce(0, +) / Double(vals.count)).rounded()
            return ShortcutMetricSample(value: mean, date: formatLocalTimestamp(w, timeZone: timeZone))
        }

        // 2. Clean HRV per 15-min window (matches RelaySync's exact RMSSD / 60s-median SDNN filter)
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
            let rounded = (ms * 10.0).rounded() / 10.0
            return ShortcutMetricSample(value: rounded, date: formatLocalTimestamp(w, timeZone: timeZone))
        }

        // 3. Cumulative u16 step counter deltas (WHOOP 5.0 / MG only; WHOOP 4.0 omits steps)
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
                return ShortcutMetricSample(value: Double(total), date: formatLocalTimestamp(w, timeZone: timeZone))
            }
        }

        return (hrOut, hrvOut, stepsOut)
    }

    /// Exports only newly completed windows and newly scored / extended sleep nights to
    /// `<directory>/relaysync_sync.json`.
    ///
    /// Guarantees:
    /// - **Advance-only-on-success:** If reading or writing fails, watermarks are untouched.
    /// - **Full-file replace & empty-flush:** If nothing new exists, writes `has_new_data: false`
    ///   with empty arrays so repeated Shortcut automations ("When Bevel is Opened") never
    ///   re-import old rows into Apple Health.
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
        includeSleep: Bool = true
    ) async throws -> ExportResult {
        let nowTs = Int(now.timeIntervalSince1970)
        // Align upper bound to the latest COMPLETE 15-minute window so an in-progress window isn't split.
        let completeEnd = (nowTs / windowSeconds) * windowSeconds
        let lookbackStart = completeEnd - (defaultLookbackDays * 86_400)

        let wmKey = windowWatermarkKey(deviceId: deviceId)
        let savedWatermark = defaults.integer(forKey: wmKey)
        let fromTs = max(savedWatermark, lookbackStart)

        let hrBuckets: [HRBucket]
        let rrRows: [RRInterval]
        let stepRows: [StepSample]
        if completeEnd > fromTs {
            hrBuckets = try await source.hrBuckets(deviceId: deviceId, from: fromTs, to: completeEnd, bucketSeconds: windowSeconds)
            rrRows = try await source.rrIntervals(deviceId: deviceId, from: fromTs, to: completeEnd, limit: 300_000)
            // Pull one window earlier for steps so we have the prior counter reference for the first delta.
            stepRows = StrapProtocolAdapter.supportsSteps(for: family)
                ? try await source.stepSamples(deviceId: deviceId, from: max(0, fromTs - windowSeconds), to: completeEnd, limit: 150_000)
                : []
        } else {
            hrBuckets = []
            rrRows = []
            stepRows = []
        }

        let windowed = aggregateWindows(
            hr: hrBuckets,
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
        let sessions = includeSleep
            ? try await source.sleepSessions(deviceId: computedDeviceId, from: lookbackStart, to: nowTs, limit: 100)
            : []

        let sigKey = dailySignaturesKey(deviceId: deviceId)
        let savedSigs = defaults.dictionary(forKey: sigKey) as? [String: String] ?? [:]
        var updatedSigs = savedSigs

        var restingOut: [ShortcutMetricSample] = []
        var spo2Out: [ShortcutMetricSample] = []
        var respOut: [ShortcutMetricSample] = []
        var tempOut: [ShortcutMetricSample] = []
        var sleepOut: [ShortcutSleepSample] = []

        // Group sleep sessions by wake-day local date so each night's vitals anchor cleanly to wake time.
        var sessionsByDay: [String: [CachedSleepSession]] = [:]
        for s in sessions where s.endTs > s.effectiveStartTs {
            let wakeDay = formatDayString(Date(timeIntervalSince1970: TimeInterval(s.endTs)), timeZone: timeZone)
            sessionsByDay[wakeDay, default: []].append(s)
        }

        let allDays = Set(dailies.map(\.day)).union(sessionsByDay.keys).sorted()
        let dailyMap = Dictionary(uniqueKeysWithValues: dailies.map { ($0.day, $0) })

        for day in allDays {
            let d = dailyMap[day]
            let daySessions = (sessionsByDay[day] ?? []).sorted { $0.effectiveStartTs < $1.effectiveStartTs }
            let primaryEnd = daySessions.last?.endTs

            let tempC: Double? = includeBodyTemp ? d?.skinTempC : nil
            let rhrPart: String = d?.restingHr.map(String.init) ?? "-"
            let spo2Part: String = d?.spo2Pct.map { String(format: "%.1f", $0) } ?? "-"
            let respPart: String = d?.respRateBpm.map { String(format: "%.1f", $0) } ?? "-"
            let tempPart: String = tempC.map { String(format: "%.2f", $0) } ?? "-"
            let endPart: String = primaryEnd.map(String.init) ?? "-"
            let countPart: String = String(daySessions.count)
            let sig = "\(rhrPart)|\(spo2Part)|\(respPart)|\(tempPart)|\(endPart)|\(countPart)"

            guard savedSigs[day] != sig else { continue }
            guard d?.restingHr != nil || d?.spo2Pct != nil || d?.respRateBpm != nil || tempC != nil || !daySessions.isEmpty else {
                continue
            }

            // Anchor overnight scalar vitals to wake time (or 07:00 local if no sleep session cached)
            let anchorDateStr: String
            if let endTs = primaryEnd {
                anchorDateStr = formatLocalTimestamp(endTs, timeZone: timeZone)
            } else {
                anchorDateStr = "\(day) 07:00"
            }

            if let rhr = d?.restingHr, rhr >= 30, rhr <= 120 {
                restingOut.append(ShortcutMetricSample(value: Double(rhr), date: anchorDateStr))
            }
            if let spo2 = d?.spo2Pct, spo2 >= 70, spo2 <= 100 {
                let r = (spo2 * 10.0).rounded() / 10.0
                spo2Out.append(ShortcutMetricSample(value: r, date: anchorDateStr))
            }
            if let resp = d?.respRateBpm, resp >= 6, resp <= 40 {
                let r = (resp * 10.0).rounded() / 10.0
                respOut.append(ShortcutMetricSample(value: r, date: anchorDateStr))
            }
            if let c = tempC, c >= 30.0, c <= 42.0 {
                let f = ((c * 9.0 / 5.0 + 32.0) * 10.0).rounded() / 10.0
                tempOut.append(ShortcutMetricSample(value: f, date: anchorDateStr))
            }

            for s in daySessions {
                sleepOut.append(contentsOf: decodeSleepSamples(session: s, timeZone: timeZone))
            }

            updatedSigs[day] = sig
        }

        let totalSamples = windowed.heartRate.count + windowed.hrv.count + windowed.steps.count
            + restingOut.count + spo2Out.count + respOut.count + tempOut.count + sleepOut.count

        let generatedAt = formatLocalTimestamp(nowTs, timeZone: timeZone)
        let hrvLabel = exportHrvAsRmssd ? "RMSSD" : "SDNN"
        let modelLabel = StrapProtocolAdapter.displayName(for: family)

        let payload: ShortcutHealthExportPayload
        if totalSamples > 0 {
            payload = ShortcutHealthExportPayload(
                version: 1,
                generatedAt: generatedAt,
                hrvFormat: hrvLabel,
                strapModel: modelLabel,
                hasNewData: true,
                sampleCount: totalSamples,
                heartRate: windowed.heartRate,
                hrv: windowed.hrv,
                steps: windowed.steps,
                restingHr: restingOut,
                spo2: spo2Out,
                respiratoryRate: respOut,
                bodyTempF: tempOut,
                sleep: sleepOut
            )
        } else {
            payload = .empty(generatedAt: generatedAt, hrvFormat: hrvLabel, strapModel: modelLabel)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonData = try encoder.encode(payload)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw NSError(domain: "RelaySync.ShortcutExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "UTF-8 encode failed"])
        }

        // Atomic write — if destination directory doesn't exist or fails, throw BEFORE advancing watermarks.
        let fileURL = directory.appendingPathComponent(fileName)
        try jsonData.write(to: fileURL, options: [.atomic])

        // Advance watermarks ONLY AFTER the atomic write succeeds.
        let advancedWatermark: Int?
        if completeEnd > fromTs && (!windowed.heartRate.isEmpty || !windowed.hrv.isEmpty || !windowed.steps.isEmpty) {
            defaults.set(completeEnd, forKey: wmKey)
            advancedWatermark = completeEnd
        } else if savedWatermark == 0 && completeEnd > 0 {
            defaults.set(completeEnd, forKey: wmKey)
            advancedWatermark = completeEnd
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

        return ExportResult(
            payload: payload,
            jsonString: jsonString,
            fileURL: fileURL,
            newWindowWatermark: advancedWatermark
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
