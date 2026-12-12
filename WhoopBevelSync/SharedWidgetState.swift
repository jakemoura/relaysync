import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Lightweight snapshot shared between the RelaySync app and its Lock Screen / Home Screen widget
/// via the configured App Group (`AppGroupID` in Info.plist).
struct RelayWidgetSnapshot: Codable, Equatable {
    var batteryPct: Int?
    var liveHeartRate: Int?
    var lastSyncAt: Date?
    var nextWakeLabel: String?
    var updatedAt: Date

    static let empty = RelayWidgetSnapshot(
        batteryPct: nil,
        liveHeartRate: nil,
        lastSyncAt: nil,
        nextWakeLabel: nil,
        updatedAt: Date()
    )
}

enum SharedWidgetStore {
    private static let snapshotKey = "wbs.widget.snapshot"

    /// Resolves the App Group identifier from Info.plist (`AppGroupID`).
    static var appGroupId: String? {
        Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String
    }

    private static let defaults: UserDefaults? = {
        guard let gid = appGroupId, !gid.isEmpty,
              FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: gid) != nil else {
            return nil
        }
        return UserDefaults(suiteName: gid)
    }()

    static func save(_ snapshot: RelayWidgetSnapshot) {
        guard let defaults else { return }
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: snapshotKey)
        }
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    static func load() -> RelayWidgetSnapshot {
        guard let data = defaults?.data(forKey: snapshotKey),
              let decoded = try? JSONDecoder().decode(RelayWidgetSnapshot.self, from: data) else {
            return .empty
        }
        return decoded
    }
}
