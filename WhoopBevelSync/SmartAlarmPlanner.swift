import Foundation

/// Pure, BLE/HealthKit-free alarm scheduling engine for RelaySync.
/// Combines recurring Weekday/Weekend schedules with unlimited Ad-Hoc (one-time) alarms
/// so `RelaySyncTests` can verify every scheduling, precedence, and auto-disarm rule
/// deterministically before any release build.
enum SmartAlarmPlanner {

    struct AlarmSchedule: Codable, Equatable {
        var enabled: Bool
        var hour: Int
        var minute: Int
        /// Smart wake window before `hour:minute` (0 = exact time, 15, 20, or 30 minutes).
        var smartWindowMinutes: Int

        var timeDate: Date {
            get {
                var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
                comps.hour = hour
                comps.minute = minute
                return Calendar.current.date(from: comps) ?? Date()
            }
            set {
                let comps = Calendar.current.dateComponents([.hour, .minute], from: newValue)
                hour = comps.hour ?? hour
                minute = comps.minute ?? minute
            }
        }
    }

    struct OneTimeAlarm: Codable, Equatable, Identifiable {
        var id: UUID
        var label: String
        var fireDate: Date
        /// Smart wake window before `fireDate` (0 = exact buzz, 15, 20, or 30 minutes).
        var smartWindowMinutes: Int
        var enabled: Bool

        init(
            id: UUID = UUID(),
            label: String = "",
            fireDate: Date,
            smartWindowMinutes: Int = 0,
            enabled: Bool = true
        ) {
            self.id = id
            self.label = label
            self.fireDate = fireDate
            self.smartWindowMinutes = smartWindowMinutes
            self.enabled = enabled
        }

        var displayLabel: String {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "One-time" : trimmed
        }
    }

    enum ScheduleKind: String, Equatable {
        case weekday = "Weekday"
        case weekend = "Weekend"
        case oneTime = "One-time"
    }

    struct NextWake: Equatable {
        let kind: ScheduleKind
        let label: String?
        let oneTimeAlarmId: UUID?
        let windowStart: Date
        let latestWake: Date
        let smartWindowMinutes: Int

        var displayTitle: String {
            if kind == .oneTime, let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return label
            }
            return kind.rawValue
        }
    }

    /// Returns the earliest upcoming enabled wake across recurring Weekday/Weekend schedules
    /// AND enabled Ad-Hoc one-time alarms.
    ///
    /// - Parameter graceSeconds: Allows a wake up to `graceSeconds` in the past to still be
    ///   returned (used by live BLE belt-and-suspenders evaluation at exact `latestWake`).
    static func nextWake(
        from now: Date,
        weekday: AlarmSchedule,
        weekend: AlarmSchedule,
        oneTimeAlarms: [OneTimeAlarm],
        lastFiredRecurringDay: String?,
        firedOneTimeIds: Set<UUID> = [],
        graceSeconds: TimeInterval = 0,
        calendar: Calendar = .current
    ) -> NextWake? {
        let cutoff = now.addingTimeInterval(-graceSeconds)

        // 1. Earliest upcoming recurring wake (Weekday Mon–Fri or Weekend Sat–Sun)
        var recurringCandidate: NextWake?
        if weekday.enabled || weekend.enabled {
            let todayStart = calendar.startOfDay(for: now)
            for dayOffset in 0...7 {
                guard let day = calendar.date(byAdding: .day, value: dayOffset, to: todayStart) else { continue }
                let wd = calendar.component(.weekday, from: day) // 1 = Sun, 2..6 = Mon..Fri, 7 = Sat
                let isWeekend = (wd == 1 || wd == 7)
                let schedule = isWeekend ? weekend : weekday
                guard schedule.enabled else { continue }

                var comps = calendar.dateComponents([.year, .month, .day], from: day)
                comps.hour = schedule.hour
                comps.minute = schedule.minute
                comps.second = 0
                guard let latest = calendar.date(from: comps) else { continue }

                if latest <= cutoff { continue }
                if dayOffset == 0, dayKey(for: latest, calendar: calendar) == lastFiredRecurringDay { continue }

                let winStart = latest.addingTimeInterval(-Double(schedule.smartWindowMinutes * 60))
                recurringCandidate = NextWake(
                    kind: isWeekend ? .weekend : .weekday,
                    label: nil,
                    oneTimeAlarmId: nil,
                    windowStart: winStart,
                    latestWake: latest,
                    smartWindowMinutes: schedule.smartWindowMinutes
                )
                break
            }
        }

        // 2. Earliest upcoming enabled Ad-Hoc one-time alarm
        let oneTimeCandidate: NextWake? = oneTimeAlarms
            .filter { $0.enabled && !firedOneTimeIds.contains($0.id) && $0.fireDate > cutoff }
            .min(by: { $0.fireDate < $1.fireDate })
            .map { item in
                let winStart = item.fireDate.addingTimeInterval(-Double(item.smartWindowMinutes * 60))
                return NextWake(
                    kind: .oneTime,
                    label: item.displayLabel,
                    oneTimeAlarmId: item.id,
                    windowStart: winStart,
                    latestWake: item.fireDate,
                    smartWindowMinutes: item.smartWindowMinutes
                )
            }

        // 3. Pick whichever fires earliest (tie-break: explicit one-time override wins)
        switch (recurringCandidate, oneTimeCandidate) {
        case let (r?, o?):
            return o.latestWake <= r.latestWake ? o : r
        case let (r?, nil):
            return r
        case let (nil, o?):
            return o
        case (nil, nil):
            return nil
        }
    }

    /// Computes the next future wall-clock occurrence of `hour:minute` (today if strictly after `now`, else tomorrow).
    static func nextOccurrence(
        hour: Int,
        minute: Int,
        from now: Date = Date(),
        calendar: Calendar = .current
    ) -> Date {
        var comps = calendar.dateComponents([.year, .month, .day], from: now)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        let todayCandidate = calendar.date(from: comps) ?? now
        if todayCandidate > now {
            return todayCandidate
        }
        return calendar.date(byAdding: .day, value: 1, to: todayCandidate) ?? todayCandidate.addingTimeInterval(86_400)
    }

    /// Computes an exact quick-timer fire date `minutesFromNow` minutes after `now`.
    static func quickTimerDate(minutesFromNow: Int, from now: Date = Date()) -> Date {
        now.addingTimeInterval(TimeInterval(max(1, minutesFromNow) * 60))
    }

    /// Removes disabled one-time alarms whose fire date is more than `staleHours` in the past.
    static func prunedOneTimeAlarms(
        _ alarms: [OneTimeAlarm],
        now: Date = Date(),
        staleHours: Double = 12
    ) -> [OneTimeAlarm] {
        let floor = now.addingTimeInterval(-staleHours * 3600)
        return alarms
            .filter { $0.enabled || $0.fireDate >= floor }
            .sorted { $0.fireDate < $1.fireDate }
    }

    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
