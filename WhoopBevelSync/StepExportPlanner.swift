import Foundation
import WhoopProtocol
import WhoopStore
import StrandAnalytics

struct StepExportPlan {
    struct Minute: Equatable {
        let start: Int
        let count: Int
    }

    private(set) var minutes: [Minute] = []
    private(set) var nextStart: Int?
    private(set) var rowCount = 0

    static func read(
        source: WhoopStore, deviceId: String, from: Int, nowTs: Int, timeZone: TimeZone = .current
    ) async throws -> Self {
        var plan = Self()
        // A history transfer can stop halfway through an already elapsed minute.
        // Do not commit that minute until the strap has supplied its end.
        guard let newest = try await source.stepSampleBefore(deviceId: deviceId, before: nowTs + 1) else {
            return plan
        }
        let end = min(nowTs, newest.ts + 1) / 60 * 60
        guard from < end else { return plan }

        let prior = try await source.stepSampleBefore(deviceId: deviceId, before: from)
        try await forEachMinute(source: source, deviceId: deviceId, window: from..<end,
                                prior: prior, timeZone: timeZone) { rows, carried in
            guard let last = rows.last else { return }
            let minute = last.ts / 60 * 60
            plan.rowCount += rows.count - carried
            plan.nextStart = minute + 60
            if let count = StepsCounter.stepsInWindow(rows) {
                plan.minutes.append(Minute(start: minute, count: count))
            }
        }
        return plan
    }

    /// The carried prefix is context for the first delta, not a second copy of a reading.
    static func forEachMinute(
        source: WhoopStore, deviceId: String, window: Range<Int>,
        prior: StepSample? = nil, timeZone: TimeZone = .current,
        visit: (_ rows: [StepSample], _ carried: Int) -> Void
    ) async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var bucket = prior.map { [$0] } ?? []
        var carried = bucket.count
        let pageSize = 8_192
        var after = window.lowerBound - 1
        while after < window.upperBound - 1 {
            let rows = try await source.stepSamplesPage(
                deviceId: deviceId, afterExclusive: after, endExclusive: window.upperBound, limit: pageSize
            )
            guard let last = rows.last else { break }
            for row in rows {
                if let previous = bucket.last, previous.ts / 60 != row.ts / 60 {
                    if bucket.count > carried { visit(bucket, carried) }
                    // Match daily scoring: only bridge midnight on consecutive readings.
                    let carry = row.ts == previous.ts + 1 || calendar.isDate(
                        Date(timeIntervalSince1970: TimeInterval(previous.ts)),
                        inSameDayAs: Date(timeIntervalSince1970: TimeInterval(row.ts))
                    )
                    bucket = carry ? [previous] : []
                    carried = bucket.count
                }
                bucket.append(row)
            }
            after = last.ts
            if rows.count < pageSize { break }
        }
        if bucket.count > carried { visit(bucket, carried) }
    }
}
