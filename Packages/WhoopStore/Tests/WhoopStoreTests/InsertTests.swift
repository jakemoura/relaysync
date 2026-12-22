import XCTest
import GRDB
import WhoopProtocol
@testable import WhoopStore

final class InsertTests: XCTestCase {
    private func sampleStreams() -> Streams {
        Streams(
            hr: [HRSample(ts: 1000, bpm: 60), HRSample(ts: 1001, bpm: 61)],
            rr: [RRInterval(ts: 1000, rrMs: 800), RRInterval(ts: 1000, rrMs: 820)],
            events: [WhoopEvent(ts: 1736365593, kind: "BLE_CONNECTION_DOWN(12)",
                                payload: ["foo": .int(7), "bar": .string("x")])],
            battery: [BatterySample(ts: 1736365593, soc: 25.5, mv: nil)])
    }

    func testInsertReturnsRowCounts() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDevice(id: "dev1", mac: "AA:BB", name: "Strap")
        let n = try await store.insert(sampleStreams(), deviceId: "dev1")
        XCTAssertEqual(n.hr, 2)
        XCTAssertEqual(n.rr, 2)
        XCTAssertEqual(n.events, 1)
        XCTAssertEqual(n.battery, 1)
    }

    func testV48RecordNumbersSurviveUpgradeBeforeAnyStrapIsKnown() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "history.sqlite").path
        let queue = try DatabaseQueue(path: path)
        try WhoopStore.makeMigrator().migrate(queue, upTo: "v48-ecg-waveform")
        func reading(_ ts: Int, _ index: Int) -> Streams {
            Streams(rr: [RRInterval(ts: ts, rrMs: 768, srcChannel: .whoop5Historical)],
                    v18Aux: [V18AuxSample(ts: ts, recordIndex: index, rrCount: 1)])
        }
        let original = reading(1000, 41)
        let fields = V18AuxCodec.pack(original.v18Aux[0])
        try await queue.write { db in
            try db.execute(sql: "INSERT INTO v18AuxSample (deviceId, ts, fields) VALUES ('strap', 1000, ?)",
                           arguments: [fields])
            try db.execute(sql: """
                INSERT INTO rrInterval (deviceId, ts, rrMs, ord, srcChannel) VALUES ('strap', 1000, 768, 0, ?)
                """, arguments: [RRSourceChannel.whoop5Historical.rawValue])
        }
        try queue.close()
        let store = try await WhoopStore(path: path)
        let fresh = try await store.insertHistory(reading(1001, 42), deviceId: "strap", peripheralId: "first")
        XCTAssertTrue(fresh)
        let reopened = try await WhoopStore(path: path)
        let conflict = try await reopened.insertHistory(reading(1002, 41), deviceId: "strap", peripheralId: "first")
        XCTAssertFalse(conflict)
        let retry = try await reopened.insertHistory(original, deviceId: "strap", peripheralId: "first")
        XCTAssertTrue(retry)
        let other = try await reopened.insertHistory(reading(1002, 41), deviceId: "another", peripheralId: "first")
        XCTAssertTrue(other)
        let beats = try await reopened.recoveryRRIntervals(deviceId: "strap", from: 0, to: 2000, windowSeconds: 300)
        XCTAssertEqual(beats.map(\.ts), [1000, 1001])
    }

    func testHistoryChecksRetainedMeasurementsAndBeatOrder() async throws {
        let store = try await WhoopStore.inMemory()
        let beats = [803, 811, 803].map { RRInterval(ts: 1000, rrMs: $0, srcChannel: .whoop5Historical) }
        let stored = Streams(hr: [HRSample(ts: 1000, bpm: 75)], rr: beats,
                             spo2: [SpO2Sample(ts: 1000, red: 9, ir: 11)],
                             skinTemp: [SkinTempSample(ts: 1000, raw: 3345, aux1Raw: 310)],
                             resp: [RespSample(ts: 1000, raw: 12)],
                             gravity: [GravitySample(ts: 1000, x: 0, y: 1, z: 0, dynAccel: 0.25)],
                             sleepState: [SleepStateSample(ts: 1000, state: 2, rawByte: 33)])
        try await store.insert(stored, deviceId: "strap")
        let verified = try await store.containsHistoryRecords(stored, deviceId: "strap")
        XCTAssertTrue(verified)
        for conflict in [
            Streams(hr: [HRSample(ts: 1000, bpm: 80)]),
            Streams(rr: [beats[0], beats[2], beats[1]]),
            Streams(rr: Array(beats.prefix(2))),
            Streams(spo2: [SpO2Sample(ts: 1000, red: 9, ir: 12)]),
            Streams(skinTemp: [SkinTempSample(ts: 1000, raw: 3345, aux1Raw: 310, aux2Raw: 310)]),
            Streams(resp: [RespSample(ts: 1000, raw: 15)]),
            Streams(gravity: [GravitySample(ts: 1000, x: 0, y: 1, z: 0, dynAccel: 0.5)]),
            Streams(sleepState: [SleepStateSample(ts: 1000, state: 2, rawByte: 32)])
        ] {
            try await store.insert(conflict, deviceId: "strap")
            let accepted = try await store.containsHistoryRecords(conflict, deviceId: "strap")
            XCTAssertFalse(accepted)
        }
    }

    func testHistoryRejectsMergedOrReorderedBeatListsBeforeChangingRecovery() async throws {
        let store = try await WhoopStore.inMemory()
        let beats = [768, 832, 768].map { RRInterval(ts: 1000, rrMs: $0, srcChannel: .whoop5Historical) }
        let record = V18AuxSample(ts: 1000, recordIndex: 41, rrCount: 3)
        for input in [Streams(rr: beats + beats, v18Aux: [record, record]),
                      Streams(rr: Array(beats.prefix(2)), v18Aux: [record]),
                      Streams(rr: beats)] {
            let accepted = try await store.insertHistory(input, deviceId: "strap", peripheralId: "first")
            XCTAssertFalse(accepted)
        }
        let empty = try await store.rrIntervals(deviceId: "strap", from: 1000, to: 1000, limit: 10)
        XCTAssertTrue(empty.isEmpty)

        let original = Streams(rr: beats, v18Aux: [record])
        let saved = try await store.insertHistory(original, deviceId: "strap", peripheralId: "first")
        XCTAssertTrue(saved)
        let reordered = Streams(rr: [beats[0], beats[2], beats[1]], v18Aux: [record])
        let conflict = try await store.insertHistory(reordered, deviceId: "strap", peripheralId: "first")
        XCTAssertFalse(conflict)
        let reread = try await store.recoveryRRIntervals(deviceId: "strap", from: 1000, to: 1000, windowSeconds: 300)
        XCTAssertEqual(reread.map(\.rrMs), [768, 832, 768])
    }

    func testInsertIsIdempotentByNaturalKey() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDevice(id: "dev1", mac: nil, name: nil)
        _ = try await store.insert(sampleStreams(), deviceId: "dev1")
        let second = try await store.insert(sampleStreams(), deviceId: "dev1")
        // Same natural keys → nothing new inserted the second time.
        XCTAssertEqual(second.hr, 0)
        XCTAssertEqual(second.rr, 0)
        XCTAssertEqual(second.events, 0)
        XCTAssertEqual(second.battery, 0)
        let stats = try await store.storageStats_rowCountsForTest()
        XCTAssertEqual(stats.hr, 2)
        XCTAssertEqual(stats.rr, 2)
        XCTAssertEqual(stats.events, 1)
        XCTAssertEqual(stats.battery, 1)
        XCTAssertEqual(stats.spo2, 0)
        XCTAssertEqual(stats.skinTemp, 0)
        XCTAssertEqual(stats.resp, 0)
        XCTAssertEqual(stats.gravity, 0)
    }

    func testUpsertDeviceUpdatesFields() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDevice(id: "dev1", mac: "AA", name: "first")
        try await store.upsertDevice(id: "dev1", mac: "BB", name: "second")
        let row = try await store.deviceRowForTest(id: "dev1")
        XCTAssertEqual(row?.mac, "BB")
        XCTAssertEqual(row?.name, "second")
    }

    func testTwoDevicesAreIndependent() async throws {
        let store = try await WhoopStore.inMemory()
        try await store.upsertDevice(id: "a", mac: nil, name: nil)
        try await store.upsertDevice(id: "b", mac: nil, name: nil)
        _ = try await store.insert(sampleStreams(), deviceId: "a")
        let nb = try await store.insert(sampleStreams(), deviceId: "b")
        XCTAssertEqual(nb.hr, 2)   // same ts/bpm but different deviceId → not a conflict
    }
}
