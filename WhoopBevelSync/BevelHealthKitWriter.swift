import Foundation
import HealthKit
import WhoopProtocol
import WhoopStore
import StrandAnalytics
import StrandImport

/// Live Apple Health writer tailored specifically for Bevel + WHOOP 5.0.
///
/// Writes:
/// - **Live (every 1–5 min):**
///   - 1-minute mean Heart Rate (`.heartRate`)
///   - Beat-to-beat R-R Heartbeat Series (`HKHeartbeatSeriesSample`) → enables **Bevel native RMSSD**!
///   - 5-minute windowed HRV SDNN (`.heartRateVariabilitySDNN`) → feeds Bevel Stress + SDNN Recovery
///   - Incremental Steps (`.stepCount`) from WHOOP 5.0 `@57` counter (delta-only, never double-counts)
/// - **On every offload / sleep completion:**
///   - Full staged Sleep Analysis (`.inBed`, `.asleepCore`, `.asleepDeep`, `.asleepREM`, `.awake`)
///   - Resting Heart Rate (`.restingHeartRate`), Blood Oxygen (`.oxygenSaturation`), Respiratory Rate (`.respiratoryRate`)
///   - Optional Skin/Body Temperature (`.bodyTemperature`, opt-in toggle — `.appleSleepingWristTemperature` is Apple Watch-only and crashes if requested to share)
///   - Auto-detected Workouts (`HKWorkoutBuilder` + `activeEnergyBurned`)
@MainActor
final class BevelHealthKitWriter: ObservableObject {

    enum AuthState: Equatable {
        case unknown
        case unavailable
        case authorized
        case denied
    }

    @Published private(set) var authState: AuthState = .unknown
    @Published private(set) var lastLiveWriteAt: Date?
    @Published private(set) var lastFullWriteAt: Date?
    @Published private(set) var liveSamplesWrittenToday: Int = 0
    @Published private(set) var writtenHRVBucketCount: Int = 0
    @Published private(set) var lastError: String?

    private let healthStore = HKHealthStore()
    private let deviceId: String

    // Cursor keys in UserDefaults so live writes stay fast & idempotent.
    private var hrCursorKey: String { "wbs.hrCursor.v1.\(deviceId)" }
    private var rrSeriesCursorKey: String { "wbs.rrSeriesCursor.v1.\(deviceId)" }
    private var writtenRRBucketsKey: String { "wbs.writtenRRBuckets.v5.\(deviceId)" }
    private var hrvCleanMigratedKey: String { "wbs.hrvCleanMigrated.v5.\(deviceId)" }
    private var prunedSleepNightsKey: String { "wbs.prunedSleepNights.v5.\(deviceId)" }
    private var stepCounterKey: String { "wbs.lastStepCounter.v1.\(deviceId)" }
    @Published private(set) var lastHRVFilterSummary: String = ""

    /// Forces a clean purge + rewrite of the app's HRV series & SDNN on the next sync (e.g. when toggling Deep Sleep HRV).
    func invalidateHRVMigration() {
        UserDefaults.standard.set(false, forKey: hrvCleanMigratedKey)
        UserDefaults.standard.removeObject(forKey: writtenRRBucketsKey)
        UserDefaults.standard.removeObject(forKey: prunedSleepNightsKey)
    }
    private var stepCounterDayKey: String { "wbs.lastStepDay.v1.\(deviceId)" }

    /// Never request share permission for `.appleSleepingWristTemperature` — HealthKit throws an
    /// uncatchable ObjC `NSInvalidArgumentException` for third-party apps.
    private static let writeDenied: Set<HKQuantityTypeIdentifier> = [.appleSleepingWristTemperature]

    init(deviceId: String) {
        self.deviceId = deviceId
        if !HKHealthStore.isHealthDataAvailable() {
            authState = .unavailable
        } else {
            refreshAuthStatus()
        }
    }

    private var shareTypes: Set<HKSampleType> {
        let quantityIds: [HKQuantityTypeIdentifier] = [
            .heartRate,
            .restingHeartRate,
            .heartRateVariabilitySDNN,
            .oxygenSaturation,
            .respiratoryRate,
            .stepCount,
            .activeEnergyBurned,
            .bodyTemperature,
        ]
        var types = Set<HKSampleType>()
        for id in quantityIds where !Self.writeDenied.contains(id) {
            if let q = HKObjectType.quantityType(forIdentifier: id) { types.insert(q) }
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            types.insert(sleep)
        }
        types.insert(HKSeriesType.heartbeat())
        types.insert(HKObjectType.workoutType())
        return types
    }

    private var readTypes: Set<HKObjectType> {
        // Minimal read access so we can reconcile our own previously written samples.
        Set(shareTypes.map { $0 as HKObjectType })
    }

    func requestAuthorization() async {
        guard HKHealthStore.isHealthDataAvailable() else {
            authState = .unavailable
            return
        }
        do {
            try await healthStore.requestAuthorization(toShare: shareTypes, read: readTypes)
            refreshAuthStatus()
            lastError = nil
        } catch {
            authState = .denied
            lastError = "HealthKit authorization failed: \(error.localizedDescription)"
        }
    }

    func refreshAuthStatus() {
        guard HKHealthStore.isHealthDataAvailable() else {
            authState = .unavailable
            return
        }
        let anyGranted = shareTypes.contains { healthStore.authorizationStatus(for: $0) == .sharingAuthorized }
        if anyGranted {
            authState = .authorized
        }
    }

    // MARK: - Live Incremental Sync (runs every 1–5 min while connected)

    /// Flush recent 1-min Heart Rate buckets, beat-to-beat `HKHeartbeatSeriesSample` (for Bevel RMSSD),
    /// 5-min SDNN, and incremental steps to Apple Health.
    func writeLiveIncrement(store: WhoopStore) async -> Int {
        refreshAuthStatus()
        guard authState == .authorized else { return 0 }

        let nowTs = Int(Date().timeIntervalSince1970)
        var writtenCount = 0

        do {
            writtenCount += try await writeRecentHeartRate(store: store, nowTs: nowTs, backfillDays: 2)
            writtenCount += try await writeHeartbeatSeriesAndSDNN(store: store, nowTs: nowTs)
            writtenCount += try await writeIncrementalSteps(store: store, nowTs: nowTs)
            if writtenCount > 0 {
                liveSamplesWrittenToday += writtenCount
                lastLiveWriteAt = Date()
            }
            lastError = nil
        } catch {
            lastError = "Live Apple Health write failed: \(error.localizedDescription)"
        }
        return writtenCount
    }

    // MARK: - Full Offload / Daily Sync (sleep stages, overnight vitals, workouts, 14-day HR)

    func writeFullBackfill(
        store: WhoopStore,
        computedDeviceId: String,
        days: Int = 14,
        includeBodyTemp: Bool = false,
        includeWorkouts: Bool = false,
        includeSleep: Bool = true,
        deepSleepHrvOnly: Bool = true
    ) async {
        refreshAuthStatus()
        guard authState == .authorized else { return }

        let now = Date()
        guard let fromDate = Calendar.current.date(byAdding: .day, value: -days, to: now) else { return }
        let fromTs = Int(fromDate.timeIntervalSince1970)
        let nowTs = Int(now.timeIntervalSince1970)

        do {
            let computedSleeps = (try? await store.sleepSessions(deviceId: computedDeviceId, from: fromTs, to: nowTs, limit: 200)) ?? []
            // Write all detected sleep sessions immediately (no 20-min nightIsStillOpen hold) so
            // morning wake syncs appear in Apple Health & Bevel right away. writeSleepSessions
            // replaces by HKMetadataKeyExternalUUID if a session extends later.
            let allSessions = computedSleeps.sorted { $0.startTs < $1.startTs }

            if includeSleep {
                try await writeSleepSessions(allSessions)
            }
            try await writeOvernightVitals(
                store: store,
                computedDeviceId: computedDeviceId,
                days: days,
                sessions: allSessions,
                holdingDays: [],
                includeBodyTemp: includeBodyTemp
            )
            _ = try await writeRecentHeartRate(store: store, nowTs: nowTs, backfillDays: days)
            _ = try await writeHeartbeatSeriesAndSDNN(
                store: store,
                nowTs: nowTs,
                lookbackHours: max(48, days * 24),
                sessions: allSessions,
                deepSleepHrvOnly: deepSleepHrvOnly
            )
            if includeWorkouts {
                try await writeDetectedWorkouts(store: store, computedDeviceId: computedDeviceId, fromTs: fromTs, toTs: nowTs)
            }

            lastFullWriteAt = Date()
            lastError = nil
        } catch {
            lastError = "Full Apple Health sync failed: \(error.localizedDescription)"
        }
    }

    // MARK: - 1-Minute Continuous Heart Rate

    private func writeRecentHeartRate(store: WhoopStore, nowTs: Int, backfillDays: Int) async throws -> Int {
        guard let type = HKQuantityType.quantityType(forIdentifier: .heartRate),
              healthStore.authorizationStatus(for: type) == .sharingAuthorized else { return 0 }

        let floorTs = nowTs - backfillDays * 86_400
        let cursor = UserDefaults.standard.integer(forKey: hrCursorKey)
        // Re-write a short rolling overlap (15 min for live, 48h for backfill) so late offloads reconcile cleanly.
        let overlapSec = backfillDays > 2 ? 48 * 3600 : 15 * 60
        let windowStart = cursor > 0 ? max(floorTs, cursor - overlapSec) : floorTs

        let buckets = try await store.hrBuckets(deviceId: deviceId, from: windowStart, to: nowTs, bucketSeconds: 60)
        guard !buckets.isEmpty else { return 0 }

        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForSamples(
                withStart: Date(timeIntervalSince1970: TimeInterval(windowStart)),
                end: Date(timeIntervalSince1970: TimeInterval(nowTs) + 60),
                options: []
            ),
        ])
        _ = try? await healthStore.deleteObjects(of: type, predicate: pred)

        let unit = HKUnit.count().unitDivided(by: .minute())
        let samples: [HKQuantitySample] = buckets.map { b in
            let start = Date(timeIntervalSince1970: TimeInterval(b.ts))
            let end = Date(timeIntervalSince1970: TimeInterval(min(b.ts + 60, nowTs)))
            return HKQuantitySample(
                type: type,
                quantity: HKQuantity(unit: unit, doubleValue: b.bpm),
                start: start,
                end: max(start, end)
            )
        }

        var lastSaved = cursor
        var idx = 0
        while idx < samples.count {
            let endIdx = min(idx + 5000, samples.count)
            try await healthStore.save(Array(samples[idx..<endIdx]))
            if let ts = buckets[idx..<endIdx].last?.ts {
                lastSaved = max(lastSaved, ts)
                UserDefaults.standard.set(lastSaved, forKey: hrCursorKey)
            }
            idx = endIdx
        }
        return samples.count
    }

    // MARK: - Beat-to-Beat HKHeartbeatSeriesSample (Bevel RMSSD) + 5-min SDNN

    /// Groups recent R-R intervals into 5-minute windows and writes:
    /// 1. `HKHeartbeatSeriesSample` (beat-to-beat timestamps) so Bevel can compute native **RMSSD**!
    /// 2. `HKQuantitySample(.heartRateVariabilitySDNN)` computed via NOOP's `HRVAnalyzer.analyze` so
    ///    Apple Health and Bevel's SDNN/Stress views stay continuously up to date.
    private func writeHeartbeatSeriesAndSDNN(
        store: WhoopStore,
        nowTs: Int,
        lookbackHours: Int = 2,
        sessions: [CachedSleepSession] = [],
        deepSleepHrvOnly: Bool = true
    ) async throws -> Int {
        let seriesType = HKSeriesType.heartbeat()
        let sdnnType = HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN)
        let canWriteSeries = healthStore.authorizationStatus(for: seriesType) == .sharingAuthorized
        let canWriteSDNN = sdnnType.map { healthStore.authorizationStatus(for: $0) == .sharingAuthorized } ?? false
        guard canWriteSeries || canWriteSDNN else { return 0 }

        // One-time v5 cleanup (or after toggling Deep Sleep HRV): purge earlier heartbeat series
        // & SDNN samples written by this app (last 14 days) so clean filtered buckets replace them.
        var deletedSeries = 0
        var deletedSDNN = 0
        if !UserDefaults.standard.bool(forKey: hrvCleanMigratedKey) {
            let cutoffDate = Date(timeIntervalSince1970: TimeInterval(nowTs - 14 * 86_400))
            let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
                HKQuery.predicateForObjects(from: HKSource.default()),
                HKQuery.predicateForSamples(withStart: cutoffDate, end: Date().addingTimeInterval(3600), options: []),
            ])
            if canWriteSeries {
                do {
                    deletedSeries = try await healthStore.deleteObjects(of: seriesType, predicate: pred)
                } catch {
                    lastError = "HRV v5 series delete failed: \(error.localizedDescription)"
                }
            }
            if canWriteSDNN, let sdnnType {
                do {
                    deletedSDNN = try await healthStore.deleteObjects(of: sdnnType, predicate: pred)
                } catch {
                    lastError = "HRV v5 SDNN delete failed: \(error.localizedDescription)"
                }
            }
            UserDefaults.standard.removeObject(forKey: writtenRRBucketsKey)
            UserDefaults.standard.removeObject(forKey: prunedSleepNightsKey)
            UserDefaults.standard.set(true, forKey: hrvCleanMigratedKey)
        }

        // Build scored sleep spans + deep-sleep spans (WHOOP / NOOP #141 style: anchor overnight
        // HRV to Slow-Wave / Deep sleep so REM & tossing/turning don't inflate Bevel RMSSD ~2x).
        var sleepSpans: [(start: Int, end: Int)] = []
        var deepSpans: [(start: Int, end: Int)] = []
        if deepSleepHrvOnly && !sessions.isEmpty {
            let blocks = sessions.map { SleepStageTotals.NightBlock(start: $0.effectiveStartTs, end: $0.endTs) }
            let groups = SleepStageTotals.bridgedNightGroups(blocks, offsetSec: TimeZone.current.secondsFromGMT())
                .map { g in
                    g.indices.map { i -> HealthWriteback.SleepFragment in
                        let s = sessions[i]
                        return .init(
                            startTs: s.startTs,
                            effectiveStartTs: s.effectiveStartTs,
                            endTs: s.endTs,
                            stagesJSON: s.stagesJSON
                        )
                    }
                }
            for entry in HealthWriteback.mergedSleepPlan(groups: groups) {
                sleepSpans.append((start: entry.spanStart, end: entry.spanEnd))
                for seg in entry.intervals where seg.kind == .deep {
                    deepSpans.append((start: seg.start, end: seg.end))
                }
            }
        }

        let windowSec = 300 // 5-minute HRV buckets
        let fromTs = nowTs - lookbackHours * 3600
        // Only finalize completed 5-minute buckets so we don't write partial windows.
        let completedCutoff = (nowTs / windowSec) * windowSec
        guard completedCutoff > fromTs else { return 0 }

        let rrRows = try await store.rrIntervals(deviceId: deviceId, from: fromTs, to: completedCutoff, limit: 200_000)
        guard !rrRows.isEmpty else { return 0 }

        // Track written 5-minute bucket starts in a Set (pruned to 7 days) instead of a monotonic
        // cursor so overnight historical offload buckets that arrive AFTER a morning live bucket
        // are never skipped.
        let pruneFloor = nowTs - 7 * 86_400
        var writtenBuckets = Set(
            (UserDefaults.standard.array(forKey: writtenRRBucketsKey) as? [Int] ?? [])
                .filter { $0 >= pruneFloor }
        )

        // When a newly scored sleep night arrives after overnight live syncs, ALWAYS purge any
        // earlier live buckets written inside that sleep span so only Deep / calm-sleep HRV remains.
        var prunedNights = Set(
            (UserDefaults.standard.array(forKey: prunedSleepNightsKey) as? [Int] ?? [])
                .filter { $0 >= pruneFloor }
        )
        if deepSleepHrvOnly && !sleepSpans.isEmpty {
            var prunedChanged = false
            for span in sleepSpans where !prunedNights.contains(span.start) {
                let spanPred = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    HKQuery.predicateForObjects(from: HKSource.default()),
                    HKQuery.predicateForSamples(
                        withStart: Date(timeIntervalSince1970: TimeInterval(span.start)),
                        end: Date(timeIntervalSince1970: TimeInterval(span.end)),
                        options: []
                    ),
                ])
                if canWriteSeries {
                    deletedSeries += (try? await healthStore.deleteObjects(of: seriesType, predicate: spanPred)) ?? 0
                }
                if canWriteSDNN, let sdnnType {
                    deletedSDNN += (try? await healthStore.deleteObjects(of: sdnnType, predicate: spanPred)) ?? 0
                }
                // Allow filtered deep/calm buckets inside this span to be freshly written right below.
                writtenBuckets = writtenBuckets.filter { $0 < span.start || $0 >= span.end }
                prunedNights.insert(span.start)
                prunedChanged = true
            }
            if prunedChanged {
                UserDefaults.standard.set(Array(prunedNights), forKey: prunedSleepNightsKey)
            }
        }

        // Group R-R intervals into 5-minute buckets.
        var buckets: [Int: [RRInterval]] = [:]
        for row in rrRows where (300...2000).contains(row.rrMs) {
            let bStart = (row.ts / windowSec) * windowSec
            guard !writtenBuckets.contains(bStart) else { continue }
            buckets[bStart, default: []].append(row)
        }

        // Apply WHOOP-style Deep/Calm Sleep filter per scored sleep span:
        //  1. If explicit `.deep` stage intervals exist (full accel+HR staging), keep ONLY `.deep` buckets.
        //  2. If NO `.deep` stages exist (Coexist / HR-only staging), keep the calmest 30% of in-sleep
        //     buckets ranked by lowest HR-drift (5-min SDNN) & lowest HR — physiologically isolating
        //     Slow-Wave / Deep sleep even without accelerometer data.
        var keptSleepBuckets = 0
        var droppedSleepBuckets = 0
        if deepSleepHrvOnly && !sleepSpans.isEmpty {
            for span in sleepSpans {
                let inSpanKeys = buckets.keys.filter { bStart in
                    let bMid = bStart + windowSec / 2
                    return bMid >= span.start && bMid < span.end
                }
                guard !inSpanKeys.isEmpty else { continue }

                let spanDeepKeys = inSpanKeys.filter { bStart in
                    let bMid = bStart + windowSec / 2
                    return deepSpans.contains { bMid >= $0.start && bMid < $0.end }
                }

                let allowedKeys: Set<Int>
                if !spanDeepKeys.isEmpty {
                    allowedKeys = Set(spanDeepKeys)
                } else {
                    // Coexist / HR-only fallback: rank in-sleep buckets by stillness/calmness
                    // (low 5-min SDNN = steady HR, plus low HR = high meanNN). Keep the calmest 30%.
                    var scored: [(key: Int, calmScore: Double)] = []
                    for key in inSpanKeys {
                        guard let rows = buckets[key], rows.count >= HRVAnalyzer.minBeats else { continue }
                        let a = HRVAnalyzer.analyze(rows)
                        guard a.nClean >= HRVAnalyzer.minBeats,
                              let sdnn = a.sdnn,
                              let meanNN = a.meanNN, meanNN > 0 else { continue }
                        let meanHR = 60_000.0 / meanNN
                        // Lower score = calmer slow-wave sleep (steady HR + lower BPM).
                        let calmScore = sdnn + meanHR * 0.5
                        scored.append((key: key, calmScore: calmScore))
                    }
                    scored.sort { $0.calmScore < $1.calmScore }
                    let keepCount = max(4, Int((Double(scored.count) * 0.30).rounded(.up)))
                    allowedKeys = Set(scored.prefix(keepCount).map(\.key))
                }

                for key in inSpanKeys {
                    if allowedKeys.contains(key) {
                        keptSleepBuckets += 1
                    } else {
                        buckets.removeValue(forKey: key)
                        writtenBuckets.insert(key)
                        droppedSleepBuckets += 1
                    }
                }
            }
        }
        lastHRVFilterSummary = "del=\(deletedSeries)s/\(deletedSDNN)q spans=\(sleepSpans.count) deep=\(deepSpans.count) kept=\(keptSleepBuckets) drop=\(droppedSleepBuckets)"

        var written = 0

        for bStart in buckets.keys.sorted() {
            guard let rawRows = buckets[bStart], rawRows.count >= HRVAnalyzer.minBeats else { continue }
            let rows = rawRows.sorted { $0.ts < $1.ts }
            let analysis = HRVAnalyzer.analyze(rows)
            // Skip noisy motion windows where >35% of beats were rejected or too few clean beats survive.
            let rejectedFraction = Double(rows.count - analysis.nClean) / Double(max(1, rows.count))
            guard analysis.nClean >= HRVAnalyzer.minBeats, rejectedFraction <= 0.35 else {
                writtenBuckets.insert(bStart)
                continue
            }

            let bEnd = bStart + windowSec
            let startDate = Date(timeIntervalSince1970: TimeInterval(bStart))
            let endDate = Date(timeIntervalSince1970: TimeInterval(bEnd))
            var bucketOk = false

            // 1. Write Malik 20% ectopic-filtered HKHeartbeatSeriesSample (for accurate Bevel RMSSD).
            // Any rejected ectopic/artifact beat sets `precededByGap = true` on the next clean beat
            // so Bevel never diffs across an artifact or optical dropout.
            if canWriteSeries {
                do {
                    let rrValues = rows.map { Double($0.rrMs) }
                    let radius = HRVAnalyzer.ectopicWindowRadius
                    let threshold = HRVAnalyzer.ectopicThreshold

                    let builder = HKHeartbeatSeriesBuilder(healthStore: healthStore, device: .local(), start: startDate)
                    var elapsedSec: TimeInterval = 0
                    var previousBeatTs: Int?
                    var previousAcceptedRR: Double?
                    var gapPending = false
                    var cleanWritten = 0

                    for i in 0..<rows.count {
                        let rr = rrValues[i]
                        let lo = max(0, i - radius)
                        let hi = min(rows.count - 1, i + radius)
                        let windowSorted = rrValues[lo...hi].sorted()
                        let localMedian = windowSorted[windowSorted.count / 2]

                        // Reject Malik >20% local-median outliers, WHOOP 500ms fill beats at rest,
                        // and sudden >20% beat-to-beat jumps on adjacent beats.
                        let tsGap = previousBeatTs.map { (rows[i].ts - $0) > 3 } ?? false
                        let isOutlier = abs(rr - localMedian) / max(1.0, localMedian) > threshold
                        let isRestFill = (rows[i].rrMs == 500 && localMedian > 600)
                        let isJump = (!gapPending && !tsGap) && (previousAcceptedRR.map { abs(rr - $0) / max(1.0, $0) > threshold } ?? false)

                        if isOutlier || isRestFill || isJump {
                            gapPending = true
                            continue
                        }

                        // Advance elapsedSec ONLY for accepted clean beats so that even readers
                        // that ignore `precededByGap` never see a giant 1.3-2.5s synthetic interval
                        // spanning a rejected beat.
                        let rrSec = rr / 1000.0
                        elapsedSec += rrSec
                        guard elapsedSec < TimeInterval(windowSec) else { break }

                        let precededByGap = cleanWritten > 0 && (gapPending || tsGap)
                        try await builder.addHeartbeat(at: elapsedSec, precededByGap: precededByGap)
                        previousBeatTs = rows[i].ts
                        previousAcceptedRR = rr
                        gapPending = false
                        cleanWritten += 1
                    }

                    if cleanWritten >= HRVAnalyzer.minBeats && elapsedSec > 10 {
                        try await builder.addMetadata([
                            HKMetadataKeyExternalUUID: "wbs:hbseries:v5:\(bStart)",
                        ])
                        _ = try await builder.finishSeries()
                        written += 1
                        bucketOk = true
                    } else {
                        builder.discard()
                    }
                } catch {
                    lastError = "Heartbeat series bucket \(bStart) failed: \(error.localizedDescription)"
                }
            }

            // 2. Write 5-minute SDNN sample using the median of 60-second sub-windows (matches
            // Apple Watch's 60s SDNN window so slow REM HR drift doesn't inflate SDNN to 80-110ms).
            if canWriteSDNN, let sdnnType {
                var subSDNNs: [Double] = []
                for subIdx in 0..<5 {
                    let subStart = bStart + subIdx * 60
                    let subEnd = subStart + 60
                    let subRows = rows.filter { $0.ts >= subStart && $0.ts < subEnd }
                    if subRows.count >= HRVAnalyzer.minBeats,
                       let subSDNN = HRVAnalyzer.analyze(subRows).sdnn,
                       subSDNN > 1, subSDNN < 400 {
                        subSDNNs.append(subSDNN)
                    }
                }
                let finalSDNN: Double? = {
                    if !subSDNNs.isEmpty {
                        let sorted = subSDNNs.sorted()
                        return sorted[sorted.count / 2]
                    }
                    return analysis.sdnn
                }()
                if let sdnn = finalSDNN, sdnn > 1, sdnn < 400 {
                    do {
                        let key = "wbs:sdnn5m:v5:\(bStart)"
                        let sample = HKQuantitySample(
                            type: sdnnType,
                            quantity: HKQuantity(unit: .secondUnit(with: .milli), doubleValue: sdnn),
                            start: startDate,
                            end: endDate,
                            metadata: [HKMetadataKeyExternalUUID: key]
                        )
                        try await healthStore.save(sample)
                        written += 1
                        bucketOk = true
                    } catch {
                        lastError = "SDNN bucket \(bStart) failed: \(error.localizedDescription)"
                    }
                }
            }

            if bucketOk {
                writtenBuckets.insert(bStart)
            }
        }

        writtenHRVBucketCount = writtenBuckets.count
        if written > 0 {
            UserDefaults.standard.set(Array(writtenBuckets), forKey: writtenRRBucketsKey)
        }
        return written
    }

    // MARK: - Incremental WHOOP 5.0 Steps

    private func writeIncrementalSteps(store: WhoopStore, nowTs: Int) async throws -> Int {
        guard let type = HKQuantityType.quantityType(forIdentifier: .stepCount),
              healthStore.authorizationStatus(for: type) == .sharingAuthorized else { return 0 }

        let today = Self.dayString(Date(timeIntervalSince1970: TimeInterval(nowTs)))
        let startOfDay = Int(Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(nowTs))).timeIntervalSince1970)
        let rows = try await store.stepSamples(deviceId: deviceId, from: startOfDay, to: nowTs, limit: 50_000)
        guard let latest = rows.last else { return 0 }

        let defaults = UserDefaults.standard
        let storedDay = defaults.string(forKey: stepCounterDayKey)
        let lastCounter = storedDay == today ? defaults.integer(forKey: stepCounterKey) : 0
        let delta = latest.counter - lastCounter

        if delta > 0 && delta < 50_000 {
            let end = Date(timeIntervalSince1970: TimeInterval(min(latest.ts, nowTs)))
            let start = end.addingTimeInterval(-60)
            let sample = HKQuantitySample(
                type: type,
                quantity: HKQuantity(unit: .count(), doubleValue: Double(delta)),
                start: start,
                end: end
            )
            try await healthStore.save(sample)
            defaults.set(today, forKey: stepCounterDayKey)
            defaults.set(latest.counter, forKey: stepCounterKey)
            return 1
        } else if storedDay != today {
            defaults.set(today, forKey: stepCounterDayKey)
            defaults.set(latest.counter, forKey: stepCounterKey)
        }
        return 0
    }

    // MARK: - Staged Sleep Sessions (lifted from NOOP's HealthKitBridge)

    private func writeSleepSessions(_ sessions: [CachedSleepSession]) async throws {
        guard let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis),
              healthStore.authorizationStatus(for: type) == .sharingAuthorized else { return }

        let blocks = sessions.map { SleepStageTotals.NightBlock(start: $0.effectiveStartTs, end: $0.endTs) }
        let groups = SleepStageTotals.bridgedNightGroups(blocks, offsetSec: TimeZone.current.secondsFromGMT())
            .map { g in
                g.indices.map { i -> HealthWriteback.SleepFragment in
                    let s = sessions[i]
                    return .init(
                        startTs: s.startTs,
                        effectiveStartTs: s.effectiveStartTs,
                        endTs: s.endTs,
                        stagesJSON: s.stagesJSON
                    )
                }
            }

        var samples: [HKCategorySample] = []
        var keys: [String] = []
        for entry in HealthWriteback.mergedSleepPlan(groups: groups) {
            let key = HealthWriteback.appleHealthSleepKey(startTs: entry.keyStartTs)
            let meta = [HKMetadataKeyExternalUUID: key]
            keys.append(contentsOf: entry.allKeyStartTs.map { HealthWriteback.appleHealthSleepKey(startTs: $0) })
            samples.append(HKCategorySample(
                type: type,
                value: HKCategoryValueSleepAnalysis.inBed.rawValue,
                start: Date(timeIntervalSince1970: TimeInterval(entry.spanStart)),
                end: Date(timeIntervalSince1970: TimeInterval(entry.spanEnd)),
                metadata: meta
            ))
            for seg in entry.intervals {
                let value: HKCategoryValueSleepAnalysis
                switch seg.kind {
                case .awake:       value = .awake
                case .light:       value = .asleepCore
                case .deep:        value = .asleepDeep
                case .rem:         value = .asleepREM
                case .unspecified: value = .asleepUnspecified
                }
                samples.append(HKCategorySample(
                    type: type,
                    value: value.rawValue,
                    start: Date(timeIntervalSince1970: TimeInterval(seg.start)),
                    end: Date(timeIntervalSince1970: TimeInterval(seg.end)),
                    metadata: meta
                ))
            }
        }
        guard !samples.isEmpty else { return }
        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: keys),
        ])
        _ = try? await healthStore.deleteObjects(of: type, predicate: pred)
        try await healthStore.save(samples)
    }

    // MARK: - Overnight Vitals (RHR, SpO₂, Respiratory Rate, optional Body Temp)

    private func writeOvernightVitals(
        store: WhoopStore,
        computedDeviceId: String,
        days: Int,
        sessions: [CachedSleepSession],
        holdingDays: Set<String>,
        includeBodyTemp: Bool
    ) async throws {
        let cal = Calendar.current
        let to = Self.dayString(Date())
        guard let fromDate = cal.date(byAdding: .day, value: -days, to: Date()) else { return }
        let from = Self.dayString(fromDate)

        // Stamp vitals inside the sleep session (midpoint / just before wake) so Bevel's
        // "Entire Sleep" filter picks them up cleanly.
        var sleepStampByDay: [String: Date] = [:]
        for s in sessions where s.endTs > s.effectiveStartTs {
            let wakeDate = Date(timeIntervalSince1970: TimeInterval(s.endTs))
            let midTs = s.effectiveStartTs + (s.endTs - s.effectiveStartTs) / 2
            sleepStampByDay[Self.dayString(wakeDate)] = Date(timeIntervalSince1970: TimeInterval(midTs))
        }

        let rows = ((try? await store.dailyMetrics(deviceId: computedDeviceId, from: from, to: to)) ?? [])
            .filter { !holdingDays.contains($0.day) }

        struct Candidate { let type: HKQuantityType; let key: String; let sample: HKQuantitySample }
        var candidates: [Candidate] = []

        func add(_ id: HKQuantityTypeIdentifier, _ unit: HKUnit, _ value: Double, _ day: String, _ at: Date) {
            guard let type = HKQuantityType.quantityType(forIdentifier: id),
                  healthStore.authorizationStatus(for: type) == .sharingAuthorized else { return }
            let key = HealthWriteback.appleHealthVitalKey(metricId: id.rawValue, day: day)
            let sample = HKQuantitySample(
                type: type,
                quantity: HKQuantity(unit: unit, doubleValue: value),
                start: at,
                end: at,
                metadata: [HKMetadataKeyExternalUUID: key]
            )
            candidates.append(Candidate(type: type, key: key, sample: sample))
        }

        for row in rows {
            guard let date = Self.date(from: row.day) else { continue }
            let fallback = cal.date(bySettingHour: 6, minute: 0, second: 0, of: date) ?? date
            let at = sleepStampByDay[row.day] ?? fallback

            if let rhr = row.restingHr, rhr >= 25, rhr <= 140 {
                add(.restingHeartRate, HKUnit.count().unitDivided(by: .minute()), Double(rhr), row.day, at)
            }
            if let sdnn = row.avgSdnn, sdnn > 1, sdnn < 400 {
                add(.heartRateVariabilitySDNN, .secondUnit(with: .milli), sdnn, row.day, at)
            }
            if let spo2 = row.spo2Pct, spo2 >= 70, spo2 <= 100 {
                add(.oxygenSaturation, .percent(), spo2 / 100.0, row.day, at)
            }
            if let rr = row.respRateBpm, rr >= 5, rr <= 45 {
                add(.respiratoryRate, HKUnit.count().unitDivided(by: .minute()), rr, row.day, at)
            }
            if includeBodyTemp, let tempC = row.skinTempC, tempC >= 30, tempC <= 42 {
                add(.bodyTemperature, .degreeCelsius(), tempC, row.day, at)
            }
        }

        guard !candidates.isEmpty else { return }
        let bySource = HKQuery.predicateForObjects(from: HKSource.default())
        let keysByType = Dictionary(grouping: candidates, by: \.type).mapValues { Array(Set($0.map(\.key))) }
        for (type, keys) in keysByType {
            let byKey = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: keys)
            _ = try? await healthStore.deleteObjects(of: type, predicate: NSCompoundPredicate(andPredicateWithSubpredicates: [bySource, byKey]))
        }
        try await healthStore.save(candidates.map(\.sample))
    }

    // MARK: - Detected Workouts

    private func writeDetectedWorkouts(store: WhoopStore, computedDeviceId: String, fromTs: Int, toTs: Int) async throws {
        guard healthStore.authorizationStatus(for: .workoutType()) == .sharingAuthorized else { return }
        let rows = (try? await store.workouts(deviceId: computedDeviceId, from: fromTs, to: toTs, limit: 200)) ?? []
        guard !rows.isEmpty else { return }

        let keys = rows.map { HealthWriteback.appleHealthWorkoutKey(startTs: $0.startTs) }
        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: keys),
        ])
        _ = try? await healthStore.deleteObjects(of: .workoutType(), predicate: pred)

        for row in rows {
            let start = Date(timeIntervalSince1970: TimeInterval(row.startTs))
            let end = Date(timeIntervalSince1970: TimeInterval(row.endTs))
            guard end > start else { continue }
            let config = HKWorkoutConfiguration()
            config.activityType = Self.activityType(forSport: row.sport)
            let builder = HKWorkoutBuilder(healthStore: healthStore, configuration: config, device: .local())
            do {
                try await builder.beginCollection(at: start)
                try await builder.addMetadata([HKMetadataKeyExternalUUID: HealthWriteback.appleHealthWorkoutKey(startTs: row.startTs)])
                if let kcal = row.energyKcal, kcal > 0,
                   let energyType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned),
                   healthStore.authorizationStatus(for: energyType) == .sharingAuthorized {
                    let sample = HKQuantitySample(
                        type: energyType,
                        quantity: HKQuantity(unit: .kilocalorie(), doubleValue: kcal),
                        start: start,
                        end: end
                    )
                    try await builder.addSamples([sample])
                }
                try await builder.endCollection(at: end)
                _ = try await builder.finishWorkout()
            } catch {
                builder.discardWorkout()
                throw error
            }
        }
    }

    // MARK: - Formatting helpers

    private static func activityType(forSport sport: String) -> HKWorkoutActivityType {
        switch sport.lowercased() {
        case "running": return .running
        case "walking": return .walking
        case "hiking": return .hiking
        case "cycling": return .cycling
        case "hiit": return .highIntensityIntervalTraining
        case "yoga": return .yoga
        case "swimming": return .swimming
        case "strength", "weightlifting": return .traditionalStrengthTraining
        default: return .other
        }
    }

    private static let dayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    static func dayString(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    static func date(from day: String) -> Date? {
        dayFormatter.date(from: day)
    }
}
