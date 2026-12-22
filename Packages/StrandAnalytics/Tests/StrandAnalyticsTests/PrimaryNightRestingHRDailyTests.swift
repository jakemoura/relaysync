import XCTest
@testable import StrandAnalytics
import WhoopProtocol

/// Daily RHR is distinct from the session floor and the whole-session sample mean.
final class PrimaryNightRestingHRDailyTests: XCTestCase {
    private let day = "2026-07-27"
    private var nightStart: Int { AnalyticsEngine.dayStartUtcSeconds(day) - 4 * 3600 }
    private var napStart: Int { AnalyticsEngine.dayStartUtcSeconds(day) + 13 * 3600 }
    private let profile = UserProfile(weightKg: 75, heightCm: 178, age: 30, sex: "male")

    private func sessions(primaryRHR: Int? = nil) -> [SleepSession] {
        let nightEnd = nightStart + 600 * 60
        let napEnd = napStart + 40 * 60
        return [
            SleepSession(start: nightStart, end: nightEnd, efficiency: 0.9,
                         stages: [StageSegment(start: nightStart, end: nightEnd, stage: "light")],
                         restingHR: primaryRHR, avgHRV: nil),
            SleepSession(start: napStart, end: napEnd, efficiency: 0.9,
                         stages: [StageSegment(start: napStart, end: napEnd, stage: "light")],
                         restingHR: nil, avgHRV: nil),
        ]
    }

    private func heartRate(includeNight: Bool = true) -> [HRSample] {
        let night = includeNight ? (0..<1200).map { i in
            HRSample(ts: nightStart + i * 30, bpm: i < 10 ? 55 : 70)
        } : []
        let nap = (0..<80).map { i in HRSample(ts: napStart + i * 30, bpm: 45) }
        return night + nap
    }

    func testDailyPulseIgnoresAnOutlyingFiveMinuteFloorAndALowerNap() {
        let hr = heartRate()
        XCTAssertEqual(SleepStager.sessionRestingHR(start: nightStart, end: nightStart + 600 * 60, hr: hr), 55)
        XCTAssertGreaterThan(AnalyticsEngine.primarySessionRestingHR(sessions: sessions(), hr: hr) ?? 0, 69)
        let result = AnalyticsEngine.analyzeDay(day: day, hr: hr, rr: [], profile: profile,
                                                providedSleep: sessions())
        XCTAssertEqual(result.daily.restingHr, 70)
    }

    func testDailyPulseRequiresSeveralWornSleepWindows() {
        let start = nightStart
        let session = SleepSession(start: start, end: start + 3600, efficiency: 0.5, stages: [
            StageSegment(start: start, end: start + 1800, stage: "light"),
            StageSegment(start: start + 1800, end: start + 3600, stage: "wake")
        ], restingHR: nil, avgHRV: nil)
        let hr = stride(from: 0, to: 3600, by: 30).map { offset in
            HRSample(ts: start + offset, bpm: offset < 300 ? 63 : (offset < 1200 ? 73 : 110))
        }
        XCTAssertEqual(AnalyticsEngine.restingPulse(in: session, hr: hr, wristOff: [(start + 1200, start + 1800)]), 73)
        XCTAssertNil(AnalyticsEngine.restingPulse(in: session, hr: hr, wristOff: [(start + 600, start + 1800)]))
    }

    func testProvidedPrimaryValueStillWins() {
        let result = AnalyticsEngine.analyzeDay(day: day, hr: heartRate(), rr: [], profile: profile,
                                                providedSleep: sessions(primaryRHR: 62))
        XCTAssertEqual(result.daily.restingHr, 62)
    }

    func testNapDoesNotFillAnUnmeasuredPrimaryNight() {
        let result = AnalyticsEngine.analyzeDay(day: day, hr: heartRate(includeNight: false), rr: [],
                                                profile: profile, providedSleep: sessions())
        XCTAssertNil(result.daily.restingHr)
    }
}
