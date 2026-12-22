import CoreBluetooth
import XCTest
import WhoopProtocol
@testable import RelaySync

final class StrapDetectionAndOnboardingTests: XCTestCase {

    @MainActor
    func testLinkLossHandsRetryToBluetoothBeforeAppCanBeSuspended() {
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop5) { _ in XCTFail("No strap command during reconnect") }
        defer { ble.disconnect() }

        var requests: [[String: Any]] = []
        ble.handleLinkLoss(isReconnecting: false) { requests.append($0) }

        // No yield or timer: the app may not get another turn after this callback.
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?[CBConnectPeripheralOptionEnableAutoReconnect] as? Bool, true)
        XCTAssertEqual(ble.state, .connecting)
        XCTAssertFalse(ble.isReadyForCommands)
    }

    @MainActor
    func testSystemReconnectAndManualDisconnectDoNotQueueAnotherRequest() {
        let ble = Whoop5BLEClient(forTesting: true)
        ble.configureForTesting(family: .whoop4) { _ in XCTFail("No strap command during reconnect") }
        ble.handleLinkLoss(isReconnecting: true) { _ in XCTFail("iOS already owns the reconnect") }
        XCTAssertEqual(ble.state, .connecting)
        XCTAssertFalse(ble.isReadyForCommands)

        ble.disconnect()
        ble.handleLinkLoss(isReconnecting: false) { _ in XCTFail("Respect manual disconnect") }
        XCTAssertEqual(ble.state, .disconnected)
    }

    // MARK: - WHOOP 4.0 vs 5.0 / MG Auto-Detection

    func testDetectWhoop4FromAdvertisedAndDiscoveredServiceUUID() {
        let uuid4 = "61080001-8D6D-82B8-614A-1C8CB0F8DCC6" // uppercase to test normalization
        XCTAssertEqual(
            StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [uuid4], peripheralName: "Jakes Whoop"),
            .whoop4
        )
        XCTAssertEqual(
            StrapProtocolAdapter.detectFamily(discoveredServiceUUIDStrings: ["180D", uuid4, "180F"]),
            .whoop4
        )
    }

    func testDetectWhoop5FromAdvertisedAndDiscoveredServiceUUID() {
        let uuid5 = "FD4B0001-CCE1-4033-93CE-002D5875F58A"
        XCTAssertEqual(
            StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [uuid5], peripheralName: "Jakes Whoop"),
            .whoop5
        )
        XCTAssertEqual(
            StrapProtocolAdapter.detectFamily(discoveredServiceUUIDStrings: ["180D", uuid5]),
            .whoop5
        )
    }

    func testUnsupportedWhoopServicesAreNotMisclassified() {
        // Puffin 1150, Monument, Symphony are unsupported diagnostic-only services
        let unsupported = [
            WhoopGattServiceFamily.puffin1150.serviceUUIDString,
            WhoopGattServiceFamily.monument.serviceUUIDString,
            WhoopGattServiceFamily.symphony.serviceUUIDString,
        ]
        for uuid in unsupported {
            XCTAssertNil(
                StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [uuid], peripheralName: "WHOOP 5.0"),
                "Explicit unsupported service \(uuid) must not fall back to name heuristic"
            )
            XCTAssertNil(StrapProtocolAdapter.detectFamily(discoveredServiceUUIDStrings: [uuid]))
        }
    }

    func testNameFallbackWhenAdvertisementServicesEmpty() {
        XCTAssertEqual(
            StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [], peripheralName: "WHOOP 4.0"),
            .whoop4
        )
        XCTAssertEqual(
            StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [], peripheralName: "WHOOP 5.0"),
            .whoop5
        )
        XCTAssertEqual(
            StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [], peripheralName: "WHOOP MG"),
            .whoop5
        )
        // Generic custom names stay nil until GATT service discovery confirms the generation
        XCTAssertNil(
            StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [], peripheralName: "Jakes Whoop")
        )
        XCTAssertNil(
            StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [], peripheralName: "WHOOP")
        )
    }

    // MARK: - Standard BLE 0x2A37 R-R Unit Conversion (4.0 1/1024s vs 5.0 raw ms)

    func testStandardHeartRateRRUnitsDifferCorrectlyBetween4And5() {
        // 0x2A37 packet: flags=0x10 (RR present, 8-bit HR), HR=60 bpm, RR raw ticks = 1024 (0x0400 LE)
        // - Per BLE spec (WHOOP 4.0): 1024 / 1024 s = 1000 ms
        // - WHOOP 5.0 firmware quirk: raw u16 IS milliseconds = 1024 ms
        let bytes: [UInt8] = [0x10, 60, 0x00, 0x04]
        let rr4 = StrapProtocolAdapter.decodeStandardRRMilliseconds(from: bytes, family: .whoop4)
        let rr5 = StrapProtocolAdapter.decodeStandardRRMilliseconds(from: bytes, family: .whoop5)
        XCTAssertEqual(rr4, [1000], "WHOOP 4.0 must convert 1/1024s ticks (1024 -> 1000 ms)")
        XCTAssertEqual(rr5, [1024], "WHOOP 5.0 must use raw ms ticks (1024 -> 1024 ms)")
    }

    // MARK: - Protocol Framing, Historical ACKs & Haptics for Both Generations

    func testCommandFramesRoundTripForBothWhoop4AndWhoop5() {
        for family in [DeviceFamily.whoop4, DeviceFamily.whoop5] {
            let toggleHR = StrapProtocolAdapter.commandFrame(cmd: 3, seq: 1, payload: [0x01], family: family)
            XCTAssertTrue(verifyFrame(toggleHR, family: family).ok, "TOGGLE_REALTIME_HR failed verifyFrame for \(family)")
            XCTAssertEqual(Reassembler(family: family).feed(toggleHR), [toggleHR])

            let parsed = parseFrame(toggleHR, family: family)
            XCTAssertTrue(parsed.ok)
            XCTAssertEqual(parsed.cmdName?.hasPrefix("TOGGLE_REALTIME_HR"), true)
        }
    }

    func testHistoricalAckFramesValidForBothWhoop4AndWhoop5() {
        let endData: [UInt8] = [0x41, 0xB6, 0x01, 0x00, 0x10, 0x00, 0x00, 0x00]

        // WHOOP 5.0: endData at frame[21..<29]
        var fakeEnd5 = [UInt8](repeating: 0x00, count: 33)
        fakeEnd5.replaceSubrange(21..<29, with: endData)
        let ack5 = StrapProtocolAdapter.historicalAckFrame(historyEndFrame: fakeEnd5, seq: 0, family: .whoop5)
        XCTAssertNotNil(ack5)
        XCTAssertEqual(
            ack5?.map { String(format: "%02x", $0) }.joined(),
            "aa0110000001e0d12300170141b6010010000000667da4fb",
            "WHOOP 5.0 historical ACK must match hardware-proven golden bytes"
        )
        XCTAssertTrue(verifyFrame(ack5!, family: .whoop5).ok)

        // WHOOP 4.0: endData at frame[17..<25]
        var fakeEnd4 = [UInt8](repeating: 0x00, count: 29)
        fakeEnd4.replaceSubrange(17..<25, with: endData)
        let ack4 = StrapProtocolAdapter.historicalAckFrame(historyEndFrame: fakeEnd4, seq: 2, family: .whoop4)
        XCTAssertNotNil(ack4)
        XCTAssertTrue(verifyFrame(ack4!, family: .whoop4).ok)
        let parsed4 = parseFrame(ack4!, family: .whoop4)
        XCTAssertTrue(parsed4.ok)
        XCTAssertEqual(parsed4.cmdName?.hasPrefix("HISTORICAL_DATA_RESULT"), true)
    }

    func testHapticAndAlarmFramesValidForBothWhoop4AndWhoop5() {
        let epochMs: Int64 = 1_700_000_000_000
        for family in [DeviceFamily.whoop4, DeviceFamily.whoop5] {
            let buzz = StrapProtocolAdapter.buzzFrame(loops: 2, seq: 1, family: family)
            let arm = StrapProtocolAdapter.armAlarmFrame(wakeEpochMs: epochMs, alarmId: 1, seq: 2, family: family)
            let run = StrapProtocolAdapter.runAlarmFrame(alarmId: 1, seq: 3, family: family)
            let disable = StrapProtocolAdapter.disableAlarmFrame(seq: 4, family: family)
            let stop = StrapProtocolAdapter.stopHapticsFrame(seq: 5, family: family)

            for frame in [buzz, arm, run, disable, stop] {
                XCTAssertTrue(verifyFrame(frame, family: family).ok, "Haptic/alarm frame failed verifyFrame for \(family)")
                XCTAssertEqual(Reassembler(family: family).feed(frame), [frame])
            }
        }
    }

    func testStoreIsolationAndCapabilitiesBetweenWhoop4AndWhoop5() {
        XCTAssertEqual(StrapProtocolAdapter.storeDeviceId(for: .whoop5), "whoop-5")
        XCTAssertEqual(StrapProtocolAdapter.computedDeviceId(for: .whoop5), "whoop-5-noop")
        XCTAssertEqual(StrapProtocolAdapter.standardHRSourceChannel(for: .whoop5), .whoop5Standard)
        XCTAssertTrue(StrapProtocolAdapter.supportsSteps(for: .whoop5))
        XCTAssertEqual(StrapProtocolAdapter.notifyCharacteristicUUIDStrings(for: .whoop5).count, 4)

        XCTAssertEqual(StrapProtocolAdapter.storeDeviceId(for: .whoop4), "whoop-4")
        XCTAssertEqual(StrapProtocolAdapter.computedDeviceId(for: .whoop4), "whoop-4-noop")
        XCTAssertEqual(StrapProtocolAdapter.standardHRSourceChannel(for: .whoop4), .whoop4Standard)
        XCTAssertFalse(StrapProtocolAdapter.supportsSteps(for: .whoop4))
        XCTAssertEqual(StrapProtocolAdapter.notifyCharacteristicUUIDStrings(for: .whoop4).count, 3)
    }

    // MARK: - Onboarding Flow State & Generation Copy

    func testFreshInstallShowsCalorieReviewOnceEvenIfWalkthroughIsInterrupted() throws {
        let suite = "setup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let setup = try XCTUnwrap(LaunchSetup.pending(in: defaults, build: "60"))
        XCTAssertEqual(setup, .walkthrough(showCalorieReview: true))
        XCTAssertEqual(LaunchSetup.pending(in: defaults, build: "60"), setup)
        XCTAssertEqual(setup.reviewPresented(in: defaults, build: "60"), .walkthrough(showCalorieReview: false))

        let relaunched = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(LaunchSetup.pending(in: relaunched, build: "60"), .walkthrough(showCalorieReview: false))
        LaunchSetup.completeWalkthrough(in: relaunched)
        XCTAssertNil(LaunchSetup.pending(in: relaunched, build: "60"))
        XCTAssertEqual(LaunchSetup.pending(in: relaunched, build: "61"), .calorieReview)
    }

    func testUpgradeReoffersCalorieReviewOnceWithoutResettingSetup() throws {
        let suite = "setup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "wbs.hasCompletedOnboarding.v1")
        defaults.set(true, forKey: "wbs.hasSeenCalorieSetup.v1")
        defaults.set(DeviceFamily.whoop4.rawValue, forKey: "wbs.lastDetectedFamily")
        defaults.set(300, forKey: "wbs.liveCadence")
        defaults.set(true, forKey: "wbs.includeWorkouts")

        let setup = try XCTUnwrap(LaunchSetup.pending(in: defaults))
        XCTAssertEqual(setup, .calorieReview)
        XCTAssertEqual(LaunchSetup.pending(in: defaults), setup, "Checking at launch must not consume the review")
        XCTAssertNil(setup.reviewPresented(in: defaults))

        let relaunched = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertNil(LaunchSetup.pending(in: relaunched))
        XCTAssertTrue(relaunched.bool(forKey: "wbs.hasCompletedOnboarding.v1"))
        XCTAssertEqual(relaunched.string(forKey: "wbs.lastDetectedFamily"), DeviceFamily.whoop4.rawValue)
        XCTAssertEqual(relaunched.integer(forKey: "wbs.liveCadence"), 300)
        XCTAssertTrue(relaunched.bool(forKey: "wbs.includeWorkouts"))
    }

    func testSkippingWalkthroughDoesNotConsumeAnUnseenInvitation() throws {
        let suite = "setup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        LaunchSetup.completeWalkthrough(in: defaults)
        let review = try XCTUnwrap(LaunchSetup.pending(in: defaults, build: "58"))
        XCTAssertEqual(review, .calorieReview)
        XCTAssertNil(review.reviewPresented(in: defaults, build: "58"))
        XCTAssertNil(LaunchSetup.pending(in: defaults, build: "58"))
        XCTAssertEqual(LaunchSetup.pending(in: defaults, build: "60"), .calorieReview)
    }

    func testOnboardingFlowStepNavigationCompletionAndSkip() {
        var flow = OnboardingFlowState()
        XCTAssertEqual(flow.step, 0)
        XCTAssertFalse(flow.canGoBack)
        XCTAssertFalse(flow.isLastStep)
        XCTAssertEqual(flow.primaryButtonTitle, "Continue")

        // Step 0 -> 1 -> 2 -> 3
        flow.advance(healthAuthorized: false)
        XCTAssertEqual(flow.step, 1)
        XCTAssertTrue(flow.canGoBack)

        flow.goBack()
        XCTAssertEqual(flow.step, 0)

        flow.advance(healthAuthorized: true)
        flow.advance(healthAuthorized: true)
        flow.advance(healthAuthorized: true)
        XCTAssertEqual(flow.step, 3)
        XCTAssertTrue(flow.isLastStep)
        XCTAssertEqual(flow.primaryButtonTitle, "Start Syncing")
        XCTAssertFalse(flow.completed)

        // Finish on final step triggers initial sync when HealthKit is authorized
        flow.advance(healthAuthorized: true)
        XCTAssertTrue(flow.completed)
        XCTAssertTrue(flow.shouldTriggerInitialSync)

        // Skip marks completed without triggering sync
        var skipped = OnboardingFlowState()
        skipped.skip()
        XCTAssertTrue(skipped.completed)
        XCTAssertFalse(skipped.shouldTriggerInitialSync)
    }

    func testPairingExplainsCapabilitiesOnlyAfterConfirmingTheModel() {
        let scanning = OnboardingFlowState.pairingStatusSummary(
            isConnected: false,
            hasConfirmedFamily: false,
            family: .whoop5
        )
        XCTAssertTrue(scanning.badge.contains("4.0"))
        XCTAssertTrue(scanning.badge.contains("5.0"))

        let pending = OnboardingFlowState.pairingStatusSummary(
            isConnected: true,
            hasConfirmedFamily: false,
            family: .whoop5
        )
        XCTAssertEqual(pending.badge, "Strap connected")

        let w4 = OnboardingFlowState.pairingStatusSummary(
            isConnected: true,
            hasConfirmedFamily: true,
            family: .whoop4
        )
        XCTAssertEqual(w4.badge, "4.0 strap detected")
        XCTAssertTrue(w4.footnote.contains("step counts"), "WHOOP 4.0 onboarding note should mention no step counter")

        let w5 = OnboardingFlowState.pairingStatusSummary(
            isConnected: true,
            hasConfirmedFamily: true,
            family: .whoop5
        )
        XCTAssertEqual(w5.badge, "5.0 / MG strap detected")
        XCTAssertTrue(w5.footnote.contains("steps"))
    }

    func testServiceUUIDOverridesMismatchedPeripheralName() {
        let uuid4 = DeviceFamily.whoop4.serviceUUIDString
        let uuid5 = DeviceFamily.whoop5.serviceUUIDString
        XCTAssertEqual(
            StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [uuid4], peripheralName: "WHOOP 5.0"),
            .whoop4,
            "Authoritative 6108 GATT service must override peripheral name"
        )
        XCTAssertEqual(
            StrapProtocolAdapter.detectFamily(advertisedServiceUUIDStrings: [uuid5], peripheralName: "WHOOP 4.0"),
            .whoop5,
            "Authoritative fd4b GATT service must override peripheral name"
        )
    }

    func testRealCapturedWhoop4HistoryEndFrameProducesValidAck() {
        // Real captured 25-byte WHOOP 4.0 HISTORY_END frame (trim cursor 0x3039, ack block 39300000c3401bdb)
        let hex = "aa15001631000200f1536500000000000039300000c3401bdb"
        let bytes = stride(from: 0, to: hex.count, by: 2).compactMap { i -> UInt8? in
            let start = hex.index(hex.startIndex, offsetBy: i)
            let end = hex.index(start, offsetBy: 2)
            return UInt8(hex[start..<end], radix: 16)
        }
        let parsed = parseFrame(bytes, family: .whoop4)
        XCTAssertTrue(parsed.ok)
        if case .end(_, let trim) = classifyHistoricalMeta(parsed) {
            XCTAssertEqual(trim, 0x3039)
        } else {
            XCTFail("Expected HISTORY_END metadata classification for real captured WHOOP 4.0 frame")
        }

        let ack = StrapProtocolAdapter.historicalAckFrame(historyEndFrame: bytes, seq: 2, family: .whoop4)
        XCTAssertNotNil(ack)
        XCTAssertTrue(verifyFrame(ack!, family: .whoop4).ok)
        // Payload starts at byte 7 on WHOOP 4.0 (4-byte header + type + seq + cmd): [0x01] + endData(8 bytes)
        let echoedEndData = Array(ack![8..<16])
        XCTAssertEqual(echoedEndData.map { String(format: "%02x", $0) }.joined(), "39300000c3401bdb")
    }

    func testOnboardingCompletionWithoutHealthAuthDoesNotTriggerSync() {
        var flow = OnboardingFlowState()
        flow.advance(healthAuthorized: false)
        flow.advance(healthAuthorized: false)
        flow.advance(healthAuthorized: false)
        XCTAssertTrue(flow.isLastStep)
        flow.advance(healthAuthorized: false)
        XCTAssertTrue(flow.completed)
        XCTAssertFalse(flow.shouldTriggerInitialSync)
    }

    // MARK: - WHOOP 4.0 Haptic Buzz & Alarm Wire Payloads

    func testWhoop4BuzzFrameUsesFiveBytePatternTwoAndClampsLoopsWithoutChangingWhoop5() {
        // WHOOP 4.0 RUN_HAPTICS_PATTERN (cmd 79) requires 5 payload bytes:
        // [patternId=0x02, numLoops, 0x00, 0x00, 0x00].
        // A 1-byte payload caused firmware to read CRC32 bytes as numLoops and buzz ~5 minutes straight.
        let buzz2 = StrapProtocolAdapter.buzzFrame(loops: 2, seq: 7, family: .whoop4)
        XCTAssertTrue(verifyFrame(buzz2, family: .whoop4).ok)
        XCTAssertEqual(buzz2.count, 16, "4-byte header + 3-byte cmd header + 5-byte payload + 4-byte CRC32 = 16 bytes")
        XCTAssertEqual(Array(buzz2[4..<12]), [35, 7, 79, 0x02, 0x02, 0x00, 0x00, 0x00])

        let buzzLow = StrapProtocolAdapter.buzzFrame(loops: 0, seq: 8, family: .whoop4)
        XCTAssertEqual(Array(buzzLow[7..<12]), [0x02, 0x01, 0x00, 0x00, 0x00], "Loops < 1 must clamp to 1")

        let buzzHigh = StrapProtocolAdapter.buzzFrame(loops: 99, seq: 9, family: .whoop4)
        XCTAssertEqual(Array(buzzHigh[7..<12]), [0x02, 0x08, 0x00, 0x00, 0x00], "Loops > 8 must clamp to 8")

        // Non-regression: WHOOP 5.0 / MG buzz frame must remain byte-for-byte identical.
        let buzz5 = StrapProtocolAdapter.buzzFrame(loops: 2, seq: 7, family: .whoop5)
        let expected5 = StrapProtocolAdapter.commandFrame(
            cmd: 19,
            seq: 7,
            payload: MaverickHaptics.notificationBuzz(loops: 2),
            family: .whoop5
        )
        XCTAssertEqual(buzz5, expected5)
    }

    func testWhoop4AlarmFramesMatchHardwareCapturesWithoutChangingWhoop5() {
        let epochMs: Int64 = 1_700_000_000_000 // 1_700_000_000 = 0x6553F100 -> LE [0x00, 0xF1, 0x53, 0x65]

        // WHOOP 4.0 SET_ALARM_TIME (cmd 66) must be 9 bytes:
        // [0x01] + u32 LE seconds + [0x00, 0x00] subseconds + [0x00, 0x00] haptic-mode field.
        // Shorter 5-byte/7-byte forms are ACKed by WHOOP 4.0 firmware without ever buzzing at wake time.
        let arm4 = StrapProtocolAdapter.armAlarmFrame(wakeEpochMs: epochMs, alarmId: 1, seq: 11, family: .whoop4)
        XCTAssertTrue(verifyFrame(arm4, family: .whoop4).ok)
        XCTAssertEqual(arm4.count, 20, "4-byte header + 3-byte cmd header + 9-byte payload + 4-byte CRC32 = 20 bytes")
        XCTAssertEqual(
            Array(arm4[4..<16]),
            [35, 11, 66, 0x01, 0x00, 0xF1, 0x53, 0x65, 0x00, 0x00, 0x00, 0x00]
        )

        // WHOOP 4.0 DISABLE_ALARM (cmd 69) and RUN_ALARM (cmd 68) take Rev1 form byte [0x01], not [0x00].
        let disable4 = StrapProtocolAdapter.disableAlarmFrame(seq: 12, family: .whoop4)
        XCTAssertTrue(verifyFrame(disable4, family: .whoop4).ok)
        XCTAssertEqual(Array(disable4[4..<8]), [35, 12, 69, 0x01])

        let run4 = StrapProtocolAdapter.runAlarmFrame(alarmId: 1, seq: 13, family: .whoop4)
        XCTAssertTrue(verifyFrame(run4, family: .whoop4).ok)
        XCTAssertEqual(Array(run4[4..<8]), [35, 13, 68, 0x01])

        // STOP_HAPTICS (cmd 122) stays [0x00].
        let stop4 = StrapProtocolAdapter.stopHapticsFrame(seq: 14, family: .whoop4)
        XCTAssertTrue(verifyFrame(stop4, family: .whoop4).ok)
        XCTAssertEqual(Array(stop4[4..<8]), [35, 14, 122, 0x00])

        // Non-regression: WHOOP 5.0 / MG alarm frames remain 100% untouched.
        XCTAssertEqual(
            StrapProtocolAdapter.armAlarmFrame(wakeEpochMs: epochMs, alarmId: 1, seq: 11, family: .whoop5),
            StrapProtocolAdapter.commandFrame(
                cmd: 66,
                seq: 11,
                payload: AlarmPayload.setAlarmRev4(wakeEpochMs: epochMs, alarmId: 1),
                family: .whoop5
            )
        )
        XCTAssertEqual(
            StrapProtocolAdapter.disableAlarmFrame(seq: 12, family: .whoop5),
            StrapProtocolAdapter.commandFrame(cmd: 69, seq: 12, payload: AlarmPayload.disableRev2(), family: .whoop5)
        )
        XCTAssertEqual(
            StrapProtocolAdapter.runAlarmFrame(alarmId: 1, seq: 13, family: .whoop5),
            StrapProtocolAdapter.commandFrame(cmd: 68, seq: 13, payload: AlarmPayload.runAlarmRev2(alarmId: 1), family: .whoop5)
        )
    }

    @MainActor
    func testWhoop4ArmAlarmSyncsBothClockFormsClearsSlotAndLeavesWhoop5Untouched() async {
        let nowSec: UInt32 = 1_700_000_000 // 0x6553F100 -> LE [0x00, 0xF1, 0x53, 0x65]
        let wakeDate = Date(timeIntervalSince1970: 1_700_028_800) // +8h -> 0x65546180 -> LE [0x80, 0x61, 0x54, 0x65]

        // 1. Both WHOOP 4.0 SET_CLOCK forms (8-byte standard + 9-byte fw 41.17.x legacy)
        let clockFrames = StrapProtocolAdapter.whoop4SetClockFrames(nowEpochSec: nowSec, seqStart: 20)
        XCTAssertEqual(clockFrames.count, 2)
        if clockFrames.count == 2 {
            XCTAssertTrue(verifyFrame(clockFrames[0], family: .whoop4).ok)
            XCTAssertTrue(verifyFrame(clockFrames[1], family: .whoop4).ok)
            XCTAssertEqual(
                Array(clockFrames[0][4..<15]),
                [35, 20, 10, 0x00, 0xF1, 0x53, 0x65, 0x00, 0x00, 0x00, 0x00]
            )
            XCTAssertEqual(
                Array(clockFrames[1][4..<16]),
                [35, 21, 10, 0x00, 0xF1, 0x53, 0x65, 0x00, 0x00, 0x00, 0x00, 0x00]
            )
        }

        // 2. Real Whoop5BLEClient on .whoop4 paces: SET_CLOCK(8B) -> SET_CLOCK(9B) -> DISABLE_ALARM -> SET_ALARM_TIME -> GET_ALARM_TIME
        let ble4 = Whoop5BLEClient(forTesting: true)
        var sent4: [[UInt8]] = []
        ble4.configureForTesting(
            family: .whoop4,
            stepDelayNs: 2_000_000,
            clockNow: { Date(timeIntervalSince1970: TimeInterval(nowSec)) },
            writeFrame: { sent4.append($0) }
        )

        XCTAssertTrue(ble4.armStrapAlarm(wakeDate: wakeDate, alarmId: 1))
        try? await Task.sleep(nanoseconds: 40_000_000)

        XCTAssertEqual(sent4.count, 5, "WHOOP 4.0 arm must emit 8B clock, 9B clock, disable slot, 9B setAlarm, and getAlarm readback")
        if sent4.count == 5 {
            XCTAssertEqual(sent4[0][6], 10, "Step 1: SET_CLOCK (8-byte)")
            XCTAssertEqual(sent4[0].count, 19)
            XCTAssertEqual(sent4[1][6], 10, "Step 2: SET_CLOCK (9-byte legacy)")
            XCTAssertEqual(sent4[1].count, 20)
            XCTAssertEqual(Array(sent4[2][6..<8]), [69, 0x01], "Step 3: DISABLE_ALARM [0x01] clears stale slot")
            XCTAssertEqual(
                Array(sent4[3][6..<16]),
                [66, 0x01, 0x80, 0x61, 0x54, 0x65, 0x00, 0x00, 0x00, 0x00],
                "Step 4: 9-byte SET_ALARM_TIME"
            )
            XCTAssertEqual(Array(sent4[4][6..<8]), [67, 0x01], "Step 5: GET_ALARM_TIME [0x01] readback")
        }

        // 3. Disarming immediately cancels an in-flight WHOOP 4.0 arm task so SET_ALARM_TIME never lands after DISABLE_ALARM
        sent4.removeAll()
        ble4.configureForTesting(
            family: .whoop4,
            stepDelayNs: 30_000_000,
            clockNow: { Date(timeIntervalSince1970: TimeInterval(nowSec)) },
            writeFrame: { sent4.append($0) }
        )
        XCTAssertTrue(ble4.armStrapAlarm(wakeDate: wakeDate, alarmId: 1))
        XCTAssertTrue(ble4.disableStrapAlarm())
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(sent4.last?[6], 69, "Final command on wire after immediate disarm must be DISABLE_ALARM (69), never SET_ALARM_TIME (66)")
        XCTAssertFalse(sent4.contains(where: { $0.count > 6 && $0[6] == 66 }))

        // 4. Non-regression: WHOOP 5.0 / MG sends ONLY the single rev4 SET_ALARM_TIME synchronously
        let ble5 = Whoop5BLEClient(forTesting: true)
        var sent5: [[UInt8]] = []
        ble5.configureForTesting(
            family: .whoop5,
            stepDelayNs: 2_000_000,
            clockNow: { Date(timeIntervalSince1970: TimeInterval(nowSec)) },
            writeFrame: { sent5.append($0) }
        )
        XCTAssertTrue(ble5.armStrapAlarm(wakeDate: wakeDate, alarmId: 1))
        XCTAssertEqual(sent5.count, 1, "WHOOP 5.0 / MG must send ONLY the single rev4 SET_ALARM_TIME frame")
        if let onlyFrame = sent5.first {
            XCTAssertTrue(verifyFrame(onlyFrame, family: .whoop5).ok)
            XCTAssertEqual(onlyFrame[10], 66)
        }
    }
}
