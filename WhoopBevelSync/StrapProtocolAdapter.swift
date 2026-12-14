import Foundation
import WhoopProtocol

/// Pure, CoreBluetooth-free protocol adapter & onboarding state engine supporting BOTH
/// **WHOOP 4.0** (`61080001`, CRC8, standard BLE 1/1024s R-R) and **WHOOP 5.0 / MG**
/// (`fd4b0001`, CRC16-Modbus "puffin", raw ms R-R).
///
/// Extracted so every generation-detection path, R-R unit conversion, command/ACK frame,
/// haptic payload, and onboarding state transition is verified deterministically by
/// `RelaySyncTests` before any build is shipped.
enum StrapProtocolAdapter {

    // MARK: - Hardware Generation Auto-Detection

    /// All connectable WHOOP primary GATT service UUID strings (5.0 / MG + 4.0).
    static let connectableServiceUUIDStrings: [String] = [
        DeviceFamily.whoop5.serviceUUIDString,
        DeviceFamily.whoop4.serviceUUIDString,
    ]

    /// Detects strap generation from advertised GATT service UUIDs (preferred) or peripheral name
    /// fallback when CoreBluetooth omits advertisement services on cached reconnects.
    /// Never misclassifies unsupported service families (1150, 8a58, 5983) as 4.0 or 5.0.
    static func detectFamily(
        advertisedServiceUUIDStrings: [String],
        peripheralName: String? = nil
    ) -> DeviceFamily? {
        if let fromServices = detectFamily(discoveredServiceUUIDStrings: advertisedServiceUUIDStrings) {
            return fromServices
        }
        // If explicit service UUIDs were advertised and none matched a connectable family
        // (e.g., an unsupported family like 1150/monument/symphony), do NOT guess from the name.
        if !advertisedServiceUUIDStrings.isEmpty {
            return nil
        }
        return detectFamilyFromName(peripheralName)
    }

    /// Authoritative detection from discovered GATT `CBService` UUID strings.
    static func detectFamily(discoveredServiceUUIDStrings: [String]) -> DeviceFamily? {
        let normalized = Set(discoveredServiceUUIDStrings.map { $0.lowercased() })
        if normalized.contains(DeviceFamily.whoop5.serviceUUIDString.lowercased()) {
            return .whoop5
        }
        if normalized.contains(DeviceFamily.whoop4.serviceUUIDString.lowercased()) {
            return .whoop4
        }
        return nil
    }

    /// Conservative name heuristic used ONLY when no service UUIDs are present yet.
    /// Returns `nil` for generic names like `"Jakes Whoop"` or `"WHOOP"` so `didDiscoverServices`
    /// resolves the true generation authoritatively.
    static func detectFamilyFromName(_ name: String?) -> DeviceFamily? {
        guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else { return nil }
        if raw.contains("4.0") || raw.contains("whoop 4") || raw.contains("whoop4") {
            return .whoop4
        }
        if raw.contains("5.0") || raw.contains("whoop 5") || raw.contains("whoop5")
            || raw.hasSuffix(" mg") || raw.contains("whoop mg") {
            return .whoop5
        }
        return nil
    }

    // MARK: - Family Capabilities & Storage Identity

    static func displayName(for family: DeviceFamily) -> String {
        switch family {
        case .whoop4: return "WHOOP 4.0"
        case .whoop5: return "WHOOP 5.0 / MG"
        }
    }

    static func shortModelLabel(for family: DeviceFamily) -> String {
        switch family {
        case .whoop4: return "WHOOP 4.0"
        case .whoop5: return "WHOOP 5.0"
        }
    }

    /// Raw SQLite deviceId (keeps existing WHOOP 5.0 `"whoop-5"` store & cursors 100% intact
    /// while isolating WHOOP 4.0 under `"whoop-4"` so WhoopStore read policies never mix).
    static func storeDeviceId(for family: DeviceFamily) -> String {
        switch family {
        case .whoop4: return "whoop-4"
        case .whoop5: return "whoop-5"
        }
    }

    static func computedDeviceId(for family: DeviceFamily) -> String {
        switch family {
        case .whoop4: return "whoop-4-noop"
        case .whoop5: return "whoop-5-noop"
        }
    }

    static func standardHRSourceChannel(for family: DeviceFamily) -> RRSourceChannel {
        switch family {
        case .whoop4: return .whoop4Standard
        case .whoop5: return .whoop5Standard
        }
    }

    /// WHOOP 5.0 / MG emits an on-strap step counter (`@57`); WHOOP 4.0 does not.
    static func supportsSteps(for family: DeviceFamily) -> Bool {
        switch family {
        case .whoop4: return false
        case .whoop5: return true
        }
    }

    /// Notify characteristic UUID strings (all non-command GATT characteristics for this family).
    static func notifyCharacteristicUUIDStrings(for family: DeviceFamily) -> [String] {
        let cmd = family.commandCharacteristicUUIDString.lowercased()
        return family.characteristicUUIDStrings.filter { $0.lowercased() != cmd }
    }

    // MARK: - Standard BLE 0x2A37 R-R Unit Decoding

    /// Decodes physiologically valid R-R intervals (ms, 300...2000) from a standard BLE `0x2A37`
    /// Heart Rate Measurement packet:
    /// - **WHOOP 4.0:** standard BLE spec `1/1024 s` units (`StandardHeartRate.parse().rr`).
    /// - **WHOOP 5.0 / MG:** raw millisecond ticks (`StandardHeartRate.parse().rrRawTicks`).
    static func decodeStandardRRMilliseconds(from bytes: [UInt8], family: DeviceFamily) -> [Int] {
        guard let parsed = StandardHeartRate.parse(bytes) else { return [] }
        return decodeStandardRRMilliseconds(rrConvertedMs: parsed.rr, rrRawTicks: parsed.rrRawTicks, family: family)
    }

    static func decodeStandardRRMilliseconds(
        rrConvertedMs: [Int],
        rrRawTicks: [Int],
        family: DeviceFamily
    ) -> [Int] {
        let raw: [Int]
        switch family {
        case .whoop4:
            raw = rrConvertedMs
        case .whoop5:
            raw = rrRawTicks
        }
        return raw.filter { (300...2000).contains($0) }
    }

    // MARK: - Family-Aware Command & Historical ACK Framing

    /// Encodes a WHOOP command frame using CRC8 (WHOOP 4.0) or CRC16-Modbus puffin (WHOOP 5.0 / MG).
    static func commandFrame(
        cmd: UInt8,
        seq: UInt8,
        payload: [UInt8],
        family: DeviceFamily
    ) -> [UInt8] {
        switch family {
        case .whoop4:
            return frameFromPayload(payload, type: 35, seq: seq, cmd: cmd)
        case .whoop5:
            return puffinCommandFrame(cmd: cmd, seq: seq, payload: payload)
        }
    }

    /// Extracts the 8-byte trim cursor block from a `HISTORY_END` metadata frame and builds
    /// the family-appropriate `HISTORICAL_DATA_RESULT` (cmd 23) ACK frame.
    /// - WHOOP 4.0: 4-byte header → `endData` lives at `frame[17..<25]`
    /// - WHOOP 5.0 / MG: 8-byte puffin header → `endData` lives at `frame[21..<29]`
    static func historicalAckFrame(
        historyEndFrame: [UInt8],
        seq: UInt8,
        family: DeviceFamily
    ) -> [UInt8]? {
        switch family {
        case .whoop4:
            guard historyEndFrame.count >= 25 else { return nil }
            let endData = Array(historyEndFrame[17..<25])
            return frameFromPayload([0x01] + endData, type: 35, seq: seq, cmd: 23)
        case .whoop5:
            guard historyEndFrame.count >= 29 else { return nil }
            let endData = Array(historyEndFrame[21..<29])
            return whoop5HistoricalAckFrame(endData: endData, seq: seq)
        }
    }

    // MARK: - Family-Aware Haptics & Strap RTC Alarms

    static func buzzFrame(loops: Int, seq: UInt8, family: DeviceFamily) -> [UInt8] {
        let clamped = min(max(loops, 1), 8)
        switch family {
        case .whoop4:
            // RUN_HAPTICS_PATTERN (cmd 79): 5-byte payload [patternId=0x02, numLoops, 0x00, 0x00, 0x00].
            return commandFrame(
                cmd: 79,
                seq: seq,
                payload: [0x02, UInt8(clamped), 0x00, 0x00, 0x00],
                family: .whoop4
            )
        case .whoop5:
            return commandFrame(cmd: 19, seq: seq, payload: MaverickHaptics.notificationBuzz(loops: clamped), family: .whoop5)
        }
    }

    static func armAlarmFrame(
        wakeEpochMs: Int64,
        alarmId: UInt8 = 1,
        seq: UInt8,
        family: DeviceFamily
    ) -> [UInt8] {
        switch family {
        case .whoop4:
            let seconds = UInt32(clamping: max(0, wakeEpochMs / 1000))
            // Rev1 SET_ALARM_TIME (cmd 66): 9 bytes [0x01, u32 LE seconds, u16 subseconds=0, u16 hapticMode=0].
            let payload: [UInt8] = [
                0x01,
                UInt8(seconds & 0xFF),
                UInt8((seconds >> 8) & 0xFF),
                UInt8((seconds >> 16) & 0xFF),
                UInt8((seconds >> 24) & 0xFF),
                0x00, 0x00,
                0x00, 0x00,
            ]
            return commandFrame(cmd: 66, seq: seq, payload: payload, family: .whoop4)
        case .whoop5:
            return commandFrame(
                cmd: 66,
                seq: seq,
                payload: AlarmPayload.setAlarmRev4(wakeEpochMs: wakeEpochMs, alarmId: alarmId),
                family: .whoop5
            )
        }
    }

    static func runAlarmFrame(alarmId: UInt8 = 1, seq: UInt8, family: DeviceFamily) -> [UInt8] {
        switch family {
        case .whoop4:
            return commandFrame(cmd: 68, seq: seq, payload: [0x01], family: .whoop4)
        case .whoop5:
            return commandFrame(cmd: 68, seq: seq, payload: AlarmPayload.runAlarmRev2(alarmId: alarmId), family: .whoop5)
        }
    }

    static func disableAlarmFrame(seq: UInt8, family: DeviceFamily) -> [UInt8] {
        switch family {
        case .whoop4:
            return commandFrame(cmd: 69, seq: seq, payload: [0x01], family: .whoop4)
        case .whoop5:
            return commandFrame(cmd: 69, seq: seq, payload: AlarmPayload.disableRev2(), family: .whoop5)
        }
    }

    static func stopHapticsFrame(seq: UInt8, family: DeviceFamily) -> [UInt8] {
        commandFrame(cmd: 122, seq: seq, payload: [0x00], family: family)
    }

    static func getAlarmTimeFrame(seq: UInt8, family: DeviceFamily) -> [UInt8] {
        switch family {
        case .whoop4:
            return commandFrame(cmd: 67, seq: seq, payload: [0x01], family: .whoop4)
        case .whoop5:
            return commandFrame(cmd: 67, seq: seq, payload: [0x00], family: .whoop5)
        }
    }

    /// Builds both WHOOP 4.0 SET_CLOCK (cmd 10) forms for the given UTC epoch second:
    /// 1) 8-byte `[u32 LE seconds, u32 subseconds=0]` used on standard 4.0 firmware, and
    /// 2) 9-byte `[u32 LE seconds, 5 zero bytes]` required on 4.0 firmware 41.17.x.
    static func whoop4SetClockFrames(nowEpochSec: UInt32, seqStart: UInt8) -> [[UInt8]] {
        let s0 = UInt8(nowEpochSec & 0xFF)
        let s1 = UInt8((nowEpochSec >> 8) & 0xFF)
        let s2 = UInt8((nowEpochSec >> 16) & 0xFF)
        let s3 = UInt8((nowEpochSec >> 24) & 0xFF)
        let seq0 = seqStart == 0 ? 1 : seqStart
        var seq1 = seq0 &+ 1
        if seq1 == 0 { seq1 = 1 }
        return [
            commandFrame(cmd: 10, seq: seq0, payload: [s0, s1, s2, s3, 0, 0, 0, 0], family: .whoop4),
            commandFrame(cmd: 10, seq: seq1, payload: [s0, s1, s2, s3, 0, 0, 0, 0, 0], family: .whoop4),
        ]
    }
}

/// Pure, testable state machine for the 4-step Onboarding flow.
struct OnboardingFlowState: Equatable {
    static let totalSteps = 4

    var step: Int = 0
    var completed: Bool = false
    var shouldTriggerInitialSync: Bool = false

    var canGoBack: Bool { step > 0 }
    var isLastStep: Bool { step == Self.totalSteps - 1 }
    var primaryButtonTitle: String { isLastStep ? "Start Syncing" : "Continue" }

    mutating func advance(healthAuthorized: Bool) {
        if step < Self.totalSteps - 1 {
            step += 1
        } else {
            completed = true
            shouldTriggerInitialSync = healthAuthorized
        }
    }

    mutating func goBack() {
        step = max(0, step - 1)
    }

    mutating func skip() {
        completed = true
        shouldTriggerInitialSync = false
    }

    /// Generates the generation-aware status summary shown on Step 3 (Pair Strap) of Onboarding.
    static func pairingStatusSummary(
        isConnected: Bool,
        hasConfirmedFamily: Bool,
        family: DeviceFamily,
        strapName: String?
    ) -> (badge: String, footnote: String) {
        if isConnected && hasConfirmedFamily {
            let gen = StrapProtocolAdapter.displayName(for: family)
            switch family {
            case .whoop4:
                return (
                    badge: "\(gen) detected",
                    footnote: "Streaming live over Bluetooth (CRC8 · standard BLE R-R). Note: WHOOP 4.0 hardware does not report step counts."
                )
            case .whoop5:
                return (
                    badge: "\(gen) detected",
                    footnote: "Streaming live over Bluetooth (1 Hz HR, R-R, steps & vitals)."
                )
            }
        }
        if isConnected {
            return (
                badge: strapName ?? "WHOOP Connected",
                footnote: "Streaming live over Bluetooth."
            )
        }
        return (
            badge: "Supports WHOOP 4.0 & 5.0 / MG",
            footnote: "Tap Pair if iOS shows a Bluetooth pairing prompt. RelaySync auto-detects 4.0 vs. 5.0 when connected."
        )
    }
}
