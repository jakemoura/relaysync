import Foundation
import WhoopProtocol
import WhoopStore
import StrandAnalytics

/// HealthKit-free HRV filtering, gap-packing, 60s-window SDNN, and overnight Deep/Calm
/// sleep pruning engine. Extracted from `HealthKitWriter` so every overnight scenario
/// (Coexist HR-only nights, mid-night sleep extensions, 500ms fill beats, REM HR swings) is
/// verified automatically by `RelaySyncTests` in CI before any `.ipa` is published.
enum HRVExportPlanner {
    static let windowSeconds = 300
    private static let maxBeatGapSeconds = 3

    struct SleepSpan: Equatable {
        let start: Int
        let end: Int
    }

    struct BeatEvent: Equatable {
        let elapsedSec: TimeInterval
        let precededByGap: Bool
    }

    /// The midpoint determines window ownership, not which beats count. Clip before the store
    /// selects a source so awake history can't displace in-sleep Bluetooth readings.
    static func recoveryReadings(
        store: WhoopStore, deviceId: String, sessions: [CachedSleepSession], from: Int, nowTs: Int
    ) async throws -> [Int: Double] {
        let cutoff = nowTs / windowSeconds * windowSeconds
        var readings: [Int: Double] = [:]
        for session in sessions {
            let start = max(from, session.effectiveStartTs)
            let end = min(cutoff, session.endTs)
            guard start < end else { continue }
            let rows = try await store.recoveryRRIntervals(
                deviceId: deviceId, from: start, to: end - 1, windowSeconds: windowSeconds
            )
            let windows = Dictionary(grouping: rows) { $0.ts / windowSeconds * windowSeconds }
            for (bucket, beats) in windows where (start..<end).contains(bucket + windowSeconds / 2) {
                if let rmssd = computeCleanRMSSD(rows: beats) { readings[bucket] = rmssd }
            }
        }
        return readings
    }

    static func exportAnalysis(rows: [RRInterval]) -> HRVAnalyzer.HRVResult? {
        guard rows.count >= HRVAnalyzer.minBeats else { return nil }
        let result = HRVAnalyzer.analyze(rows)
        guard result.nClean >= HRVAnalyzer.minBeats,
              Double(rows.count - result.nClean) / Double(rows.count) <= 0.20 else { return nil }
        return result
    }

    /// Key for tracking whether a sleep span has already been pruned. Includes BOTH `start` and
    /// `end` so a mid-night rescore (e.g. 2:45 AM) never blocks re-pruning when sleep extends
    /// through wake (e.g. 6:54 AM).
    static func pruneKey(for span: SleepSpan) -> String {
        "\(span.start)-\(span.end)"
    }

    /// A rescore can move quiet windows without changing bedtime or wake time.
    /// Keep only the latest filter for each night so a later reversal also runs.
    static func nightsNeedingPrune(
        sleepSpans: [SleepSpan],
        quietSleepStages: [SleepSpan]? = nil,
        alreadyPruned: [String: String]
    ) -> [(span: SleepSpan, key: String, filter: String)] {
        sleepSpans.compactMap { span in
            let key = pruneKey(for: span)
            let filter: String
            if let quietSleepStages {
                let deep = quietSleepStages.filter { $0.start >= span.start && $0.end <= span.end }
                filter = "quiet:" + deep.map { pruneKey(for: $0) }.joined(separator: ",")
            } else {
                filter = "full"
            }
            return alreadyPruned[key] == filter ? nil : (span, key, filter)
        }
    }

    /// Computes the bucket-wide median R-R interval (ms), ignoring exact 500ms rest-fill values
    /// when enough non-500ms beats exist so bursts of 500ms fill beats cannot corrupt the baseline.
    private static func bucketMedianRR(_ rows: [RRInterval]) -> Double {
        let nonFill = rows.compactMap { $0.rrMs == 500 ? nil : Double($0.rrMs) }
        let source = nonFill.count >= HRVAnalyzer.minBeats ? nonFill : rows.map { Double($0.rrMs) }
        guard !source.isEmpty else { return 800.0 }
        let sorted = source.sorted()
        return sorted[sorted.count / 2]
    }

    /// Builds gap-packed, Malik 20% ectopic-filtered beat timestamps for `HKHeartbeatSeriesBuilder`.
    /// Rejects local-median >20% outliers (excluding the beat under test and 500ms rest-fill beats
    /// from the neighborhood median), WHOOP 5.0 500ms rest-fill beats (including consecutive bursts
    /// via bucket-wide median), and >35% bucket outliers.
    /// Crucially advances `elapsedSec` ONLY for accepted beats so readers that ignore `precededByGap`
    /// never see a fake 1.3–2.5s interval spanning a rejected beat.
    static func buildCleanBeatSeries(
        rows: [RRInterval],
        windowSec: Int = 300
    ) -> [BeatEvent] {
        guard !rows.isEmpty else { return [] }
        let bucketMedian = bucketMedianRR(rows)
        let rrValues = rows.map { Double($0.rrMs) }
        let isFillFlags = rows.map { $0.rrMs == 500 && bucketMedian > 600 }
        let radius = HRVAnalyzer.ectopicWindowRadius
        let threshold = HRVAnalyzer.ectopicThreshold

        var events: [BeatEvent] = []
        events.reserveCapacity(rows.count)
        var elapsedSec: TimeInterval = 0
        var previousBeatTs: Int?
        var gapPending = false
        var neighbors: [Double] = []
        neighbors.reserveCapacity(2 * radius)

        for i in 0..<rows.count {
            let rr = rrValues[i]
            let isRestFill = isFillFlags[i]
            let tsGap = previousBeatTs.map { (rows[i].ts - $0) > maxBeatGapSeconds } ?? false

            if isRestFill {
                gapPending = true
                continue
            }

            let lo = max(0, i - radius)
            let hi = min(rows.count - 1, i + radius)
            neighbors.removeAll(keepingCapacity: true)
            for j in lo...hi where j != i && !isFillFlags[j] {
                neighbors.append(rrValues[j])
            }
            if neighbors.count < 2 {
                neighbors.removeAll(keepingCapacity: true)
                for j in lo...hi where j != i {
                    neighbors.append(rrValues[j])
                }
            }
            let localMedian: Double
            if neighbors.isEmpty {
                localMedian = bucketMedian
            } else {
                neighbors.sort()
                localMedian = neighbors[neighbors.count / 2]
            }

            let isOutlier = abs(rr - localMedian) / max(1.0, localMedian) > threshold
            let isBucketOutlier = abs(rr - bucketMedian) / max(1.0, bucketMedian) > 0.35

            if isOutlier || isBucketOutlier {
                gapPending = true
                continue
            }

            let rrSec = rr / 1000.0
            elapsedSec += rrSec
            guard elapsedSec < TimeInterval(windowSec) else { break }

            let precededByGap = !events.isEmpty && (gapPending || tsGap)
            events.append(BeatEvent(elapsedSec: elapsedSec, precededByGap: precededByGap))
            previousBeatTs = rows[i].ts
            gapPending = false
        }

        return events
    }

    /// Computes gap-aware, Malik-filtered RMSSD after rejecting WHOOP 5.0 500ms rest-fill bursts
    /// and >35% bucket outliers.
    static func computeCleanRMSSD(rows: [RRInterval]) -> Double? {
        guard exportAnalysis(rows: rows) != nil else { return nil }
        let inRange = rows.filter { (300...2000).contains($0.rrMs) }
        let bucketMedian = bucketMedianRR(inRange)
        // The analyzer skips differences across rejected entries. Mark holes before it
        // drops them so beats on opposite sides never become a successive pair.
        var intervals: [Double] = []
        intervals.reserveCapacity(rows.count)
        for (index, row) in rows.enumerated() {
            if index > 0, row.ts - rows[index - 1].ts > maxBeatGapSeconds {
                intervals.append(.nan)
            }
            let rr = Double(row.rrMs)
            let fill = row.rrMs == 500 && bucketMedian > 600
            let outlier = abs(rr - bucketMedian) / max(1.0, bucketMedian) > 0.35
            intervals.append(fill || outlier ? .nan : rr)
        }
        let analysis = HRVAnalyzer.analyze(rawRR: intervals)
        guard analysis.nClean >= HRVAnalyzer.minBeats,
              Double(rows.count - analysis.nClean) / Double(rows.count) <= 0.20,
              let rmssd = analysis.rmssd, rmssd > 1, rmssd < 400 else { return nil }
        return rmssd
    }

    /// Computes Apple Watch-comparable SDNN using the median of five 60-second sub-windows inside
    /// a 5-minute bucket after rejecting WHOOP 5.0 500ms rest-fill bursts, noisy sub-windows
    /// (>25% rejected beats), and Malik outliers, so slow REM HR drift and 500ms fill bursts don't
    /// inflate SDNN.
    static func compute60sMedianSDNN(
        rows: [RRInterval],
        bucketStart: Int,
        fallback: Double?
    ) -> Double? {
        let bucketMedian = bucketMedianRR(rows)
        let cleaned = rows.filter { row in
            guard (300...2000).contains(row.rrMs) else { return false }
            if row.rrMs == 500 && bucketMedian > 600 { return false }
            if abs(Double(row.rrMs) - bucketMedian) / max(1.0, bucketMedian) > 0.35 { return false }
            return true
        }
        var subSDNNs: [Double] = []
        for subIdx in 0..<5 {
            let subStart = bucketStart + subIdx * 60
            let subEnd = subStart + 60
            let subRows = cleaned.filter { $0.ts >= subStart && $0.ts < subEnd }
            if subRows.count >= HRVAnalyzer.minBeats,
               let subSDNN = HRVAnalyzer.analyze(
                   rawRR: subRows.map { Double($0.rrMs) },
                   maxRejectedFraction: 0.25
               ).sdnn,
               subSDNN > 1, subSDNN < 400 {
                subSDNNs.append(subSDNN)
            }
        }
        if !subSDNNs.isEmpty {
            let sorted = subSDNNs.sorted()
            return sorted[sorted.count / 2]
        }
        return HRVAnalyzer.analyze(cleaned).sdnn ?? fallback
    }

    /// Minimum number of 5-minute `.deep` sleep buckets (4 × 5 min = 20 min) required before
    /// trusting explicit `.deep` stages alone. With `SleepStagerV2` active, normal nights produce
    /// 45–90+ min of explicit `.deep` sleep; if a night has <20 min staged `.deep`, falling back
    /// to the flattest-HR 30% avoids circularly biasing HRV downward.
    static let minDeepBucketsForStageFilter = 4

    /// Share of in-sleep buckets retained by the sparse-Deep HR-flatness fallback.
    static let calmFallbackFraction = 0.30

    /// Relative upper-tail ceiling vs the night's own kept-bucket median SDNN. Drops transient
    /// cycle-end arousal/transition spikes (>35% above that night's median) while preserving
    /// genuine late-night slow-wave cycles and high-HRV nights.
    static let arousalSpikeMultiplier = 1.35

    /// Filters 5-minute HRV buckets inside scored sleep spans when `deepSleepHrvOnly` is enabled:
    /// 1. Prefers buckets **fully contained** inside `.deep` segments (excluding transition edges)
    ///    when at least `minDeepBucketsForStageFilter` (≥20 min) exist, falling back to midpoint
    ///    `.deep` containment if fewer full-interior buckets exist.
    /// 2. Otherwise (sparse `.deep` <20 min), ranks in-sleep buckets by **HR flatness**
    ///    (`|fullBucketSDNN - sdnn60|` + `meanHR * 0.3`) — never raw SDNN/RMSSD — and keeps the
    ///    flattest 30%, isolating slow-wave stability without artificially suppressing RMSSD.
    /// 3. Trims extreme upper-tail arousal/transition spikes (>1.35× that night's own kept median
    ///    SDNN) when ≥8 sleep buckets are kept, always preserving at least 6 buckets.
    /// 4. Daytime awake buckets outside all `sleepSpans` are never pruned.
    static func filterSleepBuckets(
        buckets: [Int: [RRInterval]],
        sleepSpans: [SleepSpan],
        deepSpans: [SleepSpan],
        windowSec: Int = 300,
        deepSleepHrvOnly: Bool
    ) -> (kept: [Int: [RRInterval]], droppedKeys: Set<Int>, keptSleepCount: Int, droppedSleepCount: Int) {
        guard deepSleepHrvOnly && !sleepSpans.isEmpty else {
            return (buckets, [], 0, 0)
        }

        var kept = buckets
        var droppedKeys = Set<Int>()
        var keptSleepCount = 0
        var droppedSleepCount = 0

        for span in sleepSpans {
            let inSpanKeys = kept.keys.filter { bStart in
                let bMid = bStart + windowSec / 2
                return bMid >= span.start && bMid < span.end
            }
            guard !inSpanKeys.isEmpty else { continue }

            let fullDeepKeys = inSpanKeys.filter { bStart in
                deepSpans.contains { bStart >= $0.start && (bStart + windowSec) <= $0.end }
            }
            let midDeepKeys = inSpanKeys.filter { bStart in
                let bMid = bStart + windowSec / 2
                return deepSpans.contains { bMid >= $0.start && bMid < $0.end }
            }

            var sdnnByKey: [Int: Double] = [:]
            var fullSDNNByKey: [Int: Double] = [:]
            var meanHRByKey: [Int: Double] = [:]
            for key in inSpanKeys {
                guard let rows = kept[key], rows.count >= HRVAnalyzer.minBeats else { continue }
                let a = HRVAnalyzer.analyze(rows)
                if a.nClean >= HRVAnalyzer.minBeats,
                   let sdnn = compute60sMedianSDNN(rows: rows, bucketStart: key, fallback: a.sdnn),
                   let meanNN = a.meanNN, meanNN > 0 {
                    sdnnByKey[key] = sdnn
                    fullSDNNByKey[key] = a.sdnn ?? sdnn
                    meanHRByKey[key] = 60_000.0 / meanNN
                }
            }

            var allowedKeys: Set<Int>
            if fullDeepKeys.count >= minDeepBucketsForStageFilter {
                allowedKeys = Set(fullDeepKeys)
            } else if midDeepKeys.count >= minDeepBucketsForStageFilter {
                allowedKeys = Set(midDeepKeys)
            } else {
                var scored: [(key: Int, flatnessScore: Double)] = []
                for key in inSpanKeys {
                    guard let sdnn60 = sdnnByKey[key],
                          let fullSDNN = fullSDNNByKey[key],
                          let meanHR = meanHRByKey[key] else { continue }
                    // HR drift (5-min SDNN minus 60s SDNN) + resting HR isolates steady slow-wave
                    // sleep WITHOUT circularly selecting lowest-HRV buckets.
                    let hrDrift = abs(fullSDNN - sdnn60)
                    let flatnessScore = hrDrift + meanHR * 0.3
                    scored.append((key: key, flatnessScore: flatnessScore))
                }
                scored.sort { $0.flatnessScore < $1.flatnessScore }
                let keepCount = max(4, Int((Double(scored.count) * calmFallbackFraction).rounded(.up)))
                allowedKeys = Set(scored.prefix(keepCount).map(\.key))
            }

            // Trim extreme cycle-boundary arousal spikes (>1.35x this night's own median SDNN)
            // while keeping at least 6 buckets so scale-invariant slow-wave stability is preserved.
            if allowedKeys.count >= 8 {
                let allowedWithSDNN = allowedKeys.compactMap { k -> (key: Int, sdnn: Double)? in
                    guard let s = sdnnByKey[k] else { return nil }
                    return (k, s)
                }
                if allowedWithSDNN.count >= 8 {
                    let sortedBySDNN = allowedWithSDNN.sorted { $0.sdnn < $1.sdnn }
                    let nightMedian = sortedBySDNN[sortedBySDNN.count / 2].sdnn
                    let ceiling = nightMedian * arousalSpikeMultiplier
                    let nonSpike = sortedBySDNN.filter { $0.sdnn <= ceiling }
                    if nonSpike.count >= 6 {
                        allowedKeys = Set(nonSpike.map(\.key))
                    } else {
                        allowedKeys = Set(sortedBySDNN.prefix(6).map(\.key))
                    }
                }
            }

            for key in inSpanKeys {
                if allowedKeys.contains(key) {
                    keptSleepCount += 1
                } else {
                    kept.removeValue(forKey: key)
                    droppedKeys.insert(key)
                    droppedSleepCount += 1
                }
            }
        }

        return (kept, droppedKeys, keptSleepCount, droppedSleepCount)
    }
}
