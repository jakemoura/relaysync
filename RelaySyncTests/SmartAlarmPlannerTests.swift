import XCTest
@testable import RelaySync

final class SmartAlarmPlannerTests: XCTestCase {

    private var utcCal: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
        var c = DateComponents()
        c.year = year
        c.month = month
        c.day = day
        c.hour = hour
        c.minute = minute
        c.second = 0
        c.timeZone = TimeZone(secondsFromGMT: 0)
        return utcCal.date(from: c)!
    }

    func testEarlierOneTimeAlarmPreemptsRecurringSchedule() {
        // Friday 8:00 PM; Weekend Sat 7:00 AM is armed; user adds ad-hoc Sat 5:15 AM flight alarm.
        let now = makeDate(year: 2026, month: 12, day: 11, hour: 20, minute: 0)
        let weekday = SmartAlarmPlanner.AlarmSchedule(enabled: true, hour: 6, minute: 30, smartWindowMinutes: 30)
        let weekend = SmartAlarmPlanner.AlarmSchedule(enabled: true, hour: 7, minute: 0, smartWindowMinutes: 30)
        let flightDate = makeDate(year: 2026, month: 12, day: 12, hour: 5, minute: 15)
        let adHoc = SmartAlarmPlanner.OneTimeAlarm(label: "Early Flight", fireDate: flightDate, smartWindowMinutes: 15, enabled: true)

        let next = SmartAlarmPlanner.nextWake(
            from: now,
            weekday: weekday,
            weekend: weekend,
            oneTimeAlarms: [adHoc],
            lastFiredRecurringDay: nil,
            calendar: utcCal
        )

        XCTAssertEqual(next?.kind, .oneTime)
        XCTAssertEqual(next?.displayTitle, "Early Flight")
        XCTAssertEqual(next?.oneTimeAlarmId, adHoc.id)
        XCTAssertEqual(next?.latestWake, flightDate)
        XCTAssertEqual(next?.windowStart, flightDate.addingTimeInterval(-15 * 60))
    }

    func testLaterOneTimeAlarmDoesNotOverrideEarlierRecurringWake() {
        // Friday 8:00 PM; Weekend Sat 7:00 AM is armed; user adds ad-hoc Sun 14:00 alarm.
        let now = makeDate(year: 2026, month: 12, day: 11, hour: 20, minute: 0)
        let weekday = SmartAlarmPlanner.AlarmSchedule(enabled: true, hour: 6, minute: 30, smartWindowMinutes: 30)
        let weekend = SmartAlarmPlanner.AlarmSchedule(enabled: true, hour: 7, minute: 0, smartWindowMinutes: 30)
        let sundayDate = makeDate(year: 2026, month: 12, day: 13, hour: 14, minute: 0)
        let adHoc = SmartAlarmPlanner.OneTimeAlarm(label: "Call", fireDate: sundayDate, smartWindowMinutes: 0, enabled: true)

        let next = SmartAlarmPlanner.nextWake(
            from: now,
            weekday: weekday,
            weekend: weekend,
            oneTimeAlarms: [adHoc],
            lastFiredRecurringDay: nil,
            calendar: utcCal
        )

        XCTAssertEqual(next?.kind, .weekend)
        XCTAssertEqual(next?.latestWake, makeDate(year: 2026, month: 12, day: 12, hour: 7, minute: 0))
    }

    func testFiredOneTimeAlarmFallsThroughToNextRecurringAlarm() {
        let now = makeDate(year: 2026, month: 12, day: 11, hour: 20, minute: 0)
        let weekday = SmartAlarmPlanner.AlarmSchedule(enabled: false, hour: 6, minute: 30, smartWindowMinutes: 30)
        let weekend = SmartAlarmPlanner.AlarmSchedule(enabled: true, hour: 7, minute: 0, smartWindowMinutes: 30)
        let napDate = SmartAlarmPlanner.quickTimerDate(minutesFromNow: 20, from: now)
        let nap = SmartAlarmPlanner.OneTimeAlarm(label: "20m Nap", fireDate: napDate, smartWindowMinutes: 0, enabled: true)

        // Before firing: nap wins
        let before = SmartAlarmPlanner.nextWake(
            from: now,
            weekday: weekday,
            weekend: weekend,
            oneTimeAlarms: [nap],
            lastFiredRecurringDay: nil,
            calendar: utcCal
        )
        XCTAssertEqual(before?.kind, .oneTime)

        // After nap fires (marked in firedOneTimeIds): Sat 7:00 AM Weekend alarm immediately takes over
        let after = SmartAlarmPlanner.nextWake(
            from: napDate.addingTimeInterval(5),
            weekday: weekday,
            weekend: weekend,
            oneTimeAlarms: [nap],
            lastFiredRecurringDay: nil,
            firedOneTimeIds: [nap.id],
            calendar: utcCal
        )
        XCTAssertEqual(after?.kind, .weekend)
        XCTAssertEqual(after?.latestWake, makeDate(year: 2026, month: 12, day: 12, hour: 7, minute: 0))
    }

    func testGraceWindowAllowsLiveBLEFireAtExactWakeTime() {
        let wake = makeDate(year: 2026, month: 12, day: 12, hour: 6, minute: 0)
        let adHoc = SmartAlarmPlanner.OneTimeAlarm(label: "Job Shift", fireDate: wake, smartWindowMinutes: 0, enabled: true)
        let off = SmartAlarmPlanner.AlarmSchedule(enabled: false, hour: 7, minute: 0, smartWindowMinutes: 0)

        // 10 seconds after exact wake time: graceSeconds = 0 returns nil, graceSeconds = 90 returns the due alarm
        let tenSecLate = wake.addingTimeInterval(10)
        XCTAssertNil(SmartAlarmPlanner.nextWake(
            from: tenSecLate, weekday: off, weekend: off, oneTimeAlarms: [adHoc],
            lastFiredRecurringDay: nil, graceSeconds: 0, calendar: utcCal
        ))
        let due = SmartAlarmPlanner.nextWake(
            from: tenSecLate, weekday: off, weekend: off, oneTimeAlarms: [adHoc],
            lastFiredRecurringDay: nil, graceSeconds: 90, calendar: utcCal
        )
        XCTAssertEqual(due?.oneTimeAlarmId, adHoc.id)
    }

    func testNextOccurrenceRollsPastTimeToTomorrow() {
        let evening = makeDate(year: 2026, month: 12, day: 11, hour: 20, minute: 22)
        let next530 = SmartAlarmPlanner.nextOccurrence(hour: 5, minute: 30, from: evening, calendar: utcCal)
        XCTAssertEqual(next530, makeDate(year: 2026, month: 12, day: 12, hour: 5, minute: 30))

        let next2200 = SmartAlarmPlanner.nextOccurrence(hour: 22, minute: 0, from: evening, calendar: utcCal)
        XCTAssertEqual(next2200, makeDate(year: 2026, month: 12, day: 11, hour: 22, minute: 0))
    }
}
