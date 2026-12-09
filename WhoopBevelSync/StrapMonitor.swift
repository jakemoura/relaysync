import Foundation
import UserNotifications

/// Quiet background health monitor for the strap:
/// - **Low-battery alerts:** Notifies once at ≤20% and once at ≤10% per charge cycle (resets above 35%).
/// - **Stale-sync nudge:** Maintains a rolling 8-hour local notification that resets on every live sync;
///   only fires if the strap has been silent for 8+ hours (e.g. after an iPhone reboot).
@MainActor
final class StrapMonitor: ObservableObject {

    private static let lowBattEnabledKey = "wbs.monitor.lowBatteryEnabled"
    private static let staleEnabledKey = "wbs.monitor.staleSyncEnabled"
    private static let alerted20Key = "wbs.monitor.alerted20"
    private static let alerted10Key = "wbs.monitor.alerted10"
    private static let staleNotificationId = "wbs.monitor.staleSync"

    @Published var lowBatteryAlertsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(lowBatteryAlertsEnabled, forKey: Self.lowBattEnabledKey)
            if lowBatteryAlertsEnabled { requestPermission() }
        }
    }

    @Published var staleSyncAlertEnabled: Bool {
        didSet {
            UserDefaults.standard.set(staleSyncAlertEnabled, forKey: Self.staleEnabledKey)
            if staleSyncAlertEnabled {
                requestPermission()
                recordFreshSync()
            } else {
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.staleNotificationId])
            }
        }
    }

    private var lastStaleRescheduleAt: Date?

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.lowBattEnabledKey) == nil {
            defaults.set(true, forKey: Self.lowBattEnabledKey)
        }
        if defaults.object(forKey: Self.staleEnabledKey) == nil {
            defaults.set(true, forKey: Self.staleEnabledKey)
        }
        self.lowBatteryAlertsEnabled = defaults.bool(forKey: Self.lowBattEnabledKey)
        self.staleSyncAlertEnabled = defaults.bool(forKey: Self.staleEnabledKey)
    }

    /// Evaluates an incoming strap battery percentage (0...100).
    func handleBatteryUpdate(_ pct: Int) {
        let defaults = UserDefaults.standard
        // Reset per-charge-cycle flags once the strap is charged above 35%.
        if pct >= 35 {
            defaults.set(false, forKey: Self.alerted20Key)
            defaults.set(false, forKey: Self.alerted10Key)
            return
        }

        guard lowBatteryAlertsEnabled else { return }

        if pct <= 10, !defaults.bool(forKey: Self.alerted10Key) {
            defaults.set(true, forKey: Self.alerted10Key)
            defaults.set(true, forKey: Self.alerted20Key)
            postNotification(
                id: "wbs.monitor.batt10",
                title: "Strap battery critical (\(pct)%)",
                body: "Slide on the battery pack soon so you don't miss overnight sleep & HRV tracking."
            )
        } else if pct <= 20, !defaults.bool(forKey: Self.alerted20Key) {
            defaults.set(true, forKey: Self.alerted20Key)
            postNotification(
                id: "wbs.monitor.batt20",
                title: "Strap battery low (\(pct)%)",
                body: "Good time to top up your strap before bed."
            )
        }
    }

    /// Resets the rolling 8-hour stale-sync watchdog. Throttled to avoid spamming UNUserNotificationCenter at 1 Hz.
    func recordFreshSync(now: Date = Date()) {
        guard staleSyncAlertEnabled else { return }
        if let last = lastStaleRescheduleAt, now.timeIntervalSince(last) < 15 * 60 {
            return
        }
        lastStaleRescheduleAt = now

        let content = UNMutableNotificationContent()
        content.title = "Strap hasn't synced in 8 hours"
        content.body = "Open RelaySync briefly to resume background Bluetooth sync to Apple Health."
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 8 * 3600, repeats: false)
        let req = UNNotificationRequest(identifier: Self.staleNotificationId, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(req)
    }

    private func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postNotification(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
