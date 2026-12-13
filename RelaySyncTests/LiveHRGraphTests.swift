import CoreBluetooth
import SQLite3
import XCTest
import WhoopProtocol
import WhoopStore
@testable import RelaySync

@MainActor
final class LiveHRGraphTests: XCTestCase {

    private var dbURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("whoop_bevel_sync.sqlite")
    }

    private func clearStoredHR() {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            return
        }
        sqlite3_busy_timeout(db, 2_000)
        sqlite3_exec(db, "DELETE FROM hrSample; DELETE FROM ppgHrSample;", nil, nil, nil)
        sqlite3_close(db)
    }

    override func setUp() {
        super.setUp()
        clearStoredHR()
    }

    override func tearDown() {
        clearStoredHR()
        super.tearDown()
    }

    func testRealtimeDataLiveStreamsPopulateLiveHRHistoryWithoutStandardBroadcast() async throws {
        let coordinator = SyncCoordinator()
        XCTAssertEqual(coordinator.liveHRHistory, [])

        coordinator.ble.onLiveStreams?(
            Streams(
                hr: [HRSample(ts: 1_776_085_140, bpm: 86)],
                rr: [RRInterval(ts: 1_776_085_140, rrMs: 698, srcChannel: .whoop5Realtime)]
            )
        )
        coordinator.ble.onLiveStreams?(
            Streams(
                hr: [HRSample(ts: 1_776_085_141, bpm: 88)],
                rr: [RRInterval(ts: 1_776_085_141, rrMs: 682, srcChannel: .whoop5Realtime)]
            )
        )

        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(coordinator.liveHRHistory, [86, 88])
    }

    func testDualTransportSameSecondSamplesAreDeduplicatedAtOneHertz() async throws {
        let coordinator = SyncCoordinator()

        coordinator.ble.onStandardHR?(1_776_085_200, 86, [700], .supportedDetected)
        coordinator.ble.onLiveStreams?(
            Streams(
                hr: [HRSample(ts: 1_776_085_200, bpm: 86)],
                rr: [RRInterval(ts: 1_776_085_200, rrMs: 700, srcChannel: .whoop5Realtime)]
            )
        )

        coordinator.ble.onStandardHR?(1_776_085_201, 89, [675], .supportedDetected)
        coordinator.ble.onLiveStreams?(
            Streams(
                hr: [HRSample(ts: 1_776_085_201, bpm: 89), HRSample(ts: 1_776_085_202, bpm: 0)],
                rr: [RRInterval(ts: 1_776_085_201, rrMs: 675, srcChannel: .whoop5Realtime)]
            )
        )

        XCTAssertEqual(coordinator.liveHRHistory, [86, 89])
    }

    func testMigrationRescoreSeedsLiveHRHistoryFromSubMinuteSQLiteSamples() async throws {
        let store = try await WhoopStore(path: dbURL.path)
        let deviceId = StrapProtocolAdapter.storeDeviceId(for: .whoop5)
        // Pick a timestamp safely mid-minute so all 4 samples fall inside ONE 60-second bucket.
        let nowTs = Int(Date().timeIntervalSince1970)
        let minuteFloor = (nowTs / 60) * 60
        let baseTs = (nowTs - minuteFloor >= 4) ? (nowTs - 3) : (minuteFloor - 10)

        _ = try await store.insert(
            Streams(hr: [
                HRSample(ts: baseTs, bpm: 84),
                HRSample(ts: baseTs + 1, bpm: 85),
                HRSample(ts: baseTs + 2, bpm: 86),
                HRSample(ts: baseTs + 3, bpm: 87),
            ]),
            deviceId: deviceId
        )

        UserDefaults.standard.set(false, forKey: "wbs.spo2BackfillMigrated.v1")
        let coordinator = SyncCoordinator()

        for _ in 0..<25 where coordinator.liveHRHistory.count < 2 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(coordinator.liveHRHistory, [84, 85, 86, 87])
    }

    func testRealWireFramesForWhoop4AndWhoop5FeedLiveHRGraphAndWallClockTimestamps() {
        func hexBytes(_ hex: String) -> [UInt8] {
            var out: [UInt8] = []
            var idx = hex.startIndex
            while idx < hex.endIndex {
                let next = hex.index(idx, offsetBy: 2)
                out.append(UInt8(hex[idx..<next], radix: 16)!)
                idx = next
            }
            return out
        }

        let savedFamily = UserDefaults.standard.string(forKey: "wbs.lastDetectedFamily")
        defer {
            if let savedFamily {
                UserDefaults.standard.set(savedFamily, forKey: "wbs.lastDetectedFamily")
            } else {
                UserDefaults.standard.removeObject(forKey: "wbs.lastDetectedFamily")
            }
        }

        // 1. WHOOP 4.0 REALTIME_DATA carries strap uptime seconds (31,538,447), NOT Unix epoch.
        UserDefaults.standard.set(DeviceFamily.whoop4.rawValue, forKey: "wbs.lastDetectedFamily")
        let coord4 = SyncCoordinator()
        var capturedWhoop4TS: Int?
        let prevCallback = coord4.ble.onLiveStreams
        coord4.ble.onLiveStreams = { streams in
            capturedWhoop4TS = streams.hr.first?.ts
            prevCallback?(streams)
        }

        let whoop4Frame = hexBytes("aa1800ff28000f3de10100003c01e8030000000000000000c64efbea")
        coord4.ble.handleProtocolNotification(
            whoop4Frame,
            from: Whoop5BLEClient.whoop4NotifyUUIDs[0],
            wallNow: 1_776_085_300
        )

        XCTAssertEqual(coord4.ble.liveHeartRate, 60)
        XCTAssertEqual(coord4.liveHRHistory, [60])
        XCTAssertEqual(capturedWhoop4TS, 1_776_085_300)

        // 2. WHOOP 5.0 / MG REALTIME_DATA carries real Unix seconds (1,780,916,382) and updates liveHRHistory.
        UserDefaults.standard.set(DeviceFamily.whoop5.rawValue, forKey: "wbs.lastDetectedFamily")
        let coord5 = SyncCoordinator()
        let whoop5Frame = hexBytes("aa011800010022e128029ea0266aae4762025b024b020000000001005ed515dc")
        coord5.ble.handleProtocolNotification(
            whoop5Frame,
            from: Whoop5BLEClient.whoop5NotifyUUIDs[0],
            wallNow: 1_780_916_382
        )

        XCTAssertEqual(coord5.ble.liveHeartRate, 98)
        XCTAssertEqual(coord5.liveHRHistory, [98])
    }
}
