import Foundation
import UserNotifications
import WhoopProtocol

/// Dual-schedule (Weekday Mon–Fri & Weekend Sat–Sun) Smart Haptic Alarm controller for WHOOP 5.0 / MG.
///
/// Combines two layers for reliability:
/// 1. **Strap Hardware RTC Alarm (`SET_ALARM_TIME`, cmd 66):** Arms the next upcoming latest-wake time
///    directly on the strap's internal clock so it buzzes even if iOS suspends the app overnight.
/// 2. **Smart Light-Sleep Window (live BLE HR trend):** Inside `[latestWake - smartWindow, latestWake)`,
///    monitors live 1 Hz heart rate against the pre-window overnight sleep baseline and fires the wrist
///    buzz early (`RUN_HAPTIC_PATTERN_MAVERICK`, cmd 19) when light-sleep emergence is detected.
@MainActor
final class SmartAlarmController: ObservableObject {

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

    enum ScheduleKind: String {
        case weekday = "Weekday"
        case weekend = "Weekend"
    }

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

    struct NextWake: Equatable {
        let kind: ScheduleKind
        let windowStart: Date
        let latestWake: Date
        let smartWindowMinutes: Int
    }

    static let smartWindowOptions = [0, 15, 20, 30]

    private static let weekdayKey = "wbs.alarm.weekday"
    private static let weekendKey = "wbs.alarm.weekend"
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

    @Published var intensity: BuzzIntensity {
        didSet {
            UserDefaults.standard.set(intensity.rawValue, forKey: Self.intensityKey)
        }
    }

    @Published private(set) var strapArmedFor: Date?
    @Published private(set) var isRinging = false
    @Published private(set) var lastWakeNote: String?

    private weak var ble: Whoop5BLEClient?
    var onLog: ((String) -> Void)?

    // Light-sleep emergence tracking (fed by live 1 Hz HR in background)
    private var sleepBaselineHR: Double?
    private var sleepBaselineSamples = 0
    private var recentWindowHR: [(ts: Date, bpm: Double)] = []
    private var ringBurstTask: Task<Void, Never>?

    init(ble: Whoop5BLEClient) {
        self.ble = ble

        self.weekdayAlarm = Self.loadSchedule(
            key: Self.weekdayKey,
            fallback: AlarmSchedule(enabled: false, hour: 6, minute: 30, smartWindowMinutes: 30)
        )
        self.weekendAlarm = Self.loadSchedule(
            key: Self.weekendKey,
            fallback: AlarmSchedule(enabled: false, hour: 8, minute: 0, smartWindowMinutes: 30)
        )
        let savedIntensity = UserDefaults.standard.integer(forKey: Self.intensityKey)
        self.intensity = BuzzIntensity(rawValue: savedIntensity) ?? .medium
    }

    // MARK: - Next Scheduled Wake

    /// Returns the earliest upcoming enabled wake (Weekday Mon–Fri or Weekend Sat–Sun) from `now`.
    func nextWake(from now: Date = Date()) -> NextWake? {
        guard weekdayAlarm.enabled || weekendAlarm.enabled else { return nil }
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: now)
        let firedDay = UserDefaults.standard.string(forKey: Self.lastFiredDayKey)

        for dayOffset in 0...7 {
            guard let day = cal.date(byAdding: .day, value: dayOffset, to: todayStart) else { continue }
            let wd = cal.component(.weekday, from: day) // 1 = Sun, 2..6 = Mon..Fri, 7 = Sat
            let isWeekend = (wd == 1 || wd == 7)
            let schedule = isWeekend ? weekendAlarm : weekdayAlarm
            guard schedule.enabled else { continue }

            var comps = cal.dateComponents([.year, .month, .day], from: day)
            comps.hour = schedule.hour
            comps.minute = schedule.minute
            comps.second = 0
            guard let latest = cal.date(from: comps) else { continue }

            if latest <= now { continue }
            if dayOffset == 0, Self.dayKey(for: latest) == firedDay { continue }

            let winStart = latest.addingTimeInterval(-Double(schedule.smartWindowMinutes * 60))
            return NextWake(
                kind: isWeekend ? .weekend : .weekday,
                windowStart: winStart,
                latestWake: latest,
                smartWindowMinutes: schedule.smartWindowMinutes
            )
        }
        return nil
    }

    // MARK: - Strap Commands

    /// Pushes the next upcoming latest-wake time to the WHOOP 5.0 RTC (or disables it if both alarms are off).
    func syncAlarmToStrap() {
        guard let ble else { return }
        guard let next = nextWake() else {
            strapArmedFor = nil
            if ble.isReadyForCommands {
                ble.disableStrapAlarm()
            }
            return
        }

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
            lastWakeNote = "Test buzz sent at \(Date().formatted(date: .omitted, time: .shortened))"
        }
        return ok
    }

    /// Stops any active alarm vibration bursts on the strap.
    func stopAlarm() {
        ringBurstTask?.cancel()
        ringBurstTask = nil
        isRinging = false
        ble?.stopHaptics()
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
        guard let next = nextWake(from: now) else {
            sleepBaselineHR = nil
            sleepBaselineSamples = 0
            recentWindowHR.removeAll(keepingCapacity: false)
            return
        }

        let bpmD = Double(bpm)

        // 1. Pre-window overnight baseline (3 hours leading into windowStart):
        //    Track a slow EMA of sleeping HR so we know the user's true overnight floor.
        let baselineStart = next.windowStart.addingTimeInterval(-3 * 3600)
        if now >= baselineStart && now < next.windowStart {
            if let cur = sleepBaselineHR {
                // Bias slightly downward so brief wake spikes don't inflate the sleep floor.
                let alpha = bpmD < cur ? 0.04 : 0.015
                sleepBaselineHR = cur * (1.0 - alpha) + bpmD * alpha
            } else {
                sleepBaselineHR = bpmD
            }
            sleepBaselineSamples += 1
            return
        }

        // 2. Inside the smart wake window [windowStart, latestWake):
        if now >= next.windowStart && now < next.latestWake {
            guard next.smartWindowMinutes > 0 else { return }

            recentWindowHR.append((ts: now, bpm: bpmD))
            let cutoff = now.addingTimeInterval(-90)
            recentWindowHR.removeAll { $0.ts < cutoff }

            // Need at least ~30 seconds of live readings inside the window and a pre-window baseline.
            guard recentWindowHR.count >= 20,
                  let baseline = sleepBaselineHR,
                  sleepBaselineSamples >= 60 else {
                return
            }

            let recentMean = recentWindowHR.suffix(20).map(\.bpm).reduce(0, +) / 20.0
            let delta = recentMean - baseline

            // Light-sleep / micro-arousal emergence: sustained HR rise >= 5 bpm above overnight sleep floor,
            // or >= 4 bpm with a clear upward slope across the last 60s.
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
        if now >= next.latestWake && now.timeIntervalSince(next.latestWake) < 120 {
            fireSmartWake(for: next, reason: "Latest wake time reached")
        }
    }

    private func fireSmartWake(for wake: NextWake, reason: String) {
        let todayKey = Self.dayKey(for: wake.latestWake)
        guard UserDefaults.standard.string(forKey: Self.lastFiredDayKey) != todayKey else { return }
        UserDefaults.standard.set(todayKey, forKey: Self.lastFiredDayKey)

        isRinging = true
        lastWakeNote = "\(wake.kind.rawValue) wake · \(Date().formatted(date: .omitted, time: .shortened)) (\(reason))"
        onLog?("Smart alarm firing (\(wake.kind.rawValue)): \(reason)")

        // Reset overnight baseline state for tomorrow
        sleepBaselineHR = nil
        sleepBaselineSamples = 0
        recentWindowHR.removeAll()

        // Send 3 spaced haptic bursts over 24 seconds (unless stopped early)
        let loops = intensity.rawValue
        ringBurstTask?.cancel()
        ringBurstTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for burst in 0..<3 {
                guard !Task.isCancelled, self.isRinging else { break }
                self.ble?.buzzStrap(loops: loops)
                if burst < 2 {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                }
            }
            if !Task.isCancelled {
                self.isRinging = false
                // Automatically arm the next day's RTC alarm (e.g. Fri -> Sat weekend alarm)
                self.syncAlarmToStrap()
            }
        }

        postLocalWakeNotification(wake: wake, reason: reason)
    }

    // MARK: - Local Notification Fallback

    private func requestNotificationPermissionIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postLocalWakeNotification(wake: NextWake, reason: String) {
        let content = UNMutableNotificationContent()
        content.title = "Smart Wake (\(wake.kind.rawValue))"
        content.body = reason
        content.sound = .default
        let req = UNNotificationRequest(identifier: "wbs.smartwake.\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    // MARK: - Persistence

    private static func dayKey(for date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func saveSchedule(_ schedule: AlarmSchedule, key: String) {
        if let data = try? JSONEncoder().encode(schedule) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func loadSchedule(key: String, fallback: AlarmSchedule) -> AlarmSchedule {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode(AlarmSchedule.self, from: data) else {
            return fallback
        }
        return decoded
    }
}
