import Foundation
import WhoopProtocol
import StrandAnalytics

/// Pure, HealthKit-free HRV filtering, gap-packing, 60s-window SDNN, and overnight Deep/Calm
/// sleep pruning engine. Extracted from `BevelHealthKitWriter` so every overnight scenario
/// (Coexist HR-only nights, mid-night sleep extensions, 500ms fill beats, REM HR swings) is
/// verified automatically by `RelaySyncTests` in CI before any `.ipa` is published.
enum HRVExportPlanner {
    struct SleepSpan: Equatable {
        let start: Int
        let end: Int
    }

    struct BeatEvent: Equatable {
        let elapsedSec: TimeInterval
        let precededByGap: Bool
    }

    /// Key for tracking whether a sleep span has already been pruned. Includes BOTH `start` and
    /// `end` so a mid-night rescore (e.g. 2:45 AM) never blocks re-pruning when sleep extends
    /// through wake (e.g. 6:54 AM).
    static func pruneKey(for span: SleepSpan) -> String {
        "\(span.start)-\(span.end)"
    }

    /// Returns which sleep spans have not yet been pruned for their current `[start, end]` bounds.
    static func nightsNeedingPrune(
        sleepSpans: [SleepSpan],
        alreadyPruned: Set<String>
    ) -> [(span: SleepSpan, key: String)] {
        sleepSpans.compactMap { span in
            let key = pruneKey(for: span)
            return alreadyPruned.contains(key) ? nil : (span, key)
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
    /// Rejects local-median >20% outliers, WHOOP 5.0 500ms rest-fill beats (including consecutive
    /// bursts via bucket-wide median), and >20% adjacent jumps.
    /// Crucially advances `elapsedSec` ONLY for accepted beats so readers that ignore `precededByGap`
    /// never see a fake 1.3–2.5s interval spanning a rejected beat.
    static func buildCleanBeatSeries(
        rows: [RRInterval],
        windowSec: Int = 300
    ) -> [BeatEvent] {
        guard !rows.isEmpty else { return [] }
        let bucketMedian = bucketMedianRR(rows)
        let rrValues = rows.map { Double($0.rrMs) }
        let radius = HRVAnalyzer.ectopicWindowRadius
        let threshold = HRVAnalyzer.ectopicThreshold

        var events: [BeatEvent] = []
        events.reserveCapacity(rows.count)
        var elapsedSec: TimeInterval = 0
        var previousBeatTs: Int?
        var previousAcceptedRR: Double?
        var gapPending = false

        for i in 0..<rows.count {
            let rr = rrValues[i]
            let lo = max(0, i - radius)
            let hi = min(rows.count - 1, i + radius)
            let windowSorted = rrValues[lo...hi].sorted()
            let localMedian = windowSorted[windowSorted.count / 2]

            let tsGap = previousBeatTs.map { (rows[i].ts - $0) > 3 } ?? false
            let isRestFill = (rows[i].rrMs == 500 && bucketMedian > 600)
            let isOutlier = abs(rr - localMedian) / max(1.0, localMedian) > threshold
            let isBucketOutlier = abs(rr - bucketMedian) / max(1.0, bucketMedian) > 0.35
            let isJump = (!gapPending && !tsGap) && (previousAcceptedRR.map { abs(rr - $0) / max(1.0, $0) > threshold } ?? false)

            if isRestFill || isOutlier || isBucketOutlier || isJump {
                gapPending = true
                continue
            }

            let rrSec = rr / 1000.0
            elapsedSec += rrSec
            guard elapsedSec < TimeInterval(windowSec) else { break }

            let precededByGap = !events.isEmpty && (gapPending || tsGap)
            events.append(BeatEvent(elapsedSec: elapsedSec, precededByGap: precededByGap))
            previousBeatTs = rows[i].ts
            previousAcceptedRR = rr
            gapPending = false
        }

        return events
    }

    /// Computes Apple Watch-comparable SDNN using the median of five 60-second sub-windows inside
    /// a 5-minute bucket after rejecting WHOOP 5.0 500ms rest-fill bursts and Malik outliers, so
    /// slow REM HR drift and 500ms fill bursts don't inflate SDNN to 80–110 ms.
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
               let subSDNN = HRVAnalyzer.analyze(subRows).sdnn,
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
    /// trusting explicit `.deep` stages alone. In Coexist (HR-only) mode, `SleepStager` sometimes
    /// tags only 1–2 tiny `.deep` fragments (~5–10 min); falling back to the calmest 30% of sleep
    /// prevents pinning an entire night's HRV to a single noisy 5-minute bucket.
    static let minDeepBucketsForStageFilter = 4

    /// Filters 5-minute HRV buckets inside scored sleep spans when `deepSleepHrvOnly` is enabled:
    /// 1. If at least `minDeepBucketsForStageFilter` (≥20 min) explicit `.deep` buckets exist for
    ///    a night, keeps ONLY `.deep` buckets.
    /// 2. Otherwise (Coexist / HR-only sleep with 0–15 min `.deep`), keeps the calmest 30% of
    ///    in-sleep buckets ranked by lowest 60s-median SDNN + lowest HR (isolating slow-wave sleep).
    /// 3. Daytime awake buckets outside all `sleepSpans` are never pruned.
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

            let spanDeepKeys = inSpanKeys.filter { bStart in
                let bMid = bStart + windowSec / 2
                return deepSpans.contains { bMid >= $0.start && bMid < $0.end }
            }

            let allowedKeys: Set<Int>
            if spanDeepKeys.count >= minDeepBucketsForStageFilter {
                allowedKeys = Set(spanDeepKeys)
            } else {
                var scored: [(key: Int, calmScore: Double)] = []
                for key in inSpanKeys {
                    guard let rows = kept[key], rows.count >= HRVAnalyzer.minBeats else { continue }
                    let a = HRVAnalyzer.analyze(rows)
                    guard a.nClean >= HRVAnalyzer.minBeats,
                          let sdnn = compute60sMedianSDNN(rows: rows, bucketStart: key, fallback: a.sdnn),
                          let meanNN = a.meanNN, meanNN > 0 else { continue }
                    let meanHR = 60_000.0 / meanNN
                    let calmScore = sdnn + meanHR * 0.5
                    scored.append((key: key, calmScore: calmScore))
                }
                scored.sort { $0.calmScore < $1.calmScore }
                let keepCount = max(4, Int((Double(scored.count) * 0.30).rounded(.up)))
                allowedKeys = Set(scored.prefix(keepCount).map(\.key))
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
