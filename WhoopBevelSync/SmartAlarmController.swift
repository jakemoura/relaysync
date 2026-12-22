import Foundation
import UserNotifications
import WhoopProtocol

/// Smart Haptic Alarm controller for WHOOP 5.0 / MG supporting:
/// - **Ad-Hoc / One-Time Alarms:** Custom one-off date/time or quick timers (`+20m`, `+45m`, `+60m`, `+90m`)
///   that auto-disarm after firing without disturbing recurring routines.
/// - **Recurring Weekday (Mon–Fri) & Weekend (Sat–Sun) Schedules.**
///
/// Combines two layers for reliability:
/// 1. **Strap Hardware RTC Alarm (`SET_ALARM_TIME`, cmd 66):** Arms the earliest upcoming latest-wake time
///    directly on the strap's internal clock so it buzzes even if iOS suspends the app overnight.
/// 2. **Smart Light-Sleep Window (live BLE HR trend):** Inside `[latestWake - smartWindow, latestWake)`,
///    monitors live 1 Hz heart rate against the pre-window overnight sleep baseline and fires the wrist
///    buzz early (`RUN_HAPTIC_PATTERN_MAVERICK`, cmd 19) when light-sleep emergence is detected.
@MainActor
final class SmartAlarmController: ObservableObject {

    typealias AlarmSchedule = SmartAlarmPlanner.AlarmSchedule
    typealias OneTimeAlarm = SmartAlarmPlanner.OneTimeAlarm
    typealias ScheduleKind = SmartAlarmPlanner.ScheduleKind
    typealias NextWake = SmartAlarmPlanner.NextWake

    enum BuzzIntensity: Int, CaseIterable, Identifiable {
        case gentle = 2
        case medium = 4
        case strong = 7

        var id: Int { rawValue }
        var label: String {
            switch self {
            case .gentle: return "Gentle"
            case .medium: return "Medium"
            case .strong: return "Strong"
            }
        }
    }

    static let smartWindowOptions = [0, 15, 20, 30]

    private static let weekdayKey = "wbs.alarm.weekday"
    private static let weekendKey = "wbs.alarm.weekend"
    private static let oneTimeKey = "wbs.alarm.oneTime.v1"
    private static let intensityKey = "wbs.alarm.intensity"
    private static let lastFiredDayKey = "wbs.alarm.lastFiredDay"

    @Published var weekdayAlarm: AlarmSchedule {
        didSet {
            saveSchedule(weekdayAlarm, key: Self.weekdayKey)
            syncAlarmToStrap()
        }
    }

    @Published var weekendAlarm: AlarmSchedule {
        didSet {
            saveSchedule(weekendAlarm, key: Self.weekendKey)
            syncAlarmToStrap()
        }
    }

    @Published var oneTimeAlarms: [OneTimeAlarm] {
        didSet {
            saveOneTimeAlarms(oneTimeAlarms)
            syncAlarmToStrap()
        }
    }

    @Published var intensity: BuzzIntensity {
        didSet {
            defaults.set(intensity.rawValue, forKey: Self.intensityKey)
        }
    }

    @Published private(set) var strapArmedFor: Date?
    @Published private(set) var isRinging = false
    @Published private(set) var isTestBuzzing = false
    @Published private(set) var lastWakeNote: String?

    var canStopHaptics: Bool {
        isRinging || isTestBuzzing
    }

    private weak var ble: Whoop5BLEClient?
    private let defaults: UserDefaults
    private let calendar: Calendar
    private let clockNow: () -> Date
    private let sendNotifications: Bool
    var onLog: ((String) -> Void)?

    // Light-sleep emergence tracking (fed by live 1 Hz HR in background)
    private var sleepBaselineHR: Double?
    private var sleepBaselineSamples = 0
    private var recentWindowHR: [(ts: Date, bpm: Double)] = []
    private var firedOneTimeIds = Set<UUID>()
    private var ringBurstTask: Task<Void, Never>?
    private var testBuzzClearTask: Task<Void, Never>?
    private var needsResyncOnStop = false

    init(
        ble: Whoop5BLEClient,
        defaults: UserDefaults = .standard,
        calendar: Calendar = .current,
        clockNow: @escaping () -> Date = { Date() },
        sendNotifications: Bool = true
    ) {
        self.ble = ble
        self.defaults = defaults
        self.calendar = calendar
        self.clockNow = clockNow
        self.sendNotifications = sendNotifications

        self.weekdayAlarm = Self.loadSchedule(
            defaults: defaults,
            key: Self.weekdayKey,
            fallback: AlarmSchedule(enabled: false, hour: 6, minute: 30, smartWindowMinutes: 30)
        )
        self.weekendAlarm = Self.loadSchedule(
            defaults: defaults,
            key: Self.weekendKey,
            fallback: AlarmSchedule(enabled: false, hour: 8, minute: 0, smartWindowMinutes: 30)
        )
        let loadedOneTime = Self.loadOneTimeAlarms(defaults: defaults)
        self.oneTimeAlarms = SmartAlarmPlanner.prunedOneTimeAlarms(loadedOneTime, now: clockNow())
        let savedIntensity = defaults.integer(forKey: Self.intensityKey)
        self.intensity = BuzzIntensity(rawValue: savedIntensity) ?? .medium
    }

    // MARK: - Ad-Hoc / One-Time Alarm Management

    @discardableResult
    func addOneTimeAlarm(label: String, fireDate: Date, smartWindowMinutes: Int = 0) -> OneTimeAlarm {
        let now = clockNow()
        let resolvedDate: Date
        if fireDate <= now {
            let comps = calendar.dateComponents([.hour, .minute], from: fireDate)
            resolvedDate = SmartAlarmPlanner.nextOccurrence(
                hour: comps.hour ?? 7,
                minute: comps.minute ?? 0,
                from: now,
                calendar: calendar
            )
        } else {
            resolvedDate = fireDate
        }
        let item = OneTimeAlarm(
            label: label.trimmingCharacters(in: .whitespacesAndNewlines),
            fireDate: resolvedDate,
            smartWindowMinutes: smartWindowMinutes,
            enabled: true
        )
        oneTimeAlarms = SmartAlarmPlanner.prunedOneTimeAlarms(oneTimeAlarms + [item], now: now)
        lastWakeNote = "Added \(item.displayLabel) · \(resolvedDate.formatted(date: .abbreviated, time: .shortened))"
        onLog?("One-time alarm added: \(item.displayLabel) at \(resolvedDate.formatted(date: .abbreviated, time: .shortened)).")
        return item
    }

    @discardableResult
    func addQuickAdHocAlarm(minutes: Int, label: String? = nil) -> OneTimeAlarm {
        let now = clockNow()
        let target = SmartAlarmPlanner.quickTimerDate(minutesFromNow: minutes, from: now)
        let defaultLabel = minutes <= 30 ? "\(minutes)m Nap" : "\(minutes)m Timer"
        return addOneTimeAlarm(label: label ?? defaultLabel, fireDate: target, smartWindowMinutes: 0)
    }

    func toggleOneTimeAlarm(id: UUID, enabled: Bool) {
        guard let idx = oneTimeAlarms.firstIndex(where: { $0.id == id }) else { return }
        if enabled {
            firedOneTimeIds.remove(id)
            // If re-enabling a past one-time alarm, roll its time forward to the next occurrence
            if oneTimeAlarms[idx].fireDate <= clockNow() {
                let comps = calendar.dateComponents([.hour, .minute], from: oneTimeAlarms[idx].fireDate)
                oneTimeAlarms[idx].fireDate = SmartAlarmPlanner.nextOccurrence(
                    hour: comps.hour ?? 7,
                    minute: comps.minute ?? 0,
                    from: clockNow(),
                    calendar: calendar
                )
            }
        }
        oneTimeAlarms[idx].enabled = enabled
    }

    func deleteOneTimeAlarm(id: UUID) {
        firedOneTimeIds.remove(id)
        oneTimeAlarms.removeAll { $0.id == id }
    }

    // MARK: - Next Scheduled Wake

    /// Returns the earliest upcoming enabled wake across Weekday, Weekend, and Ad-Hoc one-time alarms.
    func nextWake(from now: Date? = nil, graceSeconds: TimeInterval = 0) -> NextWake? {
        let refNow = now ?? clockNow()
        let firedDay = defaults.string(forKey: Self.lastFiredDayKey)
        return SmartAlarmPlanner.nextWake(
            from: refNow,
            weekday: weekdayAlarm,
            weekend: weekendAlarm,
            oneTimeAlarms: oneTimeAlarms,
            lastFiredRecurringDay: firedDay,
            firedOneTimeIds: firedOneTimeIds,
            graceSeconds: graceSeconds,
            calendar: calendar
        )
    }

    // MARK: - Strap Commands

    /// Pushes the earliest upcoming latest-wake time to the WHOOP 5.0 RTC (or disables it if all alarms are off).
    func syncAlarmToStrap() {
        guard let ble else { return }
        guard let next = nextWake() else {
            strapArmedFor = nil
            if ble.isReadyForCommands {
                ble.disableStrapAlarm()
            }
            return
        }

        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-PREVIEW_MOCK") {
            strapArmedFor = next.latestWake
            return
        }
        #endif
        requestNotificationPermissionIfNeeded()

        if ble.isReadyForCommands {
            if ble.armStrapAlarm(wakeDate: next.latestWake, alarmId: 1) {
                strapArmedFor = next.latestWake
            }
        } else {
            strapArmedFor = nil
        }
    }

    /// Fires a short 2-pulse test buzz on the strap so you can verify haptic connectivity immediately.
    @discardableResult
    func testBuzz() -> Bool {
        guard let ble else { return false }
        let ok = ble.buzzStrap(loops: 2)
        if ok {
            let now = clockNow()
            isTestBuzzing = true
            testBuzzClearTask?.cancel()
            testBuzzClearTask = Task { @MainActor [weak self = self] in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.isTestBuzzing = false
            }
            lastWakeNote = "Test buzz sent at \(now.formatted(date: .omitted, time: .shortened))"
        }
        return ok
    }

    /// Stops any active alarm or test vibration bursts on the strap.
    func stopAlarm() {
        let shouldResync = needsResyncOnStop
        needsResyncOnStop = false
        ringBurstTask?.cancel()
        ringBurstTask = nil
        testBuzzClearTask?.cancel()
        testBuzzClearTask = nil
        isRinging = false
        isTestBuzzing = false
        ble?.stopHaptics()
        if shouldResync {
            syncAlarmToStrap()
        }
        onLog?("Smart alarm stopped by user.")
    }

    /// Buzzes the current 12-hour clock time on your wrist using `WhoopProtocol.HapticClock`
    /// (long pulse = tens, short pulse = units, separated by group/block pauses).
    func buzzCurrentTime() {
        guard let ble, ble.isReadyForCommands else { return }
        let now = Date()
        let comps = Calendar.current.dateComponents([.hour, .minute], from: now)
        let pulses = HapticClock.pulses(hour: comps.hour ?? 0, minute: comps.minute ?? 0, is24h: false)
        guard !pulses.isEmpty else { return }

        ringBurstTask?.cancel()
        isRinging = true
        lastWakeNote = "Haptic clock · \(now.formatted(date: .omitted, time: .shortened)) (\(pulses.count) pulses)"
        onLog?("Buzzing haptic clock for \(now.formatted(date: .omitted, time: .shortened)) (\(pulses.count) pulses).")

        ringBurstTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for pulse in pulses {
                guard !Task.isCancelled, self.isRinging else { break }
                self.ble?.buzzStrap(loops: pulse.isLong ? 2 : 1)
                let waitMs = pulse.durationMs + pulse.gapMs
                if waitMs > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
                }
            }
            if !Task.isCancelled {
                self.isRinging = false
            }
        }
    }

    // MARK: - Live Smart-Wake Evaluation (called at 1 Hz from SyncCoordinator)

    func ingestLiveTelemetry(now: Date = Date(), bpm: Int, rmssdMs: Double?) {
        guard bpm >= 35, bpm <= 160 else { return }
        // Use a 90s grace window so the exact latestWake BLE fallback can still fire right on time.
        guard let next = nextWake(from: now, graceSeconds: 90) else {
            sleepBaselineHR = nil
            sleepBaselineSamples = 0
            recentWindowHR.removeAll(keepingCapacity: false)
            return
        }

        let bpmD = Double(bpm)

        // 1. Pre-window overnight baseline (3 hours leading into windowStart)
        let baselineStart = next.windowStart.addingTimeInterval(-3 * 3600)
        if now >= baselineStart && now < next.windowStart {
            if let cur = sleepBaselineHR {
                let alpha = bpmD < cur ? 0.04 : 0.015
                sleepBaselineHR = cur * (1.0 - alpha) + bpmD * alpha
            } else {
                sleepBaselineHR = bpmD
            }
            sleepBaselineSamples += 1
            return
        }

        // 2. Inside the smart wake window [windowStart, latestWake)
        if now >= next.windowStart && now < next.latestWake {
            guard next.smartWindowMinutes > 0 else { return }

            recentWindowHR.append((ts: now, bpm: bpmD))
            let cutoff = now.addingTimeInterval(-90)
            recentWindowHR.removeAll { $0.ts < cutoff }

            guard recentWindowHR.count >= 20,
                  let baseline = sleepBaselineHR,
                  sleepBaselineSamples >= 60 else {
                return
            }

            let recentMean = recentWindowHR.suffix(20).map(\.bpm).reduce(0, +) / 20.0
            let delta = recentMean - baseline

            let earlySlice = recentWindowHR.prefix(10)
            let earlyMean = earlySlice.map(\.bpm).reduce(0, +) / Double(earlySlice.count)
            let risingTrend = (recentMean - earlyMean) >= 2.0

            if delta >= 5.0 || (delta >= 4.0 && risingTrend) {
                fireSmartWake(
                    for: next,
                    reason: String(format: "Light sleep detected (+%.0f bpm above %.0f bpm floor)", delta, baseline)
                )
            }
            return
        }

        // 3. Reached latestWake — belt-and-suspenders fire over BLE alongside the strap RTC alarm.
        if now >= next.latestWake && now.timeIntervalSince(next.latestWake) < 90 {
            fireSmartWake(for: next, reason: "Scheduled alarm time reached")
        }
    }

    private func fireSmartWake(for wake: NextWake, reason: String) {
        if wake.kind == .oneTime, let id = wake.oneTimeAlarmId {
            guard !firedOneTimeIds.contains(id) else { return }
            firedOneTimeIds.insert(id)
            if let idx = oneTimeAlarms.firstIndex(where: { $0.id == id }) {
                oneTimeAlarms[idx].enabled = false
            }
        } else {
            let todayKey = SmartAlarmPlanner.dayKey(for: wake.latestWake, calendar: calendar)
            guard defaults.string(forKey: Self.lastFiredDayKey) != todayKey else { return }
            defaults.set(todayKey, forKey: Self.lastFiredDayKey)
        }

        isRinging = true
        needsResyncOnStop = true
        let firedAt = clockNow()
        lastWakeNote = "\(wake.displayTitle) · \(firedAt.formatted(date: .omitted, time: .shortened)) (\(reason))"
        onLog?("Smart alarm firing (\(wake.displayTitle)): \(reason)")

        // Reset overnight baseline state
        sleepBaselineHR = nil
        sleepBaselineSamples = 0
        recentWindowHR.removeAll()

        // Send 3 spaced haptic bursts over 24 seconds (unless stopped early)
        let loops = intensity.rawValue
        ringBurstTask?.cancel()
        ringBurstTask = Task { @MainActor [weak self = self] in
            guard let self else { return }
            for burst in 0..<3 {
                guard !Task.isCancelled, self.isRinging else { break }
                self.ble?.buzzStrap(loops: loops)
                if burst < 2 {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                }
            }
            if !Task.isCancelled {
                self.needsResyncOnStop = false
                self.isRinging = false
                // Immediately re-arm the strap RTC with the next upcoming alarm
                self.syncAlarmToStrap()
            }
        }

        postLocalWakeNotification(wake: wake, reason: reason)
    }

    /// Handles live strap event packets (`DOUBLE_TAP`, `HAPTICS_TERMINATED`, `STRAP_DRIVEN_ALARM_EXECUTED`).
    func handleStrapEvents(_ events: [WhoopEvent], now: Date? = nil) {
        let refNow = now ?? clockNow()
        for event in events {
            if event.kind.hasPrefix("DOUBLE_TAP") {
                if canStopHaptics {
                    stopAlarm()
                }
            } else if event.kind.hasPrefix("HAPTICS_TERMINATED") {
                testBuzzClearTask?.cancel()
                testBuzzClearTask = nil
                isTestBuzzing = false
            } else if event.kind.hasPrefix("STRAP_DRIVEN_ALARM_EXECUTED") {
                let eventDate = Date(timeIntervalSince1970: TimeInterval(event.ts))
                guard abs(refNow.timeIntervalSince(eventDate)) <= 3600 else { continue }

                var mutatedOneTime = false
                for idx in oneTimeAlarms.indices where oneTimeAlarms[idx].enabled {
                    if abs(oneTimeAlarms[idx].fireDate.timeIntervalSince(eventDate)) <= 900 {
                        firedOneTimeIds.insert(oneTimeAlarms[idx].id)
                        oneTimeAlarms[idx].enabled = false
                        mutatedOneTime = true
                    }
                }

                if let dueRecurring = SmartAlarmPlanner.nextWake(
                    from: eventDate,
                    weekday: weekdayAlarm,
                    weekend: weekendAlarm,
                    oneTimeAlarms: [],
                    lastFiredRecurringDay: defaults.string(forKey: Self.lastFiredDayKey),
                    graceSeconds: 900,
                    calendar: calendar
                ), abs(dueRecurring.latestWake.timeIntervalSince(eventDate)) <= 900 {
                    let dayKey = SmartAlarmPlanner.dayKey(for: dueRecurring.latestWake, calendar: calendar)
                    defaults.set(dayKey, forKey: Self.lastFiredDayKey)
                }

                if !mutatedOneTime {
                    syncAlarmToStrap()
                }
            }
        }
    }

    // MARK: - Local Notification Fallback

    private func requestNotificationPermissionIfNeeded() {
        guard sendNotifications else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postLocalWakeNotification(wake: NextWake, reason: String) {
        guard sendNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = "RelaySync Alarm (\(wake.displayTitle))"
        content.body = reason
        content.sound = .default
        let req = UNNotificationRequest(identifier: "wbs.smartwake.\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    #if DEBUG && targetEnvironment(simulator)
    func applyPreviewMock() {
        if !weekdayAlarm.enabled && !weekendAlarm.enabled {
            weekendAlarm = AlarmSchedule(enabled: true, hour: 7, minute: 0, smartWindowMinutes: 30)
        }
        strapArmedFor = nextWake()?.latestWake ?? clockNow().addingTimeInterval(36_000)
    }
    #endif

    // MARK: - Persistence

    private func saveSchedule(_ schedule: AlarmSchedule, key: String) {
        if let data = try? JSONEncoder().encode(schedule) {
            defaults.set(data, forKey: key)
        }
    }

    private static func loadSchedule(defaults: UserDefaults, key: String, fallback: AlarmSchedule) -> AlarmSchedule {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AlarmSchedule.self, from: data) else {
            return fallback
        }
        return decoded
    }

    private func saveOneTimeAlarms(_ alarms: [OneTimeAlarm]) {
        if let data = try? JSONEncoder().encode(alarms) {
            defaults.set(data, forKey: Self.oneTimeKey)
        }
    }

    private static func loadOneTimeAlarms(defaults: UserDefaults) -> [OneTimeAlarm] {
        guard let data = defaults.data(forKey: keyForOneTimeAlarms()),
              let decoded = try? JSONDecoder().decode([OneTimeAlarm].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func keyForOneTimeAlarms() -> String {
        oneTimeKey
    }
}
