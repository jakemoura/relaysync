import XCTest
import WhoopProtocol
@testable import RelaySync

final class StrapDetectionAndOnboardingTests: XCTestCase {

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

    func testOnboardingPairingStatusReflectsDetectedWhoop4VsWhoop5() {
        let scanning = OnboardingFlowState.pairingStatusSummary(
            isConnected: false,
            hasConfirmedFamily: false,
            family: .whoop5,
            strapName: nil
        )
        XCTAssertTrue(scanning.badge.contains("4.0"))
        XCTAssertTrue(scanning.badge.contains("5.0"))

        let w4 = OnboardingFlowState.pairingStatusSummary(
            isConnected: true,
            hasConfirmedFamily: true,
            family: .whoop4,
            strapName: "WHOOP 4.0"
        )
        XCTAssertEqual(w4.badge, "WHOOP 4.0 detected")
        XCTAssertTrue(w4.footnote.contains("step counts"), "WHOOP 4.0 onboarding note should mention no step counter")

        let w5 = OnboardingFlowState.pairingStatusSummary(
            isConnected: true,
            hasConfirmedFamily: true,
            family: .whoop5,
            strapName: "Jakes Whoop"
        )
        XCTAssertEqual(w5.badge, "WHOOP 5.0 / MG detected")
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
}
