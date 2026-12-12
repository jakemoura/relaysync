import Foundation

enum HealthSyncRoute: Equatable {
    case direct
    case shortcuts

    static func resolve(profileData: Data?, healthDataAvailable: Bool) -> Self {
        guard healthDataAvailable else { return .shortcuts }

        // Store-distributed builds may have no embedded profile. Only switch away
        // from direct sync when a readable profile rules out HealthKit.
        guard let profileData,
              let start = profileData.range(of: Data("<?xml".utf8)),
              let end = profileData.range(of: Data("</plist>".utf8), in: start.upperBound..<profileData.endIndex),
              let profile = try? PropertyListSerialization.propertyList(
                from: profileData[start.lowerBound..<end.upperBound],
                format: nil
              ) as? [String: Any],
              let entitlements = profile["Entitlements"] as? [String: Any] else {
            return .direct
        }

        return (entitlements["com.apple.developer.healthkit"] as? Bool) == true ? .direct : .shortcuts
    }
}
