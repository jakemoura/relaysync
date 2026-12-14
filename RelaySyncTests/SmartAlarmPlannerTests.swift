import XCTest
import WhoopProtocol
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

    @MainActor
    func testWhoop4TestBuzzStopEarlySmartWakeResyncAndStrapAlarmEvents() async {
        let suiteName = "SmartAlarmControllerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Saturday 2026-12-12 in UTC: Weekend alarm at 07:00 with 30m smart window ([06:30, 07:00)).
        var currentNow = makeDate(year: 2026, month: 12, day: 12, hour: 3, minute: 30)
        let ble = Whoop5BLEClient(forTesting: true)
        var sentFrames: [[UInt8]] = []
        ble.configureForTesting(
            family: .whoop4,
            stepDelayNs: 1_000_000,
            clockNow: { currentNow },
            writeFrame: { sentFrames.append($0) }
        )

        let controller = SmartAlarmController(
            ble: ble,
            defaults: defaults,
            calendar: utcCal,
            clockNow: { currentNow },
            sendNotifications: false
        )
        controller.weekendAlarm = SmartAlarmPlanner.AlarmSchedule(enabled: true, hour: 7, minute: 0, smartWindowMinutes: 30)
        try? await Task.sleep(nanoseconds: 20_000_000)

        let satSevenAM = makeDate(year: 2026, month: 12, day: 12, hour: 7, minute: 0)
        let sunSevenAM = makeDate(year: 2026, month: 12, day: 13, hour: 7, minute: 0)
        XCTAssertEqual(controller.strapArmedFor, satSevenAM)

        // 1. Test Buzz on WHOOP 4.0 emits 5-byte [0x02, 0x02, 0, 0, 0], enables canStopHaptics,
        //    and Stop sends STOP_HAPTICS (cmd 122) without clearing strapArmedFor.
        sentFrames.removeAll()
        XCTAssertTrue(controller.testBuzz())
        XCTAssertTrue(controller.canStopHaptics, "Stop button must be exposed while Test Buzz is active")
        XCTAssertEqual(sentFrames.count, 1)
        if let buzz = sentFrames.first, buzz.count >= 12 {
            XCTAssertEqual(Array(buzz[6..<12]), [79, 0x02, 0x02, 0x00, 0x00, 0x00])
        }

        controller.stopAlarm()
        XCTAssertFalse(controller.canStopHaptics, "Stop must clear active Test Buzz state")
        XCTAssertEqual(sentFrames.last?[6], 122, "Stop during Test Buzz must send STOP_HAPTICS (cmd 122)")
        XCTAssertEqual(controller.strapArmedFor, satSevenAM, "Stopping a Test Buzz must not wipe armed alarm")

        // 2. Early Smart Wake at 06:42 stopped via wrist DOUBLE_TAP(14) stops haptics AND rolls
        //    strap RTC forward to Sunday 07:00 so Saturday 07:00 never buzzes a second time!
        for i in 0..<70 {
            let sampleTime = makeDate(year: 2026, month: 12, day: 12, hour: 5, minute: 0).addingTimeInterval(TimeInterval(i * 60))
            currentNow = sampleTime
            controller.ingestLiveTelemetry(now: sampleTime, bpm: 50, rmssdMs: nil)
        }
        sentFrames.removeAll()
        for j in 0..<22 {
            let sampleTime = makeDate(year: 2026, month: 12, day: 12, hour: 6, minute: 41).addingTimeInterval(TimeInterval(j * 3))
            currentNow = sampleTime
            controller.ingestLiveTelemetry(now: sampleTime, bpm: 60, rmssdMs: nil)
        }

        XCTAssertTrue(controller.isRinging, "Light-sleep HR rise inside smart window should start ringing")
        XCTAssertTrue(controller.canStopHaptics)

        controller.handleStrapEvents([
            WhoopEvent(ts: Int(currentNow.timeIntervalSince1970), kind: "DOUBLE_TAP(14)", payload: [:])
        ])
        try? await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertFalse(controller.isRinging, "Wrist DOUBLE_TAP(14) must stop active Smart Wake bursts")
        XCTAssertTrue(sentFrames.contains(where: { $0.count > 6 && $0[6] == 122 }), "Must send STOP_HAPTICS (cmd 122)")
        XCTAssertEqual(
            controller.strapArmedFor,
            sunSevenAM,
            "Stopping an early Smart Wake must immediately roll the strap RTC forward to tomorrow's wake"
        )

        // 3. Hardware STRAP_DRIVEN_ALARM_EXECUTED(57) disables a due one-time alarm and re-arms the next schedule.
        let napWake = makeDate(year: 2026, month: 12, day: 12, hour: 14, minute: 0)
        currentNow = makeDate(year: 2026, month: 12, day: 12, hour: 13, minute: 30)
        let nap = controller.addOneTimeAlarm(label: "Power Nap", fireDate: napWake, smartWindowMinutes: 0)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(controller.strapArmedFor, napWake)

        currentNow = napWake.addingTimeInterval(5)
        controller.handleStrapEvents([
            WhoopEvent(ts: Int(napWake.timeIntervalSince1970), kind: "STRAP_DRIVEN_ALARM_EXECUTED(57)", payload: [:])
        ])
        try? await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertEqual(controller.oneTimeAlarms.first(where: { $0.id == nap.id })?.enabled, false)
        XCTAssertEqual(controller.strapArmedFor, sunSevenAM, "After hardware one-time alarm executes, next recurring wake must re-arm")
    }
}
