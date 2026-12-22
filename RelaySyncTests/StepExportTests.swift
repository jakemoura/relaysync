import HealthKit
import XCTest
import WhoopProtocol
import WhoopStore
import ZIPFoundation
@testable import RelaySync

@MainActor
final class StepExportTests: XCTestCase {
    private let deviceId = "whoop-5"

    func testCompanionModeRequiresNewConsentOnUpgradeAndRestoresDirectSync() async throws {
        let defaults = UserDefaults.standard
        let key = "wbs.coexistWithWhoopApp"
        let direct = "wbs.directHistoryConfirmed"
        let priorConsent = defaults.object(forKey: direct)
        defer { defaults.set(priorConsent, forKey: direct) }
        let original = defaults.object(forKey: key)
        defer { defaults.set(original, forKey: key) }
        defaults.set(false, forKey: key)

        for family: DeviceFamily in [.whoop4, .whoop5] {
            defaults.removeObject(forKey: direct)
            let store = try await WhoopStore.inMemory()
            let ble = Whoop5BLEClient(forTesting: true)
            var commands: [[UInt8]] = []
            ble.configureForTesting(family: family) { commands.append($0) }
            let writer = HealthKitWriter(deviceId: StrapProtocolAdapter.storeDeviceId(for: family),
                                         healthStore: TestHealthStore(allow: .height))
            let coordinator = SyncCoordinator(ble: ble, health: writer, store: store)
            defer { withExtendedLifetime(coordinator) {} }
            ble.onHistoryEvent = nil
            ble.onOffloadComplete = nil
            XCTAssertTrue(coordinator.preserveStrapHistory)
            ble.triggerHistoricalOffload()
            ble.triggerHistoricalOffload(periodic: true)
            if family == .whoop5 {
                let packet = historyStart + historyReading(41, beats: [768]) + historyEnd
                for _ in 0..<2 {
                    ble.handleProtocolNotification(packet, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
                    await ble.waitForPendingHistory()
                }
                let beats = try await store.recoveryRRIntervals(deviceId: deviceId, from: 0, to: 1_800_000_000,
                                                               windowSeconds: 300)
                XCTAssertEqual(beats.map(\.rrMs), [768])
            }
            XCTAssertTrue(commands.isEmpty, "Neither a request nor a trim can go to the strap")
            XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
            coordinator.preserveStrapHistory = false
            XCTAssertTrue(commands.isEmpty)
            let restored = Whoop5BLEClient(forTesting: true)
            restored.configureForTesting(family: family) { commands.append($0) }
            let relaunched = SyncCoordinator(ble: restored, health: writer, store: store)
            XCTAssertFalse(relaunched.preserveStrapHistory)
            XCTAssertTrue(commands.isEmpty)
            restored.triggerHistoricalOffload()
            XCTAssertEqual(commands.map { $0[family == .whoop4 ? 6 : 10] }, [22])
            relaunched.preserveStrapHistory = true
            XCTAssertTrue(SyncCoordinator(ble: Whoop5BLEClient(forTesting: true), health: writer, store: store).preserveStrapHistory)
            XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
        }
    }

    func testCompanionModeRevokesQueuedChecksAndStalledRetriesEvenAfterReconfirmation() async throws {
        for family: DeviceFamily in [.whoop4, .whoop5] {
            let ble = Whoop5BLEClient(forTesting: true)
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            var commands: [UInt8] = []
            ble.configureForTesting(family: family, clockNow: { now }) {
                commands.append($0[family == .whoop4 ? 6 : 10])
            }
            ble.simulateHistoryMode(preserve: false)
            let timer = ble.startPeriodicOffloadTimer()
            defer { timer.invalidate() }
            timer.fire()
            ble.simulateHistoryMode(preserve: true)
            ble.simulateHistoryMode(preserve: false)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(commands, [])
            ble.triggerHistoricalOffload()
            let start = family == .whoop4 ? frameFromPayload([], type: 49, cmd: 1) : historyStart
            let uuid = family == .whoop4 ? Whoop5BLEClient.whoop4NotifyUUIDs[0] : Whoop5BLEClient.whoop5NotifyUUIDs[0]
            ble.handleProtocolNotification(start, from: uuid)
            now.addTimeInterval(180)
            ble.triggerHistoricalOffload()
            ble.simulateHistoryMode(preserve: true)
            ble.simulateHistoryMode(preserve: false)
            await ble.waitForPendingHistory()
            XCTAssertEqual(commands, [22])
        }
    }

    func testWhoop4TrimRequiresDurableReadingsThroughoutTransfer() async throws {
        let id = StrapProtocolAdapter.storeDeviceId(for: .whoop4)
        let ts = 1_780_800_000
        let uuid = Whoop5BLEClient.whoop4NotifyUUIDs[0]
        func chunk(_ index: UInt32, bpm: UInt8) -> [UInt8] {
            var payload = historyPayload(index, ts: UInt32(ts) + index, length: 83)
            payload[14] = bpm
            payload[15] = 1
            payload[16] = 0x20
            payload[17] = 0x03 // 800 ms
            return frameFromPayload([], type: 49, cmd: 1)
                + frameFromPayload(payload, type: 47, seq: 24)
                + frameFromPayload([UInt8](repeating: 1, count: 18), type: 49, cmd: 2)
        }

        enum Scenario: CaseIterable { case conflict, identical, fresh, companion }
        for scenario in Scenario.allCases {
            let store = try await WhoopStore.inMemory()
            let ble = Whoop5BLEClient(forTesting: true)
            var commands: [UInt8] = []
            ble.configureForTesting(family: .whoop4) { commands.append($0[6]) }
            let writer = HealthKitWriter(deviceId: id, healthStore: TestHealthStore(allow: .height))
            let coordinator = SyncCoordinator(ble: ble, health: writer, store: store)
            defer { withExtendedLifetime(coordinator) {} }
            ble.onHistoryEvent = nil
            ble.onOffloadComplete = nil
            if scenario == .conflict {
                try await store.insert(Streams(hr: [HRSample(ts: ts, bpm: 71)]), deviceId: id)
            }
            ble.simulateHistoryMode(preserve: scenario == .companion)
            ble.triggerHistoricalOffload()
            let packet = chunk(0, bpm: 63)
            ble.handleProtocolNotification(packet, from: uuid)
            if scenario == .conflict {
                // A good chunk queued behind the conflict must not clear the earlier reading.
                ble.handleProtocolNotification(chunk(1, bpm: 65), from: uuid)
            } else if scenario == .identical {
                await ble.waitForPendingHistory()
                XCTAssertEqual(commands, [22, 23])
                ble.handleProtocolNotification(packet, from: uuid)
            }
            await ble.waitForPendingHistory()
            let rows = try await store.hrSamples(deviceId: id, from: ts, to: ts + 1, limit: 4)
            XCTAssertEqual(rows.map(\.bpm), scenario == .conflict ? [71, 65] : [63], "\(scenario)")
            let beats = try await store.rrIntervals(deviceId: id, from: ts, to: ts, limit: 4)
            XCTAssertEqual(beats.map(\.rrMs), [800])
            switch scenario {
            case .conflict: XCTAssertEqual(commands, [22])
            case .identical: XCTAssertEqual(commands, [22, 23, 23])
            case .fresh: XCTAssertEqual(commands, [22, 23])
            case .companion: XCTAssertTrue(commands.isEmpty)
            }
        }
    }

    func testOnlyCompleteSavedDirectHistoryCanTrimOnEitherFamily() async {
        enum Scenario: CaseIterable { case passive, direct, failed, interrupted, revoked, damaged, split, undecodable }
        for family: DeviceFamily in [.whoop4, .whoop5] {
            let four = family == .whoop4
            let uuid = four ? Whoop5BLEClient.whoop4NotifyUUIDs[0] : Whoop5BLEClient.whoop5NotifyUUIDs[0]
            let other = four ? Whoop5BLEClient.whoop4NotifyUUIDs[1] : Whoop5BLEClient.whoop5NotifyUUIDs[1]
            let start = four ? frameFromPayload([], type: 49, cmd: 1) : historyStart
            let end = four ? frameFromPayload([UInt8](repeating: 1, count: 18), type: 49, cmd: 2) : historyEnd
            var payload = historyPayload(41, ts: 1_780_800_000, length: 83)
            payload[14] = 63
            let reading = four ? frameFromPayload(payload, type: 47, seq: 24) : historyReading(41, bpm: 63)
            for scenario in Scenario.allCases {
                let ble = Whoop5BLEClient(forTesting: true)
                var commands: [UInt8] = []
                var saves = 0
                ble.configureForTesting(family: family) { commands.append($0[four ? 6 : 10]) }
                ble.onHistoricalChunk = { [weak ble] streams, source in
                    XCTAssertEqual(source.family, family)
                    XCTAssertEqual(streams.hr.map(\.bpm), [63])
                    XCTAssertFalse(commands.contains(23))
                    saves += 1
                    if scenario == .revoked {
                        ble?.simulateHistoryMode(preserve: true)
                        ble?.simulateHistoryMode(preserve: false)
                    }
                    return scenario != .failed
                }
                if scenario != .passive { ble.simulateHistoryMode(preserve: false) }
                ble.triggerHistoricalOffload()
                ble.handleProtocolNotification(start + reading, from: uuid)
                if scenario == .damaged { ble.handleProtocolNotification([0, 1, 2, 3, 4, 5, 6, 7], from: uuid) }
                if scenario == .split { ble.handleProtocolNotification(Array(reading.prefix(10)), from: other) }
                if scenario == .undecodable {
                    let short = four ? frameFromPayload([], type: 47, seq: 24)
                                     : puffinCommandFrame(cmd: 0x80, seq: 18, payload: [], type: 47)
                    ble.handleProtocolNotification(short, from: uuid)
                }
                if scenario == .interrupted {
                    ble.disconnect()
                } else {
                    ble.handleProtocolNotification(end, from: uuid)
                }
                await ble.waitForPendingHistory()
                XCTAssertEqual(saves, 1, "\(family) \(scenario)")
                let expected: [UInt8] = scenario == .passive ? [] : (scenario == .direct ? [22, 23] : [22])
                XCTAssertEqual(commands, expected, "\(family) \(scenario)")
            }
        }
    }

    func testOneMinuteSyncRequestsStepHistoryWithoutOverlappingTransfers() async {
        let ble = Whoop5BLEClient(forTesting: true)
        let requested = expectation(description: "Asked for fresh step history")
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5) { frame in
            commands.append(frame[10])
            requested.fulfill()
        }
        ble.simulateHistoryMode(preserve: false)
        let timer = ble.startPeriodicOffloadTimer()
        defer { ble.disconnect() }
        XCTAssertEqual(timer.timeInterval, 60)
        timer.fire()
        timer.fire()
        await fulfillment(of: [requested], timeout: 1)
        XCTAssertEqual(commands, [22])
        XCTAssertEqual(ble.state, .offLoading(chunks: 0))
    }

    func testExtraMinuteOffloadsDoNotRescoreThreeDaysOfSleepEveryMinute() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var requested: XCTestExpectation?
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { _ in requested?.fulfill() }
        ble.simulateHistoryMode(preserve: false)
        let timer = ble.startPeriodicOffloadTimer()
        defer { ble.disconnect() }

        var syncs: [Whoop5BLEClient.OffloadSync] = []
        for elapsed in [0, 60, 600] {
            now = Date(timeIntervalSince1970: TimeInterval(1_800_000_000 + elapsed))
            let request = expectation(description: "Request at \(elapsed)s")
            requested = request
            let complete = expectation(description: "Completed at \(elapsed)s")
            ble.onOffloadComplete = { _, sync in
                syncs.append(sync)
                complete.fulfill()
            }
            timer.fire()
            await fulfillment(of: [request], timeout: 1)
            ble.handleProtocolNotification(
                puffinCommandFrame(cmd: 3, seq: 0, type: 49),
                from: Whoop5BLEClient.whoop5NotifyUUIDs[0]
            )
            await fulfillment(of: [complete], timeout: 1)
        }
        XCTAssertEqual(syncs, [.full, .steps, .full])
    }

    func testCoexistOffloadWaitsForTheLastStepChunkBeforeExport() async {
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop5) { _ in
            XCTFail("Coexist mode must not request or trim history")
        }
        var stored: [StepSample] = []
        let complete = expectation(description: "History is ready to export")
        ble.onHistoricalChunk = { streams, source in
            await Task.yield()
            XCTAssertEqual(source.receivedAt, 1_800_000_000)
            XCTAssertEqual(source.family, .whoop5)
            stored.append(contentsOf: streams.steps)
            return true
        }
        ble.onOffloadComplete = { chunks, sync in
            XCTAssertEqual(sync, .full)
            XCTAssertEqual(chunks, 1)
            XCTAssertEqual(stored.map(\.counter), [42])
            complete.fulfill()
        }

        let start = puffinCommandFrame(cmd: 1, seq: 0, type: 49)
        let end = puffinCommandFrame(cmd: 2, seq: 1, payload: [UInt8](repeating: 0, count: 18), type: 49)
        let done = puffinCommandFrame(cmd: 3, seq: 2, type: 49)
        ble.handleProtocolNotification(
            start + historyReading(42) + end + done, from: Whoop5BLEClient.whoop5NotifyUUIDs[0], wallNow: 1_800_000_000
        )
        await fulfillment(of: [complete], timeout: 2)
        XCTAssertEqual(ble.state, .connected)
        XCTAssertNotNil(ble.lastOffloadAt)
    }

    private let historyStart = puffinCommandFrame(cmd: 1, seq: 0, type: 49)
    private let historyEnd = puffinCommandFrame(cmd: 2, seq: 1,
        payload: [UInt8](repeating: 0, count: 10) + [1, 2, 3, 4, 5, 6, 7, 8], type: 49)
    private let historyComplete = puffinCommandFrame(cmd: 3, seq: 2, type: 49)

    private func historyPayload(_ index: UInt32, ts: UInt32, length: Int) -> [UInt8] {
        var payload = [UInt8](repeating: 0, count: length)
        withUnsafeBytes(of: index.littleEndian) { payload.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: ts.littleEndian) { payload.replaceSubrange(4..<8, with: $0) }
        return payload
    }

    private func historyReading(_ index: UInt32, ts: UInt32? = nil, counter: UInt16? = nil,
                                bpm: UInt8 = 0, sleepByte: UInt8 = 0, beats: [UInt16] = []) -> [UInt8] {
        // WHOOP 5 v18 payload starts at 11, record index at 11, timestamp at 15, step counter at 57.
        var payload = historyPayload(index, ts: ts ?? 0x6a26_9f00 + index, length: 109)
        payload[22 - 11] = bpm
        payload[23 - 11] = UInt8(beats.count)
        for (position, interval) in beats.enumerated() {
            let offset = 24 - 11 + position * 2
            withUnsafeBytes(of: interval.littleEndian) { payload.replaceSubrange(offset..<(offset + 2), with: $0) }
        }
        payload[81 - 11] = sleepByte
        let steps = counter ?? UInt16(truncatingIfNeeded: index)
        withUnsafeBytes(of: steps.littleEndian) { payload.replaceSubrange(46..<48, with: $0) }
        return puffinCommandFrame(cmd: 0x80, seq: 18, payload: payload, type: 47)
    }

    func testIntactMarkersCannotHideMissingStrapRecords() async {
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        // Both frames are valid, but 9,244 records are missing and the step counter jumped by 4,999.
        let before = historyReading(100, ts: 1_780_800_000, counter: 1_000)
        let after = historyReading(9_345, ts: 1_780_809_246, counter: 5_999)

        for passive in [true, false] {
            let ble = Whoop5BLEClient(forTesting: true)
            var commands: [UInt8] = []
            var trace: [HistoryTransferLog.Entry] = []
            ble.onHistoryEvent = { trace.append($0) }
            ble.configureForTesting(family: .whoop5) { commands.append($0[10]) }
            if !passive { ble.simulateHistoryMode(preserve: false) }
            let saved = expectation(description: "Kept only the two observed counters")
            ble.onHistoricalChunk = { streams, _ in
                XCTAssertEqual(streams.steps.map(\.counter), [1_000, 5_999])
                saved.fulfill()
                return true
            }
            let processed = expectation(description: "The gap prevents a complete download")
            ble.onOffloadComplete = { chunks, _ in
                XCTAssertEqual(chunks, 0)
                processed.fulfill()
            }

            if !passive { ble.triggerHistoricalOffload() }
            ble.handleProtocolNotification(historyStart + before, from: uuid)
            ble.handleProtocolNotification(after + historyEnd, from: uuid)
            await fulfillment(of: [saved], timeout: 2)
            XCTAssertEqual(commands, passive ? [] : [22], "Never trim past a missing record")
            ble.handleProtocolNotification(historyComplete, from: uuid)
            await fulfillment(of: [processed], timeout: 2)
            XCTAssertNil(ble.lastOffloadAt)
            XCTAssertEqual(trace.map(\.event), [
                .gap(missingRecords: 9_244, expectedUnix: 1_780_800_001, resumedUnix: 1_780_809_246),
                .partialSave(frames: 2, damaged: 0, rejectedTimes: 0, sawStart: true, sawEnd: true),
                .incomplete(completeChunks: 0)
            ])
            XCTAssertTrue(trace.allSatisfy { $0.preserveStrapHistory == passive })
        }
    }

    func testPassiveReconnectCannotHideASkipBetweenDownloads() async {
        let ble = Whoop5BLEClient(forTesting: true)
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        var saved: [Int] = []
        var gaps: [Int] = []
        ble.onHistoryEvent = { entry in
            if case .gap(let count, _, _) = entry.event { gaps.append(count) }
        }
        ble.onHistoricalChunk = { streams, _ in
            saved += streams.steps.map(\.counter)
            return true
        }
        let processed = expectation(description: "Both sides of the gap are available for scoring")
        ble.onOffloadComplete = { _, _ in processed.fulfill() }

        ble.configureForTesting(family: .whoop5) { _ in XCTFail("Must stay passive") }
        ble.handleProtocolNotification(historyStart + historyReading(100, counter: 1_000), from: uuid)
        ble.handleLinkLoss(isReconnecting: true) { _ in XCTFail("iOS owns the reconnect") }
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("Must stay passive") }
        let resumed = historyStart + historyReading(9_345, counter: 5_999) + historyEnd
        ble.handleProtocolNotification(resumed + historyComplete, from: uuid)

        await fulfillment(of: [processed], timeout: 2)
        XCTAssertEqual(saved, [1_000, 5_999])
        XCTAssertNil(ble.lastOffloadAt, "Reconnecting cannot make 9,244 missing records a successful download")
        ble.onOffloadComplete = nil
        for index: UInt32 in [9_346, 101] {
            ble.handleProtocolNotification(historyStart + historyReading(index) + historyEnd + historyComplete, from: uuid)
            await ble.waitForPendingHistory()
            XCTAssertNil(ble.lastOffloadAt, "A later tail or a partial repair cannot hide the remaining gap")
        }
        XCTAssertEqual(gaps, [9_244, 9_243], "Report a changed gap, not the same gap on every download")
    }

    func testDirectDownloadChecksRecordContinuityAcrossChunkBoundaries() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5) { commands.append($0[10]) }
        ble.simulateHistoryMode(preserve: false)
        let saved = expectation(description: "Saved all available chunks")
        saved.expectedFulfillmentCount = 3
        ble.onHistoricalChunk = { _, _ in
            saved.fulfill()
            return true
        }
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]

        ble.triggerHistoricalOffload()
        for reading in [
            historyReading(40, ts: 1_780_800_000),
            historyReading(41, ts: 1_780_801_800),
            historyReading(44, ts: 1_780_801_803),
        ] {
            ble.handleProtocolNotification(historyStart + reading + historyEnd, from: uuid)
        }
        await fulfillment(of: [saved], timeout: 2)
        XCTAssertEqual(commands, [22, 23, 23], "A recording pause is fine; a missing chunk is not")
    }

    func testWithheldAcknowledgementAllowsAnIdleDirectTransferToReplay() async throws {
        let ble = Whoop5BLEClient(forTesting: true)
        let store = try await WhoopStore.inMemory()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
        ble.simulateHistoryMode(preserve: false)
        var stored = expectation(description: "Stored the two available readings")
        ble.onHistoricalChunk = { [deviceId] streams, _ in
            do {
                try await store.insert(streams, deviceId: deviceId)
                stored.fulfill()
                return true
            } catch {
                XCTFail("History insert failed: \(error)")
                return false
            }
        }
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        ble.triggerHistoricalOffload()
        ble.handleProtocolNotification(historyStart + historyReading(41) + historyReading(43) + historyEnd, from: uuid)
        await fulfillment(of: [stored], timeout: 2)
        ble.triggerHistoricalOffload(periodic: true)
        XCTAssertEqual(commands, [22], "Do not overlap an active transfer")

        // A strap waiting for an acknowledgement may never send HISTORY_COMPLETE.
        now.addTimeInterval(180)
        ble.triggerHistoricalOffload(periodic: true)
        XCTAssertEqual(commands, [22, 22])
        stored = expectation(description: "Stored a replay that still skips record 42")
        ble.handleProtocolNotification(historyStart + historyReading(43) + historyEnd, from: uuid)
        await fulfillment(of: [stored], timeout: 2)
        XCTAssertEqual(commands, [22, 22], "A new start marker cannot erase a known gap")

        now.addTimeInterval(180)
        ble.triggerHistoricalOffload(periodic: true)
        stored = expectation(description: "Stored the replay with the missing reading")
        let readings = historyReading(41) + historyReading(42) + historyReading(43)
        ble.handleProtocolNotification(historyStart + readings + historyEnd, from: uuid)
        await fulfillment(of: [stored], timeout: 2)
        XCTAssertEqual(commands, [22, 22, 22, 23])
        let rows = try await store.stepSamples(deviceId: deviceId, from: 0, to: 1_800_000_000, limit: 10)
        XCTAssertEqual(rows.map(\.counter), [41, 42, 43])
    }

    func testDirectRetryMustIncludeAReadingThatFailedToSave() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
        ble.simulateHistoryMode(preserve: false)

        func download(_ readings: [UInt8], saveSucceeds: Bool) async {
            let attempted = expectation(description: "Attempted to save the history chunk")
            ble.onHistoricalChunk = { _, _ in
                attempted.fulfill()
                return saveSucceeds
            }
            ble.triggerHistoricalOffload(periodic: true)
            ble.handleProtocolNotification(historyStart + readings + historyEnd, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
            await fulfillment(of: [attempted], timeout: 2)
            now.addTimeInterval(180)
        }

        await download(historyReading(41), saveSucceeds: false)
        await download(historyReading(42), saveSucceeds: true)
        XCTAssertEqual(commands, [22, 22], "Seeing record 41 is not the same as saving it")
        await download(historyReading(41) + historyReading(42), saveSucceeds: true)
        XCTAssertEqual(commands, [22, 22, 22, 23])
    }

    func testDirectRetryCannotTrimPastARejectedTimestamp() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
        ble.simulateHistoryMode(preserve: false)
        var stored: [Int] = []
        ble.onHistoricalChunk = { streams, _ in
            stored += streams.steps.map(\.counter)
            return true
        }
        for batch in [historyReading(41) + historyReading(42, ts: 1), historyReading(43),
                      historyReading(42) + historyReading(43)] {
            ble.triggerHistoricalOffload()
            ble.handleProtocolNotification(historyStart + batch + historyEnd, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
            await ble.waitForPendingHistory()
            now.addTimeInterval(180)
        }
        XCTAssertEqual(stored, [41, 43, 42, 43])
        XCTAssertEqual(commands, [22, 22, 22, 23], "Only the replay with a valid record 42 may trim")
    }

    func testDirectRetryMustRecoverARejectedFirstRecord() async {
        for hasValidTail in [false, true] {
            let ble = Whoop5BLEClient(forTesting: true)
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            var commands: [UInt8] = []
            var stored: [Int] = []
            ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
            ble.simulateHistoryMode(preserve: false)
            ble.onHistoricalChunk = { streams, _ in
                XCTAssertFalse(streams.isEmpty)
                stored += streams.v18Aux.compactMap(\.recordIndex)
                return true
            }
            let first = historyReading(41, ts: 1) + (hasValidTail ? historyReading(42) : [])
            for batch in [first, historyReading(42), historyReading(41) + historyReading(42)] {
                ble.triggerHistoricalOffload()
                ble.handleProtocolNotification(historyStart + batch + historyEnd, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
                await ble.waitForPendingHistory()
                now.addTimeInterval(180)
            }
            XCTAssertEqual(stored, hasValidTail ? [42, 42, 41, 42] : [42, 41, 42])
            XCTAssertEqual(commands, [22, 22, 22, 23], "A valid successor cannot replace the rejected first record")
        }
    }

    func testDirectGapRequiresTheMissingRecordInStorageEvenWhenSecondsAreAdjacent() async throws {
        let store = try await WhoopStore.inMemory()
        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var commands: [UInt8] = []
        var events: [HistoryTransferLog.Event] = []
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
        let writer = HealthKitWriter(deviceId: deviceId, healthStore: TestHealthStore(allow: .height))
        let coordinator = SyncCoordinator(ble: ble, health: writer, store: store)
        ble.onHistoryEvent = { events.append($0.event) }
        ble.simulateHistoryMode(preserve: false)
        func download(_ readings: [UInt8]) async {
            ble.triggerHistoricalOffload()
            ble.handleProtocolNotification(historyStart + readings + historyEnd, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
            await ble.waitForPendingHistory()
            now.addTimeInterval(180)
        }

        let first = historyReading(41, ts: 1_780_800_000)
        let last = historyReading(43, ts: 1_780_800_001)
        await download(first + last)
        XCTAssertEqual(commands, [22])
        XCTAssertTrue(events.contains(.gap(missingRecords: 1, expectedUnix: 1_780_800_001, resumedUnix: 1_780_800_001)))
        await download(first)
        await download(historyReading(42, ts: 1_780_800_001))
        XCTAssertEqual(commands, [22, 22, 22], "SQLite kept record 43 at that second, not record 42")
        await download(historyReading(42, ts: 1_780_800_002) + last)
        let rows = try await store.v18AuxSamples(deviceId: coordinator.activeDeviceId, from: 0, to: 1_800_000_000)
        XCTAssertEqual(rows.compactMap(\.recordIndex), [41, 43, 42])
        XCTAssertEqual(commands, [22, 22, 22, 22, 23])
    }

    func testDirectTimerSavesStalledHistoryBeforeRetryingDespiteLiveHeartRate() async {
        for switchToPassive in [false, true] {
            let ble = Whoop5BLEClient(forTesting: true)
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            var commands: [UInt8] = []
            var events: [HistoryTransferLog.Event] = []
            ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
            ble.onHistoryEvent = { events.append($0.event) }
            ble.simulateHistoryMode(preserve: false)
            let timer = ble.startPeriodicOffloadTimer()
            defer { timer.invalidate() }
            let saving = expectation(description: "Saving the intact part of the stalled download")
            var resume: CheckedContinuation<Void, Never>?
            ble.onHistoricalChunk = { streams, _ in
                XCTAssertEqual(streams.steps.map(\.counter), [41])
                await withCheckedContinuation {
                    resume = $0
                    saving.fulfill()
                }
                return true
            }
            let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
            ble.triggerHistoricalOffload()
            ble.handleProtocolNotification(historyStart + historyReading(41), from: uuid)
            now.addTimeInterval(180)
            let live = puffinCommandFrame(cmd: 0x9e, seq: 2, payload: [0xa0, 0x26, 0x6a, 0, 0, 72, 0], type: 40)
            ble.handleProtocolNotification(live, from: uuid)
            XCTAssertEqual(ble.liveHeartRate, 72)
            timer.fire()
            await fulfillment(of: [saving], timeout: 2)
            ble.triggerHistoricalOffload()
            XCTAssertEqual(commands, [22], "The pending save must not be overtaken")
            ble.simulateHistoryMode(preserve: switchToPassive)
            resume?.resume()
            await ble.waitForPendingHistory()
            XCTAssertEqual(commands, switchToPassive ? [22] : [22, 22])
            XCTAssertEqual(events, [
                .stalledHistory(seconds: 180),
                .partialSave(frames: 1, damaged: 0, rejectedTimes: 0, sawStart: true, sawEnd: false)
            ] + (switchToPassive ? [] : [.directRetry]))
            XCTAssertNil(ble.lastOffloadAt)
            XCTAssertTrue(ble.isReadyForCommands)
        }
    }

    func testSyncNowRecoversStalledDirectHistoryWithoutOverlappingAnActiveDownload() async throws {
        let store = try await WhoopStore.inMemory()
        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
        let writer = HealthKitWriter(deviceId: deviceId, healthStore: TestHealthStore(allow: .height))
        let coordinator = SyncCoordinator(ble: ble, health: writer, store: store)
        ble.onHistoryEvent = nil
        ble.simulateHistoryMode(preserve: false)
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        ble.triggerHistoricalOffload()
        let interrupted = historyStart + historyReading(41) + Array(historyReading(42).prefix(27))
        ble.handleProtocolNotification(interrupted, from: uuid)
        now.addTimeInterval(60)
        await coordinator.syncNow()
        XCTAssertEqual(commands, [22])
        now.addTimeInterval(120)
        await coordinator.syncNow()
        XCTAssertEqual(commands, [22, 22])
        let partial = try await store.stepSamples(deviceId: deviceId, from: 0, to: 1_800_000_000, limit: 10)
        XCTAssertEqual(partial.map(\.counter), [41])
        XCTAssertNil(ble.lastOffloadAt)
        ble.handleProtocolNotification(historyStart + historyReading(41) + historyReading(42) + historyEnd, from: uuid)
        await ble.waitForPendingHistory()
        XCTAssertEqual(commands, [22, 22, 23])
        let final = try await store.stepSamples(deviceId: deviceId, from: 0, to: 1_800_000_000, limit: 10)
        XCTAssertEqual(final.map(\.counter), [41, 42])
    }

    func testDirectGapSurvivesPreserveEnabledBeforeDisconnect() async {
        let ble = Whoop5BLEClient(forTesting: true)
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var commands: [UInt8] = []
        var stored: [Int] = []
        ble.onHistoricalChunk = { streams, _ in
            stored += streams.v18Aux.compactMap(\.recordIndex)
            return true
        }
        func connect() {
            ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
            ble.simulateHistoryMode(preserve: false)
            ble.triggerHistoricalOffload()
        }
        connect()
        ble.handleProtocolNotification(historyStart + historyReading(41) + historyReading(43), from: uuid)
        ble.simulateHistoryMode(preserve: true)
        ble.handleLinkLoss(isReconnecting: true) { _ in XCTFail("iOS owns the reconnect") }
        connect()
        ble.handleProtocolNotification(historyStart + historyReading(43) + historyEnd, from: uuid)
        await ble.waitForPendingHistory()
        XCTAssertEqual(stored, [41, 43, 43])
        XCTAssertEqual(commands, [22, 22], "Revoking trim permission cannot erase the gap")
        now.addTimeInterval(180)
        ble.triggerHistoricalOffload()
        ble.handleProtocolNotification(historyStart + historyReading(42) + historyReading(43) + historyEnd, from: uuid)
        await ble.waitForPendingHistory()
        XCTAssertEqual(commands, [22, 22, 22, 23])
    }

    private func historyDatabase() throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appending(path: "history.sqlite")
    }

    private func reopenedTransfer(at url: URL, notifications: [[UInt8]], passive: Bool = false,
                                  strap: String = "first", otherChannel: [UInt8]? = nil) async throws -> [UInt8] {
        let store = try await WhoopStore(path: url.path)
        let ble = Whoop5BLEClient(forTesting: true)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5, peripheralID: strap) { frame in
            commands.append(frame[10])
            if frame[10] == 23 { XCTAssertEqual(Array(frame[12..<20]), [1, 2, 3, 4, 5, 6, 7, 8]) }
        }
        let writer = HealthKitWriter(deviceId: deviceId, healthStore: TestHealthStore(allow: .height))
        let coordinator = SyncCoordinator(ble: ble, health: writer, store: store)
        defer { withExtendedLifetime(coordinator) {} }
        ble.onHistoryEvent = nil
        if !passive {
            ble.simulateHistoryMode(preserve: false)
            ble.triggerHistoricalOffload()
        }
        for (position, bytes) in notifications.enumerated() {
            ble.handleProtocolNotification(bytes, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
            if position == 0, let otherChannel {
                ble.handleProtocolNotification(otherChannel, from: Whoop5BLEClient.whoop5NotifyUUIDs[1])
            }
        }
        if passive { ble.handleLinkLoss(isReconnecting: true) { _ in XCTFail("iOS owns reconnect") } }
        await ble.waitForPendingHistory()
        return commands
    }

    func testDirectReplayBoundarySurvivesReopeningTheStoreAndPassiveTraffic() async throws {
        let url = try historyDatabase()
        var commands: [UInt8] = []
        func reopenAndDownload(_ readings: [UInt8], passive: Bool = false, strap: String = "first") async throws {
            commands += try await reopenedTransfer(at: url, notifications: [historyStart + readings + historyEnd],
                                                   passive: passive, strap: strap)
        }

        try await reopenAndDownload(historyReading(41) + historyReading(43))
        try await reopenAndDownload(historyReading(43))
        try await reopenAndDownload(historyReading(44), passive: true)
        try await reopenAndDownload(historyReading(41))
        try await reopenAndDownload(historyReading(43))
        XCTAssertEqual(commands, [22, 22, 22, 22])
        try await reopenAndDownload(historyReading(42) + historyReading(43))
        XCTAssertEqual(commands, [22, 22, 22, 22, 22, 23])
        commands.removeAll()
        try await reopenAndDownload(historyReading(43))
        XCTAssertEqual(commands, [22, 23], "An already verified chunk can be repeated after a lost acknowledgement")

        commands.removeAll()
        var damaged = historyReading(91)
        damaged[11] ^= 7
        try await reopenAndDownload(damaged, strap: "second")
        try await reopenAndDownload(historyReading(44))
        try await reopenAndDownload(historyReading(92), strap: "second")
        XCTAssertEqual(commands, [22, 22, 23, 22], "Only the strap with the damaged start needs a matching replay")
        try await reopenAndDownload(historyReading(94) + historyReading(91), strap: "second")
        try await reopenAndDownload(historyReading(94), strap: "second")
        XCTAssertEqual(commands, [22, 22, 23, 22, 22, 22], "Recovering 91 out of order must not clear missing 93")
        try await reopenAndDownload(historyReading(91) + historyReading(92) + historyReading(93) + historyReading(94),
                                    strap: "second")
        XCTAssertEqual(commands.suffix(2), [22, 23])
    }

    func testEarlierGapsSurviveAPassiveTailOrDamagedLaterRecord() async throws {
        for passive in [true, false] {
            let url = try historyDatabase()
            var damaged = historyReading(43)
            damaged[11] ^= 1
            let first = passive ? historyReading(43) : historyStart + damaged + historyReading(41) + historyEnd
            let initial = try await reopenedTransfer(at: url, notifications: [first], passive: passive)
            XCTAssertEqual(initial, passive ? [] : [22])
            let retry = passive ? historyReading(41) + historyReading(43) : historyReading(43)
            for batch in [retry, historyReading(43), historyReading(44)] {
                let commands = try await reopenedTransfer(at: url, notifications: [historyStart + batch + historyEnd])
                XCTAssertEqual(commands, [22], "Seeing 43 before 41 is not proof of 42")
            }
            let replay = historyReading(42) + historyReading(43) + historyReading(44)
            let repaired = try await reopenedTransfer(at: url, notifications: [historyStart + replay + historyEnd])
            XCTAssertEqual(repaired, [22, 23])
        }
    }

    func testDamagedHeaderOrTypeCannotDisappearBeforeHistoryChecks() async throws {
        for offsets in [[6], [8], [6, 8]] {
            var damaged = historyReading(41)
            for offset in offsets { damaged[offset] ^= 1 }
            for split in [false, true] {
                let url = try historyDatabase()
                let tail = historyReading(42) + historyEnd
                let transfer = historyStart + damaged + tail
                let cut = historyStart.count + 9
                let fragments = split ? [Array(transfer[..<cut]), Array(transfer[cut...])] : [transfer]
                let first = try await reopenedTransfer(at: url, notifications: fragments)
                XCTAssertEqual(first, [22])
                let store = try await WhoopStore(path: url.path)
                let rows = try await store.stepSamples(deviceId: deviceId, from: 0, to: 1_800_000_000, limit: 10)
                XCTAssertEqual(rows.map(\.counter), [42])
                let retry = try await reopenedTransfer(at: url, notifications: [historyStart + tail])
                XCTAssertEqual(retry, [22])
                let replay = try await reopenedTransfer(at: url, notifications: [historyStart + historyReading(41) + tail])
                XCTAssertEqual(replay, [22, 23])
            }
            let url = try historyDatabase()
            let passive = try await reopenedTransfer(at: url, notifications: [damaged], passive: true)
            XCTAssertTrue(passive.isEmpty)
            for substitute in [historyReading(42), optical(41)] {
                let retry = try await reopenedTransfer(at: url, notifications: [historyStart + substitute + historyEnd])
                XCTAssertEqual(retry, [22], "The damaged record still needs its own replay even without a start marker")
            }
            let replay = try await reopenedTransfer(at: url, notifications: [historyStart + historyReading(41) + historyEnd])
            XCTAssertEqual(replay, [22, 23])
        }
    }

    func testUnidentifiedHistoryCannotBeClearedByAnotherChannelOrAfterRestart() async throws {
        let imu = puffinCommandFrame(cmd: 0x80, seq: 18,
            payload: historyPayload(41, ts: 0x6a26_9f00 + 41, length: 109), type: 52)
        let tail = historyReading(42) + historyEnd
        var badType = Array(optical(41).prefix(9))
        badType[8] ^= 1
        var badHeader = Array(optical(41).prefix(8))
        badHeader[6] ^= 1
        let prefixes = [1, 7, 8, 9, 14].map { Array(optical(41).prefix($0)) } + [Array(imu.prefix(27)), badType, badHeader]
        for prefix in prefixes {
            let url = try historyDatabase()
            let joined = prefix == badType || prefix == badHeader
            let passive = try await reopenedTransfer(at: url, notifications: [joined ? prefix : historyStart + prefix], passive: true)
            XCTAssertTrue(passive.isEmpty)
            let retry = try await reopenedTransfer(at: url, notifications: [historyStart + tail])
            XCTAssertEqual(retry, [22], "Lost a \(prefix.count)-byte prefix on disconnect")
            let substitute = try await reopenedTransfer(at: url, notifications: [historyStart + historyReading(41) + tail])
            XCTAssertEqual(substitute, [22], "An unknown record cannot be identified by guessing its index")

            let other = try historyDatabase()
            let end = try await reopenedTransfer(at: other, notifications: [historyStart, tail], otherChannel: prefix)
            XCTAssertEqual(end, [22], "END overlooked a \(prefix.count)-byte prefix on another channel")
            let next = try await reopenedTransfer(at: other, notifications: [historyStart + tail])
            XCTAssertEqual(next, [22])
        }
    }

    func testDamagedPassiveTypeAndIndexNeedTheOriginalReadingWithoutStart() async throws {
        let original = historyReading(41)
        for offsets in [[8, 11], [6, 8, 11]] {
            let url = try historyDatabase()
            var damaged = original
            for offset in offsets { damaged[offset] ^= 1 }
            let joined = try await reopenedTransfer(at: url, notifications: [damaged], passive: true)
            XCTAssertTrue(joined.isEmpty)
            let tail = historyReading(42) + historyEnd
            let retry = try await reopenedTransfer(at: url, notifications: [historyStart + tail])
            XCTAssertEqual(retry, [22])
            let replay = try await reopenedTransfer(at: url, notifications: [historyStart + original + tail])
            XCTAssertEqual(replay, [22, 23])
        }
    }

    func testSplitDamagedRecordCannotBeReplacedByItsCorruptIndex() async throws {
        let original = historyReading(40)
        var damaged = original
        damaged[11] ^= 1
        let next = historyReading(41)
        for cut in [12, 14, 15, 16, 17, 18, 19, 27, 64, damaged.count - 1] {
            let url = try historyDatabase()
            let fragments = [Array(damaged.prefix(cut)), Array(damaged.dropFirst(cut))]
            let passive = try await reopenedTransfer(at: url, notifications: fragments, passive: true)
            XCTAssertTrue(passive.isEmpty)
            let wrong = try await reopenedTransfer(at: url, notifications: [historyStart + next + historyEnd])
            XCTAssertEqual(wrong, [22], "The unverified index before byte \(cut) is not enough")
            let restored = try await reopenedTransfer(at: url, notifications: [historyStart + original + next + historyEnd])
            XCTAssertEqual(restored, [22, 23], "A clean replay of both readings must work after split \(cut)")

            let sameSecond = try historyDatabase()
            _ = try await reopenedTransfer(at: sameSecond, notifications: fragments, passive: true)
            let substitute = historyReading(41, ts: 0x6a26_9f00 + 40)
            let retry = try await reopenedTransfer(at: sameSecond, notifications: [historyStart + substitute + historyEnd])
            XCTAssertEqual(retry, [22], "The damaged index and second cannot override conflicting evidence at split \(cut)")
        }
    }

    func testDamagedTrailerAllowsAutomaticReplayAtEverySplit() async {
        let first = historyReading(41)
        let next = historyReading(42)
        var damaged = first
        damaged[damaged.count - 1] ^= 1
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        for cut in 1..<damaged.count {
            let ble = Whoop5BLEClient(forTesting: true)
            var commands: [UInt8] = []
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
            ble.simulateHistoryMode(preserve: false)
            ble.onHistoricalChunk = { _, _ in true }
            ble.triggerHistoricalOffload(periodic: true)
            ble.handleProtocolNotification(historyStart + Array(damaged.prefix(cut)), from: uuid)
            ble.handleProtocolNotification(Array(damaged.dropFirst(cut)) + historyEnd, from: uuid)
            await ble.waitForPendingHistory()
            for retry in [next, first + next] {
                now.addTimeInterval(180)
                ble.triggerHistoricalOffload(periodic: true)
                ble.handleProtocolNotification(historyStart + retry + historyEnd, from: uuid)
                await ble.waitForPendingHistory()
            }
            XCTAssertEqual(commands, [22, 22, 22, 23], "Split at \(cut)")
        }
    }

    func testDamagedTrailerNeitherIdentifiesNorPermanentlyBlocksAReading() async throws {
        let first = historyReading(41)
        let second = historyReading(42)
        for (split, following) in [(12, second), (15, second), (16, second), (18, second), (19, second),
                                   (64, second), (64, historyReading(42, sleepByte: 0x20))] {
            let url = try historyDatabase()
            let halves = [historyStart + Array(first.prefix(split)), Array(following.dropFirst(split)) + historyEnd]
            let spliced = try await reopenedTransfer(at: url, notifications: halves)
            XCTAssertEqual(spliced, [22])
            let wrong = try await reopenedTransfer(at: url, notifications: [historyStart + following + historyEnd])
            XCTAssertEqual(wrong, [22], "The matching trailer after byte \(split) belongs to 42, not to the lost reading")
            let repaired = try await reopenedTransfer(at: url, notifications: [historyStart + first + following + historyEnd])
            XCTAssertEqual(repaired, [22, 23], "Replayed both sides of split \(split)")
        }

        let url = try historyDatabase()
        let sameSecond = historyReading(42, ts: 0x6a26_9f00 + 41)
        let spliced = [historyStart + Array(first.prefix(19)), Array(sameSecond.dropFirst(19)) + historyEnd]
        _ = try await reopenedTransfer(at: url, notifications: spliced)
        let retry = try await reopenedTransfer(at: url, notifications: [historyStart + sameSecond + historyEnd])
        XCTAssertEqual(retry, [22], "Two records can share a timestamp, even when the suffix is intact")

        let ble = Whoop5BLEClient(forTesting: true)
        var commands: [UInt8] = []
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
        ble.simulateHistoryMode(preserve: false)
        ble.onHistoricalChunk = { _, _ in true }
        var damaged = first
        damaged[damaged.count - 1] ^= 1
        for batch in [damaged, second, first + second] {
            ble.triggerHistoricalOffload(periodic: true)
            ble.handleProtocolNotification(historyStart + batch + historyEnd, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
            await ble.waitForPendingHistory()
            now.addTimeInterval(180)
        }
        XCTAssertEqual(commands, [22, 22, 22, 23])
    }

    func testDisconnectDuringFirstRecordRequiresItsReplayAfterRestart() async throws {
        let step = historyReading(41, ts: 1_780_800_001)
        let waveform = optical(41)
        for (reading, other) in [(step, waveform), (waveform, step)] {
            let url = try historyDatabase()
            let partial = historyStart + Array(reading.prefix(27))
            let passive = try await reopenedTransfer(at: url, notifications: [partial], passive: true)
            XCTAssertTrue(passive.isEmpty)
            let tail = historyStart + historyReading(42) + historyEnd
            let retry = try await reopenedTransfer(at: url, notifications: [tail])
            XCTAssertEqual(retry, [22], "A disconnect must not drop the unfinished frame from the replay boundary")
            let substitute = try await reopenedTransfer(at: url, notifications: [historyStart + other + historyEnd])
            XCTAssertEqual(substitute, [22])
            let repaired = try await reopenedTransfer(at: url, notifications: [historyStart + reading + historyEnd])
            XCTAssertEqual(repaired, [22, 23])

            let interrupted = try historyDatabase()
            let end = try await reopenedTransfer(at: interrupted, notifications: [historyStart, historyReading(42) + historyEnd],
                                                 otherChannel: Array(reading.prefix(27)))
            XCTAssertEqual(end, [22])
            let skipped = try await reopenedTransfer(at: interrupted, notifications: [tail])
            XCTAssertEqual(skipped, [22], "A relaunch must retain the other channel's unfinished record")
            let replay = try await reopenedTransfer(at: interrupted, notifications: [historyStart + reading + historyEnd])
            XCTAssertEqual(replay, [22, 23], "A known prefix can still be recovered after relaunch")
        }
    }

    func testLatePartialIdentitySurvivesRelaunchWithoutDisconnect() async throws {
        let channels = Whoop5BLEClient.whoop5NotifyUUIDs
        let first = historyReading(41)
        let second = historyReading(42)
        for complete in [false, true] {
            let url = try historyDatabase()
            let store = try await WhoopStore(path: url.path)
            let ble = Whoop5BLEClient(forTesting: true)
            ble.configureForTesting(family: .whoop5, peripheralID: "first") { _ in XCTFail("Must stay passive") }
            ble.historyStore = { store }
            ble.onHistoricalChunk = { streams, _ in
                do {
                    try await store.insert(streams, deviceId: self.deviceId)
                    return true
                } catch {
                    XCTFail("Cannot save companion readings: \(error)")
                    return false
                }
            }
            ble.handleProtocolNotification(historyStart, from: channels[0])
            ble.handleProtocolNotification(Array(first.prefix(7)), from: channels[1])
            ble.handleProtocolNotification(second + historyEnd, from: channels[0])
            ble.handleProtocolNotification(Array(first[7..<64]), from: channels[1])
            if complete { ble.handleProtocolNotification(historyComplete, from: channels[0]) }
            await ble.waitForPendingHistory()

            let tail = try await reopenedTransfer(at: url, notifications: [historyStart + second + historyEnd], passive: true)
            XCTAssertTrue(tail.isEmpty)
            let waiting = try await store.strapHistoryCursor(deviceId: deviceId, peripheralId: "first")
            XCTAssertEqual(waiting?.unidentifiedLoss, false)
            XCTAssertEqual(waiting?.damagedRecords.isEmpty, false, "42 cannot account for the unfinished 41")
            let replay = try await reopenedTransfer(at: url, notifications: [historyStart + first + second + historyEnd],
                                                    passive: true)
            XCTAssertTrue(replay.isEmpty)
            let restored = try await store.strapHistoryCursor(deviceId: deviceId, peripheralId: "first")
            XCTAssertEqual(restored?.unidentifiedLoss, false)
            XCTAssertEqual(restored?.damagedRecords.isEmpty, true)
            XCTAssertEqual(restored?.confirmed, IndexSet(integersIn: 41...42))
        }
    }

    func testEndOnAnotherChannelCannotSkipAnUnfinishedReading() async {
        let channels = Whoop5BLEClient.whoop5NotifyUUIDs
        let reading = optical(41)
        for cut in [7, 9, 15, 19, 27] {
            let passive = Whoop5BLEClient(forTesting: true)
            var saved: [Int] = []
            passive.configureForTesting(family: .whoop5) { _ in XCTFail("Must stay passive") }
            passive.onHistoricalChunk = { streams, _ in
                saved += streams.v18Aux.compactMap(\.recordIndex) + streams.ppgWaveform.compactMap(\.recordIndex)
                return true
            }
            passive.handleProtocolNotification(historyStart + historyReading(42), from: channels[0])
            passive.handleProtocolNotification(Array(reading.prefix(cut)), from: channels[1])
            passive.handleProtocolNotification(historyEnd, from: channels[0])
            passive.handleProtocolNotification(Array(reading.dropFirst(cut)), from: channels[1])
            passive.handleProtocolNotification(historyComplete, from: channels[0])
            await passive.waitForPendingHistory()
            XCTAssertEqual(saved, [42, 41], "END on another channel must not discard a valid split at \(cut)")
        }

        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
        ble.simulateHistoryMode(preserve: false)
        ble.onHistoricalChunk = { _, _ in true }
        ble.triggerHistoricalOffload()
        ble.handleProtocolNotification(historyStart, from: channels[0])
        ble.handleProtocolNotification(Array(optical(41).prefix(27)), from: channels[1])
        ble.handleProtocolNotification(historyReading(42) + historyEnd, from: channels[0])
        await ble.waitForPendingHistory()
        XCTAssertEqual(commands, [22])
        now.addTimeInterval(180)
        ble.triggerHistoricalOffload()
        await ble.waitForPendingHistory()
        XCTAssertEqual(commands, [22, 22], "Retry only after the unfinished record is reserved")
        let first = historyStart + Array(optical(41).prefix(27))
        ble.handleProtocolNotification(first, from: channels[1])
        ble.handleProtocolNotification(Array(optical(41).dropFirst(27)) + historyEnd, from: channels[1])
        await ble.waitForPendingHistory()
        XCTAssertEqual(commands, [22, 22, 23], "A fragment after START on its own channel belongs to the new chunk")
    }

    func testSplitLiveHeaderSurvivesHistoryEndAndStallWithoutPausingDownloads() async throws {
        let live = puffinCommandFrame(cmd: 0x9e, seq: 2, payload: [0xa0, 0x26, 0x6a, 0, 0, 72, 0], type: 40)
        let channels = Whoop5BLEClient.whoop5NotifyUUIDs
        for stall in [false, true] {
            for cut in 1...9 {
                let store = try await WhoopStore.inMemory()
                let ble = Whoop5BLEClient(forTesting: true)
                var commands: [UInt8] = []
                var events: [HistoryTransferLog.Event] = []
                var now = Date(timeIntervalSince1970: 1_800_000_000)
                ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
                ble.simulateHistoryMode(preserve: false)
                ble.historyStore = { store }
                ble.onHistoricalChunk = { _, _ in true }
                ble.onHistoryEvent = { events.append($0.event) }
                ble.triggerHistoricalOffload(periodic: true)
                ble.handleProtocolNotification(historyStart + historyReading(41), from: channels[0])
                now.addTimeInterval(120)
                ble.handleProtocolNotification(Array(live.prefix(cut)), from: channels[1])
                if stall {
                    ble.triggerHistoricalOffload(periodic: true)
                } else {
                    ble.handleProtocolNotification(historyEnd, from: channels[0])
                }
                await ble.waitForPendingHistory()
                if cut < 9 { XCTAssertFalse(commands.contains(23), "The type is still unknown") }
                ble.handleProtocolNotification(Array(live.dropFirst(cut)), from: channels[1])
                await ble.waitForPendingHistory()
                XCTAssertEqual(ble.liveHeartRate, 72, "Split at \(cut), stall: \(stall)")
                XCTAssertEqual(events.contains(.stalledHistory(seconds: 120)), stall)
                XCTAssertFalse(events.contains(.unidentifiedLoss))
                let cursor = try await store.strapHistoryCursor(deviceId: deviceId, peripheralId: "simulator")
                XCTAssertEqual(cursor?.canTrim, true, "A verified live packet must not leave a hold on disk")
                now.addTimeInterval(180)
                ble.triggerHistoricalOffload(periodic: true)
                XCTAssertEqual(commands.last, 22)
                XCTAssertGreaterThanOrEqual(commands.filter { $0 == 22 }.count, 2)
                ble.handleProtocolNotification(historyStart + historyReading(41) + historyEnd, from: channels[0])
                await ble.waitForPendingHistory()
                XCTAssertEqual(commands.last, 23)
            }
        }
    }

    func testLiveHeaderCannotResolveAnotherChannelsDamagedReading() async throws {
        let channels = Whoop5BLEClient.whoop5NotifyUUIDs
        let live = puffinCommandFrame(cmd: 0x9e, seq: 2, payload: [0xa0, 0x26, 0x6a, 0, 0, 72, 0], type: 40)
        var damaged = historyReading(41)
        damaged[damaged.count - 1] ^= 1
        for cut in [8, 9, 15, 18, 19, 64] {
            let store = try await WhoopStore.inMemory()
            let ble = Whoop5BLEClient(forTesting: true)
            var commands: [UInt8] = []
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
            ble.simulateHistoryMode(preserve: false)
            ble.historyStore = { store }
            ble.onHistoricalChunk = { _, _ in true }
            ble.triggerHistoricalOffload(periodic: true)
            ble.handleProtocolNotification(historyStart + historyReading(42), from: channels[0])
            ble.handleProtocolNotification(Array(live.prefix(7)), from: channels[1])
            ble.handleProtocolNotification(Array(damaged.prefix(cut)), from: channels[2])
            ble.handleProtocolNotification(historyEnd, from: channels[0])
            ble.handleProtocolNotification(Array(live.dropFirst(7)), from: channels[1])
            await ble.waitForPendingHistory()
            let pending = try await store.strapHistoryCursor(deviceId: deviceId, peripheralId: "simulator")
            XCTAssertEqual(pending?.canTrim, false)
            XCTAssertEqual(ble.liveHeartRate, 72)
            ble.handleProtocolNotification(Array(damaged.dropFirst(cut)), from: channels[2])
            for retry in [historyReading(42), historyReading(41) + historyReading(42)] {
                now.addTimeInterval(180)
                ble.triggerHistoricalOffload(periodic: true)
                await ble.waitForPendingHistory()
                ble.handleProtocolNotification(historyStart + retry + historyEnd, from: channels[0])
                await ble.waitForPendingHistory()
            }
            XCTAssertEqual(commands, [22, 22, 22, 23], "Split at \(cut)")
        }
    }

    func testDamagedFirstRecordRequiresAnIntactReplayEvenIfItsIndexWasDamaged() async {
        for damageIndex in [false, true] {
            for withTail in [false, true] {
                let ble = Whoop5BLEClient(forTesting: true)
                var now = Date(timeIntervalSince1970: 1_800_000_000)
                var commands: [UInt8] = []
                var stored: [Int] = []
                ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
                ble.simulateHistoryMode(preserve: false)
                ble.onHistoricalChunk = { streams, _ in
                    stored += streams.v18Aux.compactMap(\.recordIndex)
                    return true
                }
                var damaged = historyReading(41)
                if damageIndex { damaged[11] ^= 3 } else { damaged[15] ^= 1 }
                let first = damaged + (withTail ? historyReading(42) : [])
                for batch in [first, historyReading(42), historyReading(41) + historyReading(42)] {
                    ble.triggerHistoricalOffload()
                    ble.handleProtocolNotification(historyStart + batch + historyEnd, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
                    await ble.waitForPendingHistory()
                    now.addTimeInterval(180)
                }
                XCTAssertEqual(stored, withTail ? [42, 42, 41, 42] : [42, 41, 42])
                XCTAssertEqual(commands, [22, 22, 22, 23], "A bad checksum cannot establish a trusted first index")
            }
        }
    }

    private func optical(_ index: UInt32, ts: UInt32 = 1_780_800_001, delta: UInt8 = 7,
                         burst: UInt8 = 2, base: UInt8 = 90, length: Int = 73) -> [UInt8] {
        var payload = historyPayload(index, ts: ts, length: length)
        payload[10] = burst
        payload[12] = base
        payload[16] = delta
        return puffinCommandFrame(cmd: 0x80, seq: 26, payload: payload, type: 47)
    }

    func testDirectReplayVerifiesTheStoredOpticalRecordBeforeTrimming() async throws {
        let store = try await WhoopStore.inMemory()
        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
        let writer = HealthKitWriter(deviceId: deviceId, healthStore: TestHealthStore(allow: .height))
        let coordinator = SyncCoordinator(ble: ble, health: writer, store: store)
        ble.onHistoryEvent = nil
        ble.simulateHistoryMode(preserve: false)
        func download(_ readings: [UInt8]) async {
            ble.triggerHistoricalOffload()
            ble.handleProtocolNotification(historyStart + readings + historyEnd, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
            await ble.waitForPendingHistory()
            now.addTimeInterval(180)
        }
        await download(historyReading(41, ts: 1_780_800_000) + optical(43))
        await download(optical(42, delta: 8))
        await download(optical(42, burst: 3))
        await download(optical(42, base: 91))
        await download(optical(42))
        XCTAssertEqual(commands, [22, 22, 22, 22, 22], "The retained row belongs to 43, not 42")
        await download(optical(42, ts: 1_780_800_002, delta: 8) + optical(43))
        let rows = try await store.ppgWaveformSamples(deviceId: coordinator.activeDeviceId, from: 0, to: 1_800_000_000)
        XCTAssertEqual(rows.map(\.recordIndex), [43, 42])
        XCTAssertEqual(rows.map { $0.samples.first }, [7, 8])
        XCTAssertEqual(commands, [22, 22, 22, 22, 22, 22, 23])
        await download(optical(43, delta: 9))
        XCTAssertEqual(commands.last, 22, "A matching record number alone is not proof of a saved waveform")

        let header = historyPayload(44, ts: 1_780_800_003, length: 9)
        let incomplete = puffinCommandFrame(cmd: 0x80, seq: 26, payload: header, type: 47)
        await download(incomplete + historyReading(44, ts: 1_780_800_003))
        XCTAssertEqual(commands.last, 22, "A step record with the same time and index cannot stand in for a waveform")
    }

    func testStepRetryCannotReplaceAnUnconfirmedWaveformAfterRestart() async throws {
        let url = try historyDatabase()
        let step = historyReading(44, ts: 1_780_800_001)
        let header = historyPayload(44, ts: 1_780_800_001, length: 9)
        let incomplete = puffinCommandFrame(cmd: 0x80, seq: 26, payload: header, type: 47)
        for batch in [incomplete + step, step, historyReading(45)] {
            let commands = try await reopenedTransfer(at: url, notifications: [historyStart + batch + historyEnd])
            XCTAssertEqual(commands, [22])
        }
        let repaired = try await reopenedTransfer(at: url, notifications: [historyStart + optical(44) + historyEnd])
        XCTAssertEqual(repaired, [22, 23])
    }

    func testCompleteReplayRepairsOnlyAMatchingShortWaveform() async throws {
        let url = try historyDatabase()
        let short = optical(44, length: 21)
        let first = try await reopenedTransfer(at: url, notifications: [historyStart + short + historyEnd])
        XCTAssertEqual(first, [22])
        let store = try await WhoopStore(path: url.path)
        let partial = PpgWaveformSample(ts: 1_780_800_001, samples: [7, 0], burstIndex: 2, baseCode: 90, recordIndex: 44)
        try await store.insert(Streams(ppgWaveform: [partial]), deviceId: deviceId)
        let other = try await reopenedTransfer(at: url, notifications: [historyStart + optical(45) + historyEnd])
        XCTAssertEqual(other, [22])
        let same = try await reopenedTransfer(at: url, notifications: [historyStart + optical(44) + historyEnd])
        XCTAssertEqual(same, [22], "The unsaved record 45 still needs its own replay")
        let replay = optical(44) + optical(45, ts: 1_780_800_002)
        let repaired = try await reopenedTransfer(at: url, notifications: [historyStart + replay + historyEnd])
        XCTAssertEqual(repaired, [22, 23])
        let rows = try await store.ppgWaveformSamples(deviceId: deviceId, from: 0, to: 1_800_000_000)
        XCTAssertEqual(rows.map(\.recordIndex), [44, 45])
        XCTAssertEqual(rows.map { $0.samples.count }, [24, 24])
    }

    func testHeaderOnlyOrConflictingV18CannotClearHistory() async throws {
        let url = try historyDatabase()
        let header = historyPayload(41, ts: 0x6a26_9f00 + 41, length: 9)
        let partial = puffinCommandFrame(cmd: 0x80, seq: 18, payload: header, type: 47)
        let first = try await reopenedTransfer(at: url, notifications: [historyStart + partial + historyEnd])
        XCTAssertEqual(first, [22])
        let good = historyReading(41, bpm: 71)
        let repaired = try await reopenedTransfer(at: url, notifications: [historyStart + good + historyEnd])
        XCTAssertEqual(repaired, [22, 23])
        for conflict in [historyReading(41, bpm: 71, sleepByte: 0x20), historyReading(41, bpm: 81)] {
            let commands = try await reopenedTransfer(at: url, notifications: [historyStart + conflict + historyEnd])
            XCTAssertEqual(commands, [22])
        }
        let store = try await WhoopStore(path: url.path)
        let sleep = try await store.sleepStateSamples(deviceId: deviceId, from: 0, to: 1_800_000_000)
        XCTAssertEqual(sleep.map(\.state), [0], "Keep the original reading, but do not confirm the conflicting replay")
    }

    func testRepeatedHistoryFramesPreserveOnlyTheBeatsWithinEachReading() async throws {
        let url = try historyDatabase()
        let one = historyReading(41, beats: [768])
        let two = historyReading(42, beats: [832, 832])
        for batch in [one + two + one + two, one + two] {
            let commands = try await reopenedTransfer(at: url, notifications: [historyStart + batch + historyEnd])
            XCTAssertEqual(commands, [22, 23])
            let store = try await WhoopStore(path: url.path)
            let records = try await store.v18AuxSamples(deviceId: deviceId, from: 0, to: 1_800_000_000)
            let beats = try await store.recoveryRRIntervals(deviceId: deviceId, from: 0, to: 1_800_000_000, windowSeconds: 300)
            XCTAssertEqual(records.map(\.rrCount), [1, 2])
            XCTAssertEqual(beats.map(\.rrMs), [768, 832, 832])
        }
    }

    func testConflictingBeatsCannotAlterRecoveryOrPreventACleanRetry() async throws {
        let original = historyReading(41, beats: [768])
        let next = historyReading(42, beats: [880])
        for separate in [false, true] {
            let url = try historyDatabase()
            if separate {
                let saved = try await reopenedTransfer(at: url, notifications: [historyStart + original + historyEnd])
                XCTAssertEqual(saved, [22, 23])
            }
            for intervals: [UInt16] in [[832], [768, 768], []] {
                let conflicting = historyReading(41, beats: intervals)
                let batch = (separate ? [] : original) + conflicting + next
                let commands = try await reopenedTransfer(at: url, notifications: [historyStart + batch + historyEnd])
                XCTAssertEqual(commands, [22])
                let store = try await WhoopStore(path: url.path)
                let beats = try await store.recoveryRRIntervals(deviceId: deviceId, from: 0, to: 1_800_000_000, windowSeconds: 300)
                XCTAssertEqual(beats.map(\.rrMs), [768, 880], "Do not mix conflicting beats or discard the next reading")
            }
            let shifted = historyReading(41, ts: 0x6a26_9f00 + 43, beats: [832])
            let changedTime = try await reopenedTransfer(at: url, notifications: [historyStart + shifted + historyEnd])
            XCTAssertEqual(changedTime, [22], "Changing the timestamp does not make a second record 41")
            let store = try await WhoopStore(path: url.path)
            let recovery = try await store.recoveryRRIntervals(deviceId: deviceId, from: 0, to: 1_800_000_000, windowSeconds: 300)
            XCTAssertEqual(recovery.map(\.rrMs), [768, 880])
            let tail = try await reopenedTransfer(at: url, notifications: [historyStart + next + historyEnd])
            XCTAssertEqual(tail, [22], "The conflict is still unresolved")
            let replay = try await reopenedTransfer(at: url, notifications: [historyStart + original + next + historyEnd])
            XCTAssertEqual(replay, [22, 23])
            let other = try await reopenedTransfer(at: url, notifications: [historyStart + shifted + historyEnd], strap: "second")
            XCTAssertEqual(other, [22, 23], "Record numbers belong to one strap")
        }
    }

    func testFirstDownloadAfterUpgradeCannotDuplicateLegacyBeatsAtANewTime() async throws {
        let original = historyReading(41, beats: [768])
        let legacy = extractHistoricalStreams([parseFrame(original, family: .whoop5)],
            deviceClockRef: 1_800_000_000, wallClockRef: 1_800_000_000, family: .whoop5)
        for passive in [true, false] {
            for beat: UInt16 in [768, 832] {
                let url = try historyDatabase()
                let store = try await WhoopStore(path: url.path)
                try await store.insert(legacy, deviceId: deviceId)
                let shifted = historyReading(41, ts: 0x6a26_9f00 + 43, beats: [beat])
                let next = historyReading(42, beats: [880])
                let commands = try await reopenedTransfer(at: url, notifications: [historyStart + shifted + next + historyEnd],
                                                          passive: passive)
                XCTAssertEqual(commands, passive ? [] : [22])
                let intervals = try await store.recoveryRRIntervals(deviceId: deviceId, from: 0, to: 1_800_000_000, windowSeconds: 300)
                XCTAssertEqual(intervals.map(\.rrMs), [768, 880])
                let replay = try await reopenedTransfer(at: url, notifications: [historyStart + original + next + historyEnd])
                XCTAssertEqual(replay, [22, 23])
            }
        }
    }

    func testStalledCompanionTransferIsSavedBeforeTheFirstDirectRequest() async throws {
        for manual in [false, true] {
            let store = try await WhoopStore.inMemory()
            let ble = Whoop5BLEClient(forTesting: true)
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            var commands: [UInt8] = []
            let requested = expectation(description: "Fresh direct transfer after a stalled companion transfer")
            ble.configureForTesting(family: .whoop5, clockNow: { now }) { frame in
                commands.append(frame[10])
                if frame[10] == 22 { requested.fulfill() }
            }
            let writer = HealthKitWriter(deviceId: deviceId, healthStore: TestHealthStore(allow: .height))
            let coordinator = SyncCoordinator(ble: ble, health: writer, store: store)
            ble.onHistoryEvent = nil
            let timer = ble.startPeriodicOffloadTimer()
            defer { timer.invalidate() }
            let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
            ble.handleProtocolNotification(historyStart + historyReading(41), from: uuid)
            ble.simulateHistoryMode(preserve: false)
            ble.triggerHistoricalOffload()
            XCTAssertTrue(commands.isEmpty)
            now.addTimeInterval(180)
            let live = puffinCommandFrame(cmd: 0x9e, seq: 2, payload: [0xa0, 0x26, 0x6a, 0, 0, 72, 0], type: 40)
            ble.handleProtocolNotification(live, from: uuid)
            if manual { await coordinator.syncNow() } else { timer.fire() }
            await fulfillment(of: [requested], timeout: 2)
            let rows = try await store.stepSamples(deviceId: coordinator.activeDeviceId, from: 0, to: 1_800_000_000, limit: 10)
            XCTAssertEqual(rows.map(\.counter), [41])
            XCTAssertEqual(commands, [22])
            ble.handleProtocolNotification(historyStart + historyReading(42) + historyEnd, from: uuid)
            await ble.waitForPendingHistory()
            XCTAssertEqual(commands, [22, 23])
        }
    }

    func testUnsupportedMixedRecordsPauseAutomaticRetriesWithoutTrimming() async throws {
        for version: UInt8 in [20, 21] {
            let ble = Whoop5BLEClient(forTesting: true)
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            var commands: [UInt8] = []
            var messages: [String] = []
            var events: [HistoryTransferLog.Event] = []
            ble.configureForTesting(family: .whoop5, clockNow: { now }) { commands.append($0[10]) }
            ble.simulateHistoryMode(preserve: false)
            ble.onLog = { messages.append($0) }
            ble.onHistoryEvent = { events.append($0.event) }
            ble.onHistoricalChunk = { streams, _ in
                XCTAssertEqual(streams.v18Aux.compactMap(\.recordIndex), [41, 43])
                return true
            }
            var payload = historyPayload(42, ts: 1_780_800_001, length: version == 20 ? 2125 : 1229)
            if version == 20 {
                payload[26 - 11] = 25
                payload[47 - 11] = 7
            } else {
                payload[28 - 11] = 7
            }
            let mixed = puffinCommandFrame(cmd: version == 20 ? 0x81 : 0x80, seq: version,
                                           payload: payload, type: 47, header: [1, 0])
            let parsed = parseFrame(mixed, family: .whoop5)
            XCTAssertTrue(parsed.ok)
            XCTAssertEqual(parsed.parsed[version == 20 ? "channel_b0_0" : "accel_x"]?.intArrayValue?.first, 7)
            let url = try historyDatabase()
            let unsupported = try await reopenedTransfer(at: url, notifications: [historyStart + mixed + historyEnd])
            XCTAssertEqual(unsupported, [22])
            let store = try await WhoopStore(path: url.path)
            let cursor = try await store.strapHistoryCursor(deviceId: deviceId, peripheralId: "first")
            XCTAssertEqual(cursor?.unsupportedVersion, Int(version), "Persist the pause even when no rows can be saved")
            let tail = try await reopenedTransfer(at: url, notifications: [historyStart + historyReading(43) + historyEnd])
            XCTAssertEqual(tail, [22], "A later supported record cannot clear the unsupported one")

            let frames = historyStart + historyReading(41) + mixed + historyReading(43) + historyEnd
            ble.triggerHistoricalOffload()
            ble.handleProtocolNotification(frames, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
            await ble.waitForPendingHistory()
            XCTAssertTrue(messages.contains { $0.localizedCaseInsensitiveContains("unsupported") })
            XCTAssertTrue(events.contains(.unsupported(version: Int(version))))
            for _ in 0..<2 {
                now.addTimeInterval(180)
                ble.triggerHistoricalOffload(periodic: true)
            }
            XCTAssertEqual(commands, [22])
            ble.triggerHistoricalOffload()
            XCTAssertEqual(commands, [22, 22], "An explicit retry is still available")
            ble.handleProtocolNotification(frames + historyComplete, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
            await ble.waitForPendingHistory()
            now.addTimeInterval(180)
            ble.triggerHistoricalOffload(periodic: true)
            XCTAssertEqual(commands, [22, 22])
            XCTAssertNil(ble.lastOffloadAt)
        }
    }

    func testDirectRequestCannotTrimALateTailWithoutANewStartMarker() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5) { commands.append($0[10]) }
        ble.simulateHistoryMode(preserve: false)
        let saved = expectation(description: "Kept the late record")
        ble.onHistoricalChunk = { streams, _ in
            XCTAssertEqual(streams.steps.map(\.counter), [43])
            saved.fulfill()
            return true
        }

        ble.triggerHistoricalOffload()
        ble.handleProtocolNotification(historyReading(43) + historyEnd, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
        await fulfillment(of: [saved], timeout: 2)
        XCTAssertEqual(commands, [22])
    }

    func testAnotherStartCannotHideAnEntireMissingChunk() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5) { commands.append($0[10]) }
        ble.simulateHistoryMode(preserve: false)
        let saved = expectation(description: "Saved the first available reading")
        ble.onHistoricalChunk = { streams, _ in
            XCTAssertEqual(streams.steps.map(\.counter), [42])
            saved.fulfill()
            return true
        }

        ble.triggerHistoricalOffload()
        let next = historyStart + historyReading(42) + historyEnd
        ble.handleProtocolNotification(historyStart + next, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
        await fulfillment(of: [saved], timeout: 2)
        XCTAssertEqual(commands, [22])
    }

    func testSwitchingToDirectModeCannotTrimAnOngoingCompanionDownload() async {
        let ble = Whoop5BLEClient(forTesting: true)
        let saved = expectation(description: "Companion records saved")
        let ack = expectation(description: "Only the new direct transfer was acknowledged")
        var commands: [UInt8] = []
        var stored: [Int] = []
        ble.configureForTesting(family: .whoop5) { frame in
            commands.append(frame[10])
            if frame[10] == 23 {
                XCTAssertEqual(stored, [41, 42])
                ack.fulfill()
            }
        }
        ble.onHistoricalChunk = { streams, _ in
            stored += streams.v18Aux.compactMap(\.recordIndex)
            if stored == [41] { saved.fulfill() }
            return true
        }
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        let start = puffinCommandFrame(cmd: 1, seq: 0, type: 49)
        let end = puffinCommandFrame(cmd: 2, seq: 1, payload: [UInt8](repeating: 0, count: 18), type: 49)
        ble.handleProtocolNotification(start + historyReading(41), from: uuid)
        ble.simulateHistoryMode(preserve: false)
        ble.handleProtocolNotification(end, from: uuid)
        await fulfillment(of: [saved], timeout: 2)
        XCTAssertTrue(commands.isEmpty)

        ble.handleProtocolNotification(puffinCommandFrame(cmd: 3, seq: 2, type: 49), from: uuid)
        ble.triggerHistoricalOffload()
        ble.handleProtocolNotification(start + historyReading(42) + end, from: uuid)
        await fulfillment(of: [ack], timeout: 2)
        XCTAssertEqual(commands, [22, 23])
    }

    func testJoiningCompanionHistoryMidChunkCannotDiscardOrTrimIt() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var commands: [UInt8] = []
        var saved: [Int] = []
        let processed = expectation(description: "Available readings ready for scoring")
        ble.configureForTesting(family: .whoop5) { commands.append($0[10]) }
        ble.onHistoricalChunk = { streams, _ in
            saved += streams.v18Aux.compactMap(\.recordIndex)
            return true
        }
        ble.onOffloadComplete = { chunks, _ in
            XCTAssertEqual(chunks, 0)
            processed.fulfill()
        }

        // The phone reconnected after the companion's HISTORY_START.
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        ble.handleProtocolNotification(historyReading(41), from: uuid)
        ble.simulateHistoryMode(preserve: false)
        ble.triggerHistoricalOffload()
        let end = puffinCommandFrame(cmd: 2, seq: 1, payload: [UInt8](repeating: 0, count: 18), type: 49)
        let done = puffinCommandFrame(cmd: 3, seq: 2, type: 49)
        ble.handleProtocolNotification(historyReading(42) + end + done, from: uuid)

        await fulfillment(of: [processed], timeout: 2)
        XCTAssertEqual(saved, [41, 42])
        XCTAssertTrue(commands.isEmpty)
        XCTAssertNil(ble.lastOffloadAt)
    }

    func testSilentCompanionLinkSavesPendingHistoryWithoutADisconnectCallback() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { _ in
            XCTFail("Recovery must not request or trim companion history")
        }
        let timer = ble.startPeriodicOffloadTimer()
        defer { timer.invalidate() }
        let saved = expectation(description: "Saved intact readings before restarting the silent link")
        ble.onHistoricalChunk = { streams, _ in
            XCTAssertEqual(streams.steps.map(\.counter), [41, 42])
            saved.fulfill()
            return true
        }
        ble.onOffloadComplete = { _, _ in XCTFail("Silence is not a completed download") }

        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        ble.handleProtocolNotification(historyStart + historyReading(41), from: uuid)
        now.addTimeInterval(50)
        ble.handleProtocolNotification(historyReading(42), from: uuid)
        now.addTimeInterval(75)
        ble.resumeConnectionIfNeeded()
        XCTAssertTrue(ble.isReadyForCommands, "Recent traffic must keep the transfer alive")

        now.addTimeInterval(60)
        timer.fire()
        await fulfillment(of: [saved], timeout: 2)
        XCTAssertFalse(ble.isReadyForCommands)
        XCTAssertFalse(ble.state.isActive)
        XCTAssertNil(ble.lastOffloadAt)
    }

    func testLiveHeartRateCannotHideStalledCompanionHistory() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var events: [HistoryTransferLog.Event] = []
        ble.onHistoryEvent = { events.append($0.event) }
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { _ in XCTFail("Must stay passive") }
        let saved = expectation(description: "Saved the partial history despite ongoing live heart rate")
        ble.onHistoricalChunk = { streams, _ in
            XCTAssertEqual(streams.steps.map(\.counter), [41])
            saved.fulfill()
            return true
        }
        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        ble.handleProtocolNotification(historyStart + historyReading(41), from: uuid)
        now.addTimeInterval(244)
        let live = puffinCommandFrame(cmd: 0x9e, seq: 2, payload: [0xa0, 0x26, 0x6a, 0, 0, 72, 0], type: 40)
        ble.handleProtocolNotification(Array(live.prefix(8)), from: uuid)
        ble.handleProtocolNotification(Array(live.dropFirst(8)), from: uuid)
        XCTAssertEqual(ble.liveHeartRate, 72)
        ble.resumeConnectionIfNeeded()

        await fulfillment(of: [saved], timeout: 2)
        await ble.waitForPendingHistory()
        XCTAssertEqual(events, [
            .stalledHistory(seconds: 244),
            .partialSave(frames: 1, damaged: 0, rejectedTimes: 0, sawStart: true, sawEnd: false)
        ])
        XCTAssertTrue(ble.isReadyForCommands)
        XCTAssertEqual(ble.state, .connected)
        XCTAssertNil(ble.lastOffloadAt)
    }

    func testLiveSyncWaitsForThePartialHistoryItJustRecovered() async throws {
        let store = try await WhoopStore.inMemory()
        let ble = Whoop5BLEClient(forTesting: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        ble.configureForTesting(family: .whoop5, clockNow: { now }) { _ in XCTFail("Must stay passive") }
        let writer = HealthKitWriter(deviceId: deviceId, healthStore: TestHealthStore(allow: .height))
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let coordinator = SyncCoordinator(ble: ble, health: writer, store: store, transferLog: HistoryTransferLog(directory: folder))
        let save = try XCTUnwrap(ble.onHistoricalChunk)
        let writing = expectation(description: "Recovery began")
        let overtook = expectation(description: "Live sync finished before the partial history was saved")
        overtook.isInverted = true
        var resume: CheckedContinuation<Void, Never>?
        var saved = false
        ble.onHistoricalChunk = { streams, source in
            await withCheckedContinuation {
                resume = $0
                writing.fulfill()
            }
            saved = await save(streams, source)
            return saved
        }

        ble.handleProtocolNotification(historyStart + historyReading(41), from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
        ble.recordAppState(active: false)
        now.addTimeInterval(180)
        ble.recordAppState(active: true)
        let sync = Task { @MainActor in
            await coordinator.flushLiveToHealth()
            if !saved { overtook.fulfill() }
        }
        await fulfillment(of: [writing], timeout: 2)
        await fulfillment(of: [overtook], timeout: 0.1)
        resume?.resume()
        resume = nil
        await sync.value
        let rows = try await store.stepSamples(deviceId: deviceId, from: 0, to: 1_800_000_000, limit: 10)
        XCTAssertEqual(rows.map(\.counter), [41])
        XCTAssertNil(ble.lastOffloadAt)
        let snapshot = await coordinator.transferDiagnostics()
        let reopened = try await HistoryTransferLog(directory: folder).entries()
        XCTAssertEqual(snapshot, reopened)
        XCTAssertEqual(reopened.map(\.event), [
            .appState(active: false, bufferedFrames: 1, secondsSinceFrame: 0, secondsSinceHistory: 0),
            .appState(active: true, bufferedFrames: 1, secondsSinceFrame: 180, secondsSinceHistory: 180),
            .silentLink(seconds: 180),
            .partialSave(frames: 1, damaged: 0, rejectedTimes: 0, sawStart: true, sawEnd: false)
        ])
    }

    func testTransferLogBoundsRepeatedSuccessesWithoutHidingAReconnect() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = HistoryTransferLog(directory: folder)
        let seed = (0..<256).map { HistoryTransferLog.Entry(atUnix: $0, preserveStrapHistory: true, event: .restored) }
        try EnergySetup.saveProtected(seed, named: HistoryTransferLog.filename, in: folder)
        try await log.record(.init(atUnix: 300, preserveStrapHistory: true, event: .complete(chunks: 3)))
        try await log.record(.init(atUnix: 360, preserveStrapHistory: true, event: .complete(chunks: 4)))
        try await log.record(.init(atUnix: 370, preserveStrapHistory: true, event: .disconnected(autoReconnect: true)))
        try await log.record(.init(atUnix: 380, preserveStrapHistory: true, event: .connected))
        try await log.record(.init(atUnix: 390, preserveStrapHistory: true, event: .complete(chunks: 1)))
        let reopened = try await HistoryTransferLog(directory: folder).entries()
        XCTAssertEqual(reopened.count, 256)
        XCTAssertEqual(reopened.first, seed[4])
        XCTAssertEqual(reopened.suffix(4).map(\.atUnix), [300, 370, 380, 390])
        let attributes = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(attributes.isExcludedFromBackup, true)
    }

    func testDamagedTransferLogKeepsTheFirstNewEventAfterRelaunch() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("[".utf8).write(to: folder.appending(path: HistoryTransferLog.filename))
        let log = HistoryTransferLog(directory: folder)
        try await log.record(.init(atUnix: 600, preserveStrapHistory: true, event: .restored))
        let entries = try await HistoryTransferLog(directory: folder).entries()
        XCTAssertEqual(entries.map(\.event), [.unreadableLogReset, .restored])
    }

    func testDiagnosticExportSeparatesGapEventsFromHealthDataAndPrivateLogs() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dbURL = folder.appending(path: "test.sqlite")
        let store = try await WhoopStore(path: dbURL.path)
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("Must stay passive") }
        let writer = HealthKitWriter(deviceId: deviceId, healthStore: TestHealthStore(allow: .height))
        let coordinator = SyncCoordinator(ble: ble, health: writer, store: store, transferLog: HistoryTransferLog(directory: folder))
        ble.onOffloadComplete = nil
        let gap = historyStart + historyReading(100) + historyReading(9_345) + historyEnd + historyComplete
        ble.handleProtocolNotification(gap, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
        await ble.waitForPendingHistory()
        let transfers = await coordinator.transferDiagnostics()
        let zip = try await DiagnosticExporter.exportBundle(
            store: store, dbURL: dbURL, deviceId: deviceId, computedDeviceId: coordinator.activeComputedDeviceId,
            strap: .init(name: "Private strap", family: "5", state: "Connected", firmware: nil,
                         serial: "PRIVATE-SERIAL", batteryPct: nil, lastOffloadAt: nil),
            settings: .init(preserveStrapHistory: true, deepSleepHrvOnly: false, includeSleep: false,
                            includeSpo2: false, includeBodyTemp: false, includeWorkouts: false, liveCadenceSeconds: 60),
            healthSync: .init(authState: "test", lastHRVFilterSummary: "", writtenHRVBucketCount: 0,
                              lastLiveWriteAt: nil, lastFullWriteAt: nil, lastError: nil),
            logs: ["PRIVATE-READING"], transfers: transfers
        )
        defer { try? FileManager.default.removeItem(at: zip) }
        let archive = try Archive(url: zip, accessMode: .read)
        let files = archive.filter { $0.type == .file }
        func contents(_ name: String) throws -> Data {
            let entry = try XCTUnwrap(files.first { ($0.path as NSString).lastPathComponent == name })
            var data = Data()
            _ = try archive.extract(entry) { data.append($0) }
            return data
        }
        let summary = String(decoding: try contents("summary.json"), as: UTF8.self)
        XCTAssertTrue(summary.contains("PRIVATE-SERIAL") && summary.contains("PRIVATE-READING"))
        XCTAssertTrue(files.contains { ($0.path as NSString).lastPathComponent == "RelaySync.sqlite" })
        let data = try contents("strap-history.json")
        let entries = try JSONDecoder().decode([HistoryTransferLog.Entry].self, from: data)
        XCTAssertEqual(entries, transfers)
        XCTAssertEqual(entries.last?.event, .incomplete(completeChunks: 0))
        guard case .gap(let missing, _, _) = entries.first?.event else { return XCTFail("Missing gap event") }
        XCTAssertEqual(missing, 9_244)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("PRIVATE-") || text.contains(deviceId) || text.contains("Private strap"))
    }

    func testStrapSwitchBeforeQueuedSavePreservesOriginalHistory() async throws {
        let store = try await WhoopStore.inMemory()
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("Must not trim the old strap") }
        let writer = HealthKitWriter(deviceId: deviceId, healthStore: TestHealthStore(allow: .height))
        let coordinator = SyncCoordinator(ble: ble, health: writer, store: store)
        ble.onHistoryEvent = nil
        ble.handleProtocolNotification(historyStart + historyReading(41), from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
        ble.handleLinkLoss(isReconnecting: true) { _ in XCTFail("iOS owns the reconnect") }
        ble.configureForTesting(family: .whoop4) { _ in XCTFail("Must not trim the new strap") }
        await ble.waitForPendingHistory()
        let original = try await store.stepSamples(deviceId: deviceId, from: 0, to: 1_800_000_000, limit: 10)
        let current = try await store.stepSamples(deviceId: coordinator.activeDeviceId, from: 0, to: 1_800_000_000, limit: 10)
        XCTAssertEqual(original.map(\.counter), [41])
        XCTAssertTrue(current.isEmpty)
        XCTAssertNil(ble.lastOffloadAt)
    }

    func testPassiveDisconnectBeforeHistoryEndKeepsOnlyIntactReadings() async throws {
        let store = try await WhoopStore.inMemory()
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("Must not request or trim history") }
        let saved = expectation(description: "Partial history saved before reset")
        ble.onHistoricalChunk = { [deviceId] streams, _ in
            do {
                try await store.insert(streams, deviceId: deviceId)
                saved.fulfill()
                return true
            } catch {
                XCTFail("History insert failed: \(error)")
                return false
            }
        }
        ble.onOffloadComplete = { _, _ in XCTFail("An interruption is not a completed download") }

        let start = puffinCommandFrame(cmd: 1, seq: 0, type: 49)
        var damaged = historyReading(42)
        damaged[15] ^= 1
        ble.handleProtocolNotification(
            start + historyReading(41) + damaged, from: Whoop5BLEClient.whoop5NotifyUUIDs[0]
        )
        ble.handleLinkLoss(isReconnecting: true) { _ in XCTFail("iOS is already reconnecting") }

        await fulfillment(of: [saved], timeout: 2)
        let rows = try await store.v18AuxSamples(deviceId: deviceId, from: 0, to: 1_800_000_000)
        XCTAssertEqual(rows.compactMap(\.recordIndex), [41])
        XCTAssertNil(ble.lastOffloadAt)
        XCTAssertEqual(ble.state, .connecting)
    }

    func testEndMarkerDoesNotTurnDamagedHistoryIntoACompleteDownload() async {
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("Must not trim companion history") }
        var saved: [Int] = []
        ble.onHistoricalChunk = { streams, _ in
            XCTAssertFalse(streams.isEmpty)
            saved += streams.v18Aux.compactMap(\.recordIndex)
            return true
        }
        let processed = expectation(description: "Only intact records were available")
        ble.onOffloadComplete = { chunks, _ in
            XCTAssertEqual(chunks, 0)
            XCTAssertEqual(saved, [41])
            processed.fulfill()
        }
        let start = puffinCommandFrame(cmd: 1, seq: 0, type: 49)
        let end = puffinCommandFrame(cmd: 2, seq: 1, payload: [UInt8](repeating: 0, count: 18), type: 49)
        let done = puffinCommandFrame(cmd: 3, seq: 2, type: 49)
        var damaged = historyReading(42)
        damaged[15] ^= 1
        let partial = start + historyReading(41) + damaged + end
        let empty = start + damaged + end
        ble.handleProtocolNotification(partial + empty + done, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
        await fulfillment(of: [processed], timeout: 2)
        XCTAssertNil(ble.lastOffloadAt)
    }

    func testMissingHistoryEndsKeepReceivedRecordsInOrderWithoutClaimingSuccess() async {
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("A companion transfer must not be acknowledged") }
        var saved: [Int] = []
        let processed = expectation(description: "Rescore only after all available readings are saved")
        ble.onHistoricalChunk = { streams, _ in
            await Task.yield()
            saved += streams.v18Aux.compactMap(\.recordIndex)
            return true
        }
        ble.onOffloadComplete = { chunks, _ in
            XCTAssertEqual(chunks, 1, "Only the middle chunk had an end marker")
            XCTAssertEqual(saved, [41, 42, 43])
            processed.fulfill()
        }
        let start = puffinCommandFrame(cmd: 1, seq: 0, type: 49)
        let end = puffinCommandFrame(cmd: 2, seq: 1, payload: [UInt8](repeating: 0, count: 18), type: 49)
        let done = puffinCommandFrame(cmd: 3, seq: 2, type: 49)
        let first = start + historyReading(41)
        let middle = start + historyReading(42) + end
        let last = start + historyReading(43) + done
        ble.handleProtocolNotification(first + middle + last, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
        await fulfillment(of: [processed], timeout: 2)
        XCTAssertNil(ble.lastOffloadAt)
    }

    func testDirectDownloadCannotTrimPastAnUnfinishedChunk() async {
        let ble = Whoop5BLEClient(forTesting: true)
        var commands: [UInt8] = []
        ble.configureForTesting(family: .whoop5) { commands.append($0[10]) }
        ble.simulateHistoryMode(preserve: false)
        let saved = expectation(description: "Saved the next chunk")
        var records: [Int] = []
        ble.onHistoricalChunk = { streams, _ in
            records += streams.v18Aux.compactMap(\.recordIndex)
            if records.last == 42 { saved.fulfill() }
            return true
        }
        let start = puffinCommandFrame(cmd: 1, seq: 0, type: 49)
        let end = puffinCommandFrame(cmd: 2, seq: 1, payload: [UInt8](repeating: 0, count: 18), type: 49)
        let interrupted = start + historyReading(41)
        let next = start + historyReading(42) + end
        ble.triggerHistoricalOffload()
        ble.handleProtocolNotification(interrupted + next, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
        await fulfillment(of: [saved], timeout: 2)
        XCTAssertEqual(records, [41, 42])
        XCTAssertEqual(commands, [22], "Trimming the later chunk could discard the missing records too")
    }

    func testFailedHistorySaveCannotBeHiddenByAnotherSuccessfulChunk() async {
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("Must not trim history") }
        var events: [HistoryTransferLog.Event] = []
        ble.onHistoryEvent = { events.append($0.event) }
        let processed = expectation(description: "Only successfully stored readings are processed")
        ble.onHistoricalChunk = { streams, _ in
            streams.v18Aux.first?.recordIndex != 41
        }
        ble.onOffloadComplete = { chunks, _ in
            XCTAssertEqual(chunks, 1)
            processed.fulfill()
        }
        let start = puffinCommandFrame(cmd: 1, seq: 0, type: 49)
        let end = puffinCommandFrame(cmd: 2, seq: 1, payload: [UInt8](repeating: 0, count: 18), type: 49)
        let done = puffinCommandFrame(cmd: 3, seq: 2, type: 49)
        let first = start + historyReading(41) + end
        let second = start + historyReading(42) + end
        ble.handleProtocolNotification(first + second + done, from: Whoop5BLEClient.whoop5NotifyUUIDs[0])
        await fulfillment(of: [processed], timeout: 2)
        XCTAssertEqual(events, [.saveFailed(frames: 1), .incomplete(completeChunks: 1)])
        XCTAssertNil(ble.lastOffloadAt)
    }

    func testReconnectedDownloadWaitsForInterruptedHistoryWrites() async {
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("Must not trim history") }
        let writing = expectation(description: "First write started")
        let overtook = expectation(description: "A later write overtook the interrupted transfer")
        overtook.isInverted = true
        let processed = expectation(description: "Reconnected download ready for scoring")
        var resume: CheckedContinuation<Void, Never>?
        var saved: [Int] = []
        ble.onHistoricalChunk = { streams, _ in
            if streams.v18Aux.first?.recordIndex == 41 {
                await withCheckedContinuation {
                    resume = $0
                    writing.fulfill()
                }
            } else if resume != nil {
                overtook.fulfill()
            }
            saved += streams.v18Aux.compactMap(\.recordIndex)
            return true
        }
        ble.onOffloadComplete = { chunks, _ in
            XCTAssertEqual(chunks, 1)
            XCTAssertEqual(saved, [41, 42, 43])
            processed.fulfill()
        }

        let uuid = Whoop5BLEClient.whoop5NotifyUUIDs[0]
        let start = puffinCommandFrame(cmd: 1, seq: 0, type: 49)
        let end = puffinCommandFrame(cmd: 2, seq: 1, payload: [UInt8](repeating: 0, count: 18), type: 49)
        let done = puffinCommandFrame(cmd: 3, seq: 2, type: 49)
        ble.handleProtocolNotification(start + historyReading(41) + end, from: uuid)
        await fulfillment(of: [writing], timeout: 2)
        ble.handleProtocolNotification(start + historyReading(42), from: uuid)
        ble.handleLinkLoss(isReconnecting: true) { _ in XCTFail("iOS is already reconnecting") }
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("Must not trim history") }
        ble.handleProtocolNotification(start + historyReading(43) + end + done, from: uuid)

        await fulfillment(of: [overtook], timeout: 0.1)
        XCTAssertNil(ble.lastOffloadAt)
        resume?.resume()
        resume = nil
        await fulfillment(of: [processed], timeout: 2)
        XCTAssertNotNil(ble.lastOffloadAt)
        XCTAssertEqual(ble.state, .connected)
    }

    func testDirectSyncSavesEveryActiveMinuteAcrossPagesAndPastFiftyThousandReadings() async throws {
        let store = try await WhoopStore.inMemory()
        let suite = "steps.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let day = Int(Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000)).timeIntervalSince1970)
        var counter = 10_000
        let rows = (0..<86_400).map { second -> StepSample in
            let walking = (49_140..<49_200).contains(second) || (64_800..<65_400).contains(second) || second >= 86_340
            if walking { counter += second >= 86_340 ? 2 : 1 }
            return StepSample(ts: day + second, counter: counter, activityClass: walking ? 1 : 0)
        }
        _ = try await store.insert(Streams(steps: rows), deviceId: deviceId)

        var saved: [HKQuantitySample] = []
        for _ in 0..<2 {
            _ = try await HealthKitWriter.writeStepMinutes(
                store: store, deviceId: deviceId, nowTs: day + 86_400, defaults: defaults, latestStep: { nil }
            ) { saved.append(contentsOf: $0) }
        }

        let evening = Array(stride(from: 64_800, to: 65_400, by: 60))
        XCTAssertEqual(saved.map { Int($0.startDate.timeIntervalSince1970) - day }, [49_140] + evening + [86_340])
        XCTAssertEqual(saved.map { $0.quantity.doubleValue(for: .count()) }, Array(repeating: 60, count: 11) + [120])
        XCTAssertTrue(saved.allSatisfy { $0.quantityType == HKQuantityType(.stepCount) })
        XCTAssertTrue(saved.allSatisfy { $0.endDate.timeIntervalSince($0.startDate) == 60 })
    }

    func testUpgradeResumesAfterTheLastCounterAlreadyWrittenToHealth() async throws {
        let store = try await WhoopStore.inMemory()
        let suite = "steps.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = 1_800_000_000
        _ = try await store.insert(Streams(steps: [
            StepSample(ts: start, counter: 65_500, activityClass: 1),
            StepSample(ts: start + 15, counter: 65_530, activityClass: 1),
            StepSample(ts: start + 30, counter: 3, activityClass: 2),
            StepSample(ts: start + 59, counter: 7, activityClass: 0),
            StepSample(ts: start + 60, counter: 900, activityClass: 1),
            StepSample(ts: start + 119, counter: 905, activityClass: 1),
        ]), deviceId: deviceId)
        let end = Date(timeIntervalSince1970: TimeInterval(start + 15))
        let legacy = HKQuantitySample(
            type: HKQuantityType(.stepCount), quantity: HKQuantity(unit: .count(), doubleValue: 30),
            start: end.addingTimeInterval(-60), end: end
        )
        // Build 42 could write legacy samples after an older minute-based build.
        for previousCursor in [0, start] {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(previousCursor, forKey: "wbs.stepCursor.v2.\(deviceId)")
            var saved: [HKQuantitySample] = []
            _ = try await HealthKitWriter.writeStepMinutes(
                store: store, deviceId: deviceId, nowTs: start + 120, defaults: defaults, latestStep: { legacy }
            ) { saved = $0 }
            XCTAssertEqual(saved.map { $0.quantity.doubleValue(for: .count()) }, [9, 5])
        }
    }

    func testRetryResumesAtFirstUncommittedMinuteAcrossMidnight() async throws {
        struct SaveFailed: Error {}
        let store = try await WhoopStore.inMemory()
        let suite = "steps.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = 1_800_000_000
        let rows = (0..<5_001).flatMap { minute -> [StepSample] in
            let ts = start + minute * 60
            return [
                StepSample(ts: ts, counter: 1_000 + minute),
                StepSample(ts: ts + 59, counter: 1_001 + minute),
            ]
        }
        _ = try await store.insert(Streams(steps: rows), deviceId: deviceId)

        var committed = 0
        var failedID: String?
        do {
            _ = try await HealthKitWriter.writeStepMinutes(
                store: store, deviceId: deviceId, nowTs: start + 5_001 * 60, defaults: defaults, latestStep: { nil }
            ) { samples in
                if committed > 0 {
                    failedID = samples.first?.metadata?[HKMetadataKeySyncIdentifier] as? String
                    throw SaveFailed()
                }
                committed += samples.count
            }
            XCTFail("The second save must propagate its error")
        } catch is SaveFailed {}

        var retried: [HKQuantitySample] = []
        _ = try await HealthKitWriter.writeStepMinutes(
            store: store, deviceId: deviceId, nowTs: start + 5_001 * 60, defaults: defaults, latestStep: { nil }
        ) { retried += $0 }
        XCTAssertEqual(committed + retried.count, 5_001)
        XCTAssertNotNil(failedID)
        XCTAssertEqual(retried.first?.metadata?[HKMetadataKeySyncIdentifier] as? String, failedID)
    }
}
