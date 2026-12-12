import Foundation
import XCTest
@testable import RelaySync

final class HealthSyncRouteTests: XCTestCase {
    func testReSignedProfileWithoutHealthKitUsesShortcuts() throws {
        let profile = try signedProfile(entitlements: ["get-task-allow": true])

        XCTAssertEqual(HealthSyncRoute.resolve(profileData: profile, healthDataAvailable: true), .shortcuts)
    }

    func testProfileWithHealthKitUsesDirectSync() throws {
        let profile = try signedProfile(entitlements: ["com.apple.developer.healthkit": true])

        XCTAssertEqual(HealthSyncRoute.resolve(profileData: profile, healthDataAvailable: true), .direct)
    }

    func testProfileWithHealthKitExplicitlyDisabledUsesShortcuts() throws {
        let profile = try signedProfile(entitlements: ["com.apple.developer.healthkit": false])

        XCTAssertEqual(HealthSyncRoute.resolve(profileData: profile, healthDataAvailable: true), .shortcuts)
    }

    func testInstallWithoutEmbeddedProfileRetainsDirectSync() {
        XCTAssertEqual(HealthSyncRoute.resolve(profileData: nil, healthDataAvailable: true), .direct)
    }

    func testUnreadableProfileDoesNotMasqueradeAsMissingPermission() {
        let profile = Data("invalid profile".utf8)

        XCTAssertEqual(HealthSyncRoute.resolve(profileData: profile, healthDataAvailable: true), .direct)
    }

    func testDeviceWithoutHealthKitUsesShortcuts() {
        XCTAssertEqual(HealthSyncRoute.resolve(profileData: nil, healthDataAvailable: false), .shortcuts)
    }

    private func signedProfile(entitlements: [String: Bool]) throws -> Data {
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["Entitlements": entitlements],
            format: .xml,
            options: 0
        )
        return Data([0x30, 0x82, 0xff]) + plist + Data([0x00, 0xff])
    }
}
