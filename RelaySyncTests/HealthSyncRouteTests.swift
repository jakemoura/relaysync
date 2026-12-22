import Combine
import Foundation
import HealthKit
import SwiftUI
import UIKit
import WhoopProtocol
import WhoopStore
import XCTest
@testable import RelaySync

final class TestHealthStore: HKHealthStore, @unchecked Sendable {
    var allowed: Set<HKObjectType>
    let onSave: @Sendable (HKObject) throws -> Void
    var onNextSave: (@MainActor @Sendable () -> Void)?
    var onNextDelete: (@MainActor @Sendable () -> Void)?
    var nextSaveError: HKError?
    var nextDeleteError: HKError?
    private(set) var deletionRequests = 0
    private(set) var deletedIDs: [UUID] = []
    private(set) var savedQuantities: [HKQuantitySample] = []
    private(set) var savedStarts: [Int] = []
    private(set) var savedSyncIDs: [String] = []
    private(set) var savedVersions: [Int] = []
    private(set) var requestedReads: Set<HKObjectType> = []
    private(set) var readRequests: [Set<HKObjectType>] = []
    private(set) var requestedWrites: Set<HKSampleType> = []
    var unrequested: Set<HKObjectType> = []

    init(allow type: HKQuantityTypeIdentifier, onSave: @escaping @Sendable (HKObject) throws -> Void = { _ in XCTFail("Unexpected write") }) {
        self.allowed = [HKQuantityType(type)]
        self.onSave = onSave
        super.init()
    }

    override func authorizationStatus(for type: HKObjectType) -> HKAuthorizationStatus {
        if unrequested.contains(type) { return .notDetermined }
        return allowed.contains(type) ? .sharingAuthorized : .sharingDenied
    }

    override func requestAuthorization(
        toShare typesToShare: Set<HKSampleType>?,
        read typesToRead: Set<HKObjectType>?,
        completion: @escaping @Sendable (Bool, Error?) -> Void
    ) {
        requestedReads = typesToRead ?? []
        readRequests.append(requestedReads)
        requestedWrites = typesToShare ?? []
        completion(true, nil)
    }

    override func deleteObjects(
        of objectType: HKObjectType,
        predicate: NSPredicate,
        withCompletion completion: @escaping @Sendable (Bool, Int, Error?) -> Void
    ) {
        XCTAssertTrue(allowed.contains(objectType))
        deletionRequests += 1
        if let error = nextDeleteError {
            nextDeleteError = nil
            completion(false, 0, error)
            return
        }
        let before = savedQuantities.count
        savedQuantities.removeAll { sample in
            guard sample.quantityType == objectType,
                  let key = sample.metadata?[HKMetadataKeyExternalUUID] as? String else { return false }
            // A repeated one-day sync may replace only this app's sample for that key.
            return predicate == NSCompoundPredicate(andPredicateWithSubpredicates: [
                HKQuery.predicateForObjects(from: HKSource.default()),
                HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: [key])
            ])
        }
        completion(true, before - savedQuantities.count, nil)
    }

    override func delete(_ objects: [HKObject]) async throws {
        deletionRequests += 1
        if let action = onNextDelete {
            onNextDelete = nil
            await action()
        }
        if let error = nextDeleteError {
            nextDeleteError = nil
            throw error
        }
        deletedIDs += objects.map(\.uuid)
        let ids = Set(objects.map(\.uuid))
        savedQuantities.removeAll { ids.contains($0.uuid) }
    }

    override func save(_ objects: [HKObject]) async throws {
        for object in objects {
            try await save(object)
            guard let sample = object as? HKQuantitySample else { continue }
            if let id = sample.metadata?[HKMetadataKeySyncIdentifier] as? String,
               let version = sample.metadata?[HKMetadataKeySyncVersion] as? Int,
               let index = savedQuantities.firstIndex(where: {
                   $0.quantityType == sample.quantityType && $0.metadata?[HKMetadataKeySyncIdentifier] as? String == id
               }) {
                let prior = try XCTUnwrap(savedQuantities[index].metadata?[HKMetadataKeySyncVersion] as? Int)
                if version > prior { savedQuantities[index] = sample }
            } else {
                savedQuantities.append(sample)
            }
        }
    }

    override func save(_ object: HKObject) async throws {
        if let error = nextSaveError {
            nextSaveError = nil
            throw error
        }
        try onSave(object)
        if let action = onNextSave {
            onNextSave = nil
            await action()
        }
        if let sample = object as? HKSample {
            savedStarts.append(Int(sample.startDate.timeIntervalSince1970))
            if let id = sample.metadata?[HKMetadataKeySyncIdentifier] as? String {
                savedSyncIDs.append(id)
            }
            if let version = sample.metadata?[HKMetadataKeySyncVersion] as? Int {
                savedVersions.append(version)
            }
        }
    }
}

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
