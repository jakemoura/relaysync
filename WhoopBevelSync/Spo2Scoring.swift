import Foundation
import WhoopProtocol
import WhoopStore
import StrandAnalytics

/// WHOOP 5.0 / MG Blood Oxygen (`SpO₂`) scoring adapted from upstream NOOP (`ryanbr/noop` #103 / PR #1185 / PR #2825).
///
/// How WHOOP 5.0 / MG records SpO₂:
/// - Unlike WHOOP 4.0 (which emits dedicated `0x34` optical red/IR frames), WHOOP 5.0 / MG runs
///   ~30-second red/IR measurement bursts every 20 minutes (`1,200 s`) during sleep and banks the
///   strap-computed oxygen saturation percentage (`70...100`) into `HISTORICAL_DATA` (`v18`) byte `@82`
///   (`V18AuxSample.auxByte82`).
/// - Non-zero values outside `70...100` (`1...69` diagnostic status codes and `0x80` / `0xA0`
///   saturation sentinels) and daytime readings outside sleep spans are excluded.
/// - Contiguous measurement bursts are split whenever the gap between non-zero `@82` samples exceeds
///   `windowMaxGapSec` (`2 s`). Any burst with fewer than `windowMinValidSec` (`5`) valid `70...100`
///   readings is discarded as motion/contact noise.
/// - Each valid burst contributes its **median** percentage, and the night's `spo2Pct` is the mean of
///   those burst medians rounded to `0.1%` (`96.8`, `97.2`, etc.).
enum Spo2Scoring {
    static let validRange = 70...100
    static let windowMaxGapSec = 2
    static let windowMinValidSec = 5
    /// Matches NOOP `HealthWriteback.openNightMarginSeconds` (`20m` of post-sleep HR confirms wakefulness).
    static let openNightMarginSeconds = 20 * 60
    /// Matches NOOP `HealthWriteback.openNightMaxHoldSeconds` (`2h` ceiling if strap was taken off after waking).
    static let openNightMaxHoldSeconds = 2 * 3_600

    struct WindowSummary: Equatable, Sendable {
        let startTs: Int
        let endTs: Int
        let medianPct: Double
        let validSamples: Int
    }

    struct NightlySummary: Equatable, Sendable {
        let meanPct: Double
        let windows: [WindowSummary]
        let totalValidSamples: Int
    }

    /// Computes valid 20-minute sleep measurement burst medians from WHOOP 5.0 / MG `v18AuxSamples`.
    static func sleepWindows(
        sleepSpans: [(start: Int, end: Int)],
        aux: [V18AuxSample]
    ) -> [WindowSummary] {
        let validSpans = sleepSpans.filter { $0.end > $0.start }
        guard !validSpans.isEmpty, !aux.isEmpty else { return [] }

        // Keep non-zero `@82` samples inside sleep spans, deduplicating identical second timestamps.
        var byTs: [Int: Int] = [:]
        for sample in aux {
            guard let raw = sample.auxByte82, raw != 0 else { continue }
            guard validSpans.contains(where: { $0.start <= sample.ts && sample.ts <= $0.end }) else { continue }
            if let existing = byTs[sample.ts] {
                // Prefer an in-range percentage if a duplicate packet carried a status byte.
                if validRange.contains(raw) && !validRange.contains(existing) {
                    byTs[sample.ts] = raw
                }
            } else {
                byTs[sample.ts] = raw
            }
        }
        guard !byTs.isEmpty else { return [] }

        let ordered = byTs.keys.sorted().map { (ts: $0, raw: byTs[$0]!) }

        var bursts: [[(ts: Int, raw: Int)]] = []
        var current: [(ts: Int, raw: Int)] = []
        for item in ordered {
            if let last = current.last, item.ts - last.ts > windowMaxGapSec {
                bursts.append(current)
                current = [item]
            } else {
                current.append(item)
            }
        }
        if !current.isEmpty {
            bursts.append(current)
        }

        var summaries: [WindowSummary] = []
        for burst in bursts {
            let valid = burst.filter { validRange.contains($0.raw) }
            guard valid.count >= windowMinValidSec,
                  let firstTs = valid.first?.ts,
                  let lastTs = valid.last?.ts else { continue }
            let sortedVals = valid.map(\.raw).sorted()
            let count = sortedVals.count
            let median: Double
            if count.isMultiple(of: 2) {
                median = Double(sortedVals[count / 2 - 1] + sortedVals[count / 2]) / 2.0
            } else {
                median = Double(sortedVals[count / 2])
            }
            summaries.append(WindowSummary(
                startTs: firstTs,
                endTs: lastTs,
                medianPct: median,
                validSamples: count
            ))
        }
        return summaries
    }

    /// Computes the nightly SpO₂ summary across arbitrary `(start, end)` sleep spans.
    static func nightlySummary(
        sleepSpans: [(start: Int, end: Int)],
        aux: [V18AuxSample]
    ) -> NightlySummary? {
        let windows = sleepWindows(sleepSpans: sleepSpans, aux: aux)
        guard !windows.isEmpty else { return nil }
        let rawMean = windows.map(\.medianPct).reduce(0, +) / Double(windows.count)
        let roundedMean = (rawMean * 10.0).rounded() / 10.0
        let totalValid = windows.map(\.validSamples).reduce(0, +)
        return NightlySummary(
            meanPct: roundedMean,
            windows: windows,
            totalValidSamples: totalValid
        )
    }

    /// Computes the nightly SpO₂ summary across `StrandAnalytics` `SleepSession`s.
    static func nightlySummary(
        sessions: [SleepSession],
        aux: [V18AuxSample]
    ) -> NightlySummary? {
        nightlySummary(
            sleepSpans: sessions.map { (start: $0.start, end: $0.end) },
            aux: aux
        )
    }

    /// Returns `true` only after the sleep session has finished (at least 20 minutes of post-sleep
    /// Heart Rate confirming wakefulness, or 2 hours elapsed if the strap went out of BLE range).
    static func isSleepEnded(
        endTs: Int,
        newestHeartRateTs: Int?,
        nowTs: Int
    ) -> Bool {
        guard nowTs >= endTs else { return false }
        if nowTs - endTs >= openNightMaxHoldSeconds {
            return true
        }
        guard let newestHeartRateTs else { return true }
        return newestHeartRateTs - endTs >= openNightMarginSeconds
    }

    /// Computes a deterministic timestamp strictly inside `[sessionStartTs, sessionEndTs)` on the local
    /// wake morning so Bevel's `"Entire Sleep"` filter always accepts the overnight `SpO₂` sample
    /// (including when formatted to `"yyyy-MM-dd HH:mm"` or coexisting with official WHOOP sleep).
    static func sleepCycleSampleTimestamp(
        sessionStartTs: Int,
        sessionEndTs: Int,
        timeZone: TimeZone = .current
    ) -> Int? {
        guard sessionEndTs > sessionStartTs else { return nil }

        // Shortcuts formats timestamps at minute resolution (`yyyy-MM-dd HH:mm`), so step at least
        // one full minute back from the end-minute boundary whenever the sleep window spans >= 1 minute.
        let endMinuteTs = (sessionEndTs / 60) * 60
        let latestInsideTs: Int
        if endMinuteTs - 60 >= sessionStartTs {
            latestInsideTs = endMinuteTs - 60
        } else {
            latestInsideTs = max(sessionStartTs, sessionEndTs - 1)
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let wakeDate = Date(timeIntervalSince1970: TimeInterval(sessionEndTs))
        let wakeDayStartTs = Int(cal.startOfDay(for: wakeDate).timeIntervalSince1970)
        let rawMidTs = sessionStartTs + (sessionEndTs - sessionStartTs) / 2

        if sessionStartTs < wakeDayStartTs && wakeDayStartTs <= latestInsideTs {
            if rawMidTs >= wakeDayStartTs {
                return min(rawMidTs, latestInsideTs)
            }
            return wakeDayStartTs + (latestInsideTs - wakeDayStartTs) / 2
        }
        return min(max(rawMidTs, sessionStartTs), latestInsideTs)
    }

    /// Enriches `daily` with WHOOP 5.0 / MG `spo2Pct` when `daily.spo2Pct == nil` and valid `@82`
    /// sleep bursts exist after sleep has ended. Leaves WHOOP 4.0 optical `spo2Pct` and all other columns untouched.
    static func enrichDailyMetric(
        _ daily: DailyMetric,
        sessions: [SleepSession],
        aux: [V18AuxSample],
        newestHeartRateTs: Int? = nil,
        nowTs: Int? = nil
    ) -> DailyMetric {
        guard daily.spo2Pct == nil else { return daily }
        if let nowTs, let latestEnd = sessions.map(\.end).max(),
           !isSleepEnded(endTs: latestEnd, newestHeartRateTs: newestHeartRateTs, nowTs: nowTs) {
            return daily
        }
        guard let summary = nightlySummary(sessions: sessions, aux: aux) else {
            return daily
        }
        return copyDaily(daily, spo2Pct: summary.meanPct)
    }

    /// Resolves the dashboard `DailyMetric` so overnight vitals stay visible right after local midnight
    /// (before tonight's sleep finishes), while preserving today's live `steps`, `strain`, and `day`.
    /// Never persisted to SQLite — HealthKit and Shortcuts always read per-day database rows directly.
    static func resolveDashboardDaily(days: [DailyMetric]) -> DailyMetric? {
        guard let latest = days.last else { return nil }
        guard days.count > 1 else { return latest }

        let priorDays = Array(days.dropLast().reversed())
        let sleepFallback = priorDays.first { $0.totalSleepMin != nil || $0.restingHr != nil }
        let spo2Fallback = priorDays.first { $0.spo2Pct != nil }
        let respFallback = priorDays.first { $0.respRateBpm != nil }
        let tempFallback = priorDays.first { $0.skinTempC != nil }

        let needsSleep = latest.totalSleepMin == nil && sleepFallback != nil
        let needsRhr = latest.restingHr == nil && sleepFallback?.restingHr != nil
        let needsSpo2 = latest.spo2Pct == nil && spo2Fallback != nil
        let needsResp = latest.respRateBpm == nil && respFallback != nil
        let needsTemp = latest.skinTempC == nil && tempFallback != nil

        guard needsSleep || needsRhr || needsSpo2 || needsResp || needsTemp else {
            return latest
        }

        return DailyMetric(
            day: latest.day,
            totalSleepMin: latest.totalSleepMin ?? sleepFallback?.totalSleepMin,
            efficiency: latest.efficiency ?? sleepFallback?.efficiency,
            deepMin: latest.deepMin ?? sleepFallback?.deepMin,
            remMin: latest.remMin ?? sleepFallback?.remMin,
            lightMin: latest.lightMin ?? sleepFallback?.lightMin,
            disturbances: latest.disturbances ?? sleepFallback?.disturbances,
            restingHr: latest.restingHr ?? sleepFallback?.restingHr,
            avgHrv: latest.avgHrv ?? sleepFallback?.avgHrv,
            recovery: latest.recovery ?? sleepFallback?.recovery,
            strain: latest.strain,
            exerciseCount: latest.exerciseCount,
            spo2Pct: latest.spo2Pct ?? spo2Fallback?.spo2Pct,
            skinTempDevC: latest.skinTempDevC ?? tempFallback?.skinTempDevC,
            respRateBpm: latest.respRateBpm ?? respFallback?.respRateBpm,
            steps: latest.steps,
            activeKcalEst: latest.activeKcalEst,
            spo2Red: latest.spo2Red ?? spo2Fallback?.spo2Red,
            spo2Ir: latest.spo2Ir ?? spo2Fallback?.spo2Ir,
            avgSdnn: latest.avgSdnn ?? sleepFallback?.avgSdnn,
            skinTempC: latest.skinTempC ?? tempFallback?.skinTempC,
            sleepHrOnly: latest.sleepHrOnly
        )
    }

    private static func copyDaily(_ d: DailyMetric, spo2Pct: Double?) -> DailyMetric {
        DailyMetric(
            day: d.day,
            totalSleepMin: d.totalSleepMin,
            efficiency: d.efficiency,
            deepMin: d.deepMin,
            remMin: d.remMin,
            lightMin: d.lightMin,
            disturbances: d.disturbances,
            restingHr: d.restingHr,
            avgHrv: d.avgHrv,
            recovery: d.recovery,
            strain: d.strain,
            exerciseCount: d.exerciseCount,
            spo2Pct: spo2Pct,
            skinTempDevC: d.skinTempDevC,
            respRateBpm: d.respRateBpm,
            steps: d.steps,
            activeKcalEst: d.activeKcalEst,
            spo2Red: d.spo2Red,
            spo2Ir: d.spo2Ir,
            avgSdnn: d.avgSdnn,
            skinTempC: d.skinTempC,
            sleepHrOnly: d.sleepHrOnly
        )
    }
}
