import Foundation
import CoreBluetooth
import WhoopProtocol

/// Dedicated CoreBluetooth central for WHOOP 5.0 / MG (`fd4b0001-…` + standard `0x2A37` HR + `0x2A19` Battery).
///
/// Protocol logic is lifted from NOOP (`WhoopProtocol` + `StandardHeartRate`):
/// - Writes static `DeviceFamily.whoop5.clientHello` to `fd4b0002` with `.withResponse` to trigger Just-Works bonding.
/// - Subscribes to `fd4b0003/0004/0005/0007` notify channels after bonding succeeds.
/// - Streams 1 Hz HR + ms R-R intervals over standard `0x2A37` (WHOOP 5.0 sends ms directly in raw ticks)
///   AND enables puffin `REALTIME_DATA` (cmd 3).
/// - Periodically triggers `SEND_HISTORICAL_DATA` (cmd 22) to offload SpO₂, skin temp, respiratory rate,
///   gravity/motion, steps, and offline sleep/HR/R-R. Only acks `HISTORY_END` (`whoop5HistoricalAckFrame`)
///   AFTER the caller durably persists the chunk to SQLite.
/// - Supports iOS `bluetooth-central` background state restoration so live sync continues with the screen locked.
@MainActor
final class Whoop5BLEClient: NSObject, ObservableObject {

    enum ConnectionState: Equatable {
        case poweredOff
        case unauthorized
        case disconnected
        case scanning
        case connecting
        case handshaking
        case connected
        case offLoading(chunks: Int)

        var label: String {
            switch self {
            case .poweredOff: return "Bluetooth Off"
            case .unauthorized: return "Bluetooth Permission Needed"
            case .disconnected: return "Disconnected"
            case .scanning: return "Scanning for WHOOP…"
            case .connecting: return "Connecting…"
            case .handshaking: return "Pairing / Handshake…"
            case .connected: return "Connected (Live)"
            case .offLoading(let n): return "Offloading History (\(n) chunks)…"
            }
        }

        var isActive: Bool {
            switch self {
            case .connected, .offLoading: return true
            default: return false
            }
        }
    }

    // MARK: - GATT UUIDs (WHOOP 5.0 / MG + WHOOP 4.0)

    static let whoop5ServiceUUID = CBUUID(string: DeviceFamily.whoop5.serviceUUIDString)
    static let whoop4ServiceUUID = CBUUID(string: DeviceFamily.whoop4.serviceUUIDString)
    static let allWhoopServiceUUIDs: [CBUUID] = [whoop5ServiceUUID, whoop4ServiceUUID]

    static let whoop5CmdWriteUUID = CBUUID(string: DeviceFamily.whoop5.commandCharacteristicUUIDString)
    static let whoop4CmdWriteUUID = CBUUID(string: DeviceFamily.whoop4.commandCharacteristicUUIDString)
    static let whoop5NotifyUUIDs: [CBUUID] = StrapProtocolAdapter.notifyCharacteristicUUIDStrings(for: .whoop5).map(CBUUID.init(string:))
    static let whoop4NotifyUUIDs: [CBUUID] = StrapProtocolAdapter.notifyCharacteristicUUIDStrings(for: .whoop4).map(CBUUID.init(string:))

    static let heartRateServiceUUID = CBUUID(string: "180D")
    static let heartRateCharUUID    = CBUUID(string: "2A37")
    static let batteryServiceUUID   = CBUUID(string: "180F")
    static let batteryCharUUID      = CBUUID(string: "2A19")
    static let disServiceUUID       = CBUUID(string: "180A")
    static let disModelCharUUID     = CBUUID(string: "2A24")
    static let disSerialCharUUID    = CBUUID(string: "2A25")
    static let disFwRevCharUUID     = CBUUID(string: "2A26")

    private static let restoreIdentifier = "whoopbevelsync.central.v1"
    private static let savedPeripheralKey = "whoop5.savedPeripheralUUID"
    private static let savedFamilyKey = "wbs.lastDetectedFamily"

    // MARK: - Published live state

    @Published private(set) var state: ConnectionState = .disconnected
    @Published private(set) var detectedFamily: DeviceFamily = .whoop5
    @Published private(set) var hasConfirmedFamily: Bool = false
    @Published private(set) var strapName: String?
    @Published private(set) var firmwareVersion: String?
    @Published private(set) var serialNumber: String?
    @Published private(set) var batteryPct: Int?
    @Published private(set) var liveHeartRate: Int?
    @Published private(set) var skinContact: StandardHRContact = .unsupported
    @Published private(set) var lastFrameAt: Date?
    @Published private(set) var lastOffloadAt: Date?
    @Published private(set) var bondingHint: String?

    /// Called whenever a WHOOP 4.0 or 5.0 / MG strap's generation is confirmed via GATT.
    var onFamilyDetected: ((DeviceFamily) -> Void)?

    // MARK: - Callbacks wired by SyncCoordinator

    /// Called on every live `0x2A37` sample (1 Hz) with HR bpm and WHOOP 5.0 ms R-R intervals.
    var onStandardHR: ((_ ts: Int, _ bpm: Int, _ rrMs: [Int], _ contact: StandardHRContact) -> Void)?
    /// Called when puffin live `REALTIME_DATA` / `EVENT` / `COMMAND_RESPONSE` streams decode.
    var onLiveStreams: ((_ streams: Streams) -> Void)?
    /// Called on each `HISTORY_END` chunk. Must return `true` once durably persisted to SQLite
    /// before the strap is acked to advance its flash trim cursor.
    var onHistoricalChunk: ((_ streams: Streams) async -> Bool)?
    /// Called when `HISTORY_COMPLETE` finishes an offload session.
    var onOffloadComplete: ((_ chunks: Int) async -> Void)?
    /// Called once `CLIENT_HELLO` is acked and the strap is ready for commands.
    var onHandshaked: (() -> Void)?
    /// Diagnostic log sink.
    var onLog: ((String) -> Void)?

    /// When true, RelaySync never sends SEND_HISTORICAL_DATA (cmd 22) or trims the strap's
    /// flash buffer — instead it passively captures the historical chunks as the official WHOOP
    /// app offloads them over iOS's shared CoreBluetooth notification fan-out, so BOTH apps get
    /// 100% of the data without racing.
    var passiveCoexistMode = true

    /// True once CLIENT_HELLO has been acked and command writes can be sent.
    var isReadyForCommands: Bool {
        if testWriteFrame != nil { return helloAcked }
        return helloAcked && peripheral != nil && cmdWriteChar != nil
    }

    // MARK: - Internal BLE state

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var cmdWriteChar: CBCharacteristic?
    private var notifyChars: [CBCharacteristic] = []
    private var batteryChar: CBCharacteristic?
    private var reassemblers: [CBUUID: Reassembler] = [:]

    private var cmdSeq: UInt8 = 1
    private var helloAcked = false
    private var userRequestedDisconnect = false
    private var testWriteFrame: (([UInt8]) -> Void)?
    private var whoop4StepDelayNs: UInt64 = 120_000_000
    private var clockNow: () -> Date = { Date() }
    private var whoop4AlarmSyncTask: Task<Void, Never>?
    private var whoop4AlarmGeneration: UInt64 = 0

    // Historical offload session state
    private var isOffloading = false
    private var offloadChunkFrames: [ParsedFrame] = []
    private var offloadChunkCount = 0
    private var periodicOffloadTimer: Timer?
    private var reconnectTask: Task<Void, Never>?

    override convenience init() {
        self.init(forTesting: false)
    }

    init(forTesting: Bool) {
        super.init()
        if !forTesting,
           let raw = UserDefaults.standard.string(forKey: Self.savedFamilyKey),
           let saved = DeviceFamily(rawValue: raw) {
            detectedFamily = saved
        }
        guard !forTesting else { return }
        central = CBCentralManager(
            delegate: self,
            queue: nil,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: true,
            ]
        )
    }

    func configureForTesting(
        family: DeviceFamily,
        isReady: Bool = true,
        stepDelayNs: UInt64 = 2_000_000,
        clockNow: @escaping () -> Date = { Date() },
        writeFrame: @escaping ([UInt8]) -> Void
    ) {
        detectedFamily = family
        hasConfirmedFamily = true
        helloAcked = isReady
        state = isReady ? .connected : .disconnected
        whoop4StepDelayNs = stepDelayNs
        self.clockNow = clockNow
        testWriteFrame = writeFrame
    }

    // MARK: - Public controls

    func startConnecting() {
        userRequestedDisconnect = false
        bondingHint = nil
        guard let central else { return }
        guard central.state == .poweredOn else {
            updateCentralState(central.state)
            return
        }
        // 1. Try already-connected peripherals exposing WHOOP 5.0 (fd4b) or WHOOP 4.0 (6108).
        let connected = central.retrieveConnectedPeripherals(withServices: Self.allWhoopServiceUUIDs)
        if let existing = connected.first {
            log("Found already-connected WHOOP: \(existing.name ?? existing.identifier.uuidString)")
            connect(existing)
            return
        }
        // 2. Try saved peripheral UUID for instant background reconnect.
        if let saved = UserDefaults.standard.string(forKey: Self.savedPeripheralKey),
           let uuid = UUID(uuidString: saved),
           let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            log("Reconnecting to saved WHOOP (\(known.name ?? uuid.uuidString))…")
            connect(known)
            return
        }
        // 3. Scan for both WHOOP 4.0 and WHOOP 5.0 / MG services.
        beginScan()
    }

    func scanForNewStrap() {
        UserDefaults.standard.removeObject(forKey: Self.savedPeripheralKey)
        hasConfirmedFamily = false
        disconnect(userInitiated: false)
        userRequestedDisconnect = false
        beginScan()
    }

    func disconnect(userInitiated: Bool = true) {
        userRequestedDisconnect = userInitiated
        reconnectTask?.cancel()
        reconnectTask = nil
        stopPeriodicOffloadTimer()
        central?.stopScan()
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
        resetLinkState()
        state = .disconnected
    }

    func triggerHistoricalOffload() {
        if passiveCoexistMode {
            log("Coexist mode active: letting official WHOOP app drive flash offload (capturing chunks passively).")
            return
        }
        guard helloAcked, let p = peripheral, let writeChar = cmdWriteChar else {
            log("Offload skipped: WHOOP link not handshaked yet.")
            return
        }
        guard !isOffloading else {
            log("Offload already in progress.")
            return
        }
        isOffloading = true
        offloadChunkFrames.removeAll(keepingCapacity: true)
        offloadChunkCount = 0
        state = .offLoading(chunks: 0)
        let frame = StrapProtocolAdapter.commandFrame(cmd: 22, seq: nextSeq(), payload: [0x00], family: detectedFamily)
        p.writeValue(Data(frame), for: writeChar, type: .withResponse)
        log("Requested \(StrapProtocolAdapter.displayName(for: detectedFamily)) historical offload (cmd 22).")
    }

    // MARK: - Haptics & Strap Alarm (WHOOP 4.0 & 5.0 / MG)

    @discardableResult
    private func writeCommandFrame(_ frame: [UInt8]) -> Bool {
        guard isReadyForCommands else { return false }
        if let testWriteFrame {
            testWriteFrame(frame)
            return true
        }
        guard let p = peripheral, let writeChar = cmdWriteChar else { return false }
        p.writeValue(Data(frame), for: writeChar, type: .withResponse)
        return true
    }

    /// Fires wrist buzz pulses immediately (cmd 19 Maverick on 5.0/MG, cmd 79 on 4.0).
    @discardableResult
    func buzzStrap(loops: Int = 2) -> Bool {
        guard isReadyForCommands else {
            log("Buzz skipped: strap not connected.")
            return false
        }
        let clamped = min(max(loops, 1), 8)
        let frame = StrapProtocolAdapter.buzzFrame(loops: clamped, seq: nextSeq(), family: detectedFamily)
        guard writeCommandFrame(frame) else { return false }
        log("Fired \(StrapProtocolAdapter.shortModelLabel(for: detectedFamily)) wrist haptic buzz (\(clamped) pulse\(clamped == 1 ? "" : "s")).")
        return true
    }

    /// Arms the strap's internal RTC alarm via SET_ALARM_TIME (cmd 66).
    @discardableResult
    func armStrapAlarm(wakeDate: Date, alarmId: UInt8 = 1) -> Bool {
        guard isReadyForCommands else {
            log("Strap alarm arm deferred until strap connects.")
            return false
        }
        let epochMs = Int64((wakeDate.timeIntervalSince1970 * 1000.0).rounded())

        // WHOOP 5.0 / MG: keep single-frame rev4 SET_ALARM_TIME untouched.
        if detectedFamily == .whoop5 {
            let frame = StrapProtocolAdapter.armAlarmFrame(wakeEpochMs: epochMs, alarmId: alarmId, seq: nextSeq(), family: .whoop5)
            guard writeCommandFrame(frame) else { return false }
            log("Armed \(StrapProtocolAdapter.shortModelLabel(for: .whoop5)) RTC alarm #\(alarmId) for \(wakeDate.formatted(date: .abbreviated, time: .shortened)) (cmd 66).")
            return true
        }

        // WHOOP 4.0: sync both SET_CLOCK forms, clear any stale alarm slot first (DISABLE_ALARM 0x01),
        // write 9-byte SET_ALARM_TIME, and read back GET_ALARM_TIME with inter-command pacing.
        whoop4AlarmSyncTask?.cancel()
        whoop4AlarmGeneration &+= 1
        let generation = whoop4AlarmGeneration
        let stepDelayNs = whoop4StepDelayNs
        let nowSec = UInt32(clamping: max(0, Int64(clockNow().timeIntervalSince1970.rounded())))
        let clockSeq0 = nextSeq()
        let _ = nextSeq() // Advance sequence past the second SET_CLOCK frame.
        let clockFrames = StrapProtocolAdapter.whoop4SetClockFrames(nowEpochSec: nowSec, seqStart: clockSeq0)

        guard clockFrames.count == 2, writeCommandFrame(clockFrames[0]) else { return false }
        whoop4AlarmSyncTask = Task { @MainActor [weak self = self] in
            let remainingBuilders: [(Whoop5BLEClient) -> [UInt8]] = [
                { _ in clockFrames[1] },
                { client in StrapProtocolAdapter.disableAlarmFrame(seq: client.nextSeq(), family: .whoop4) },
                { client in StrapProtocolAdapter.armAlarmFrame(wakeEpochMs: epochMs, alarmId: alarmId, seq: client.nextSeq(), family: .whoop4) },
                { client in StrapProtocolAdapter.getAlarmTimeFrame(seq: client.nextSeq(), family: .whoop4) },
            ]
            for buildFrame in remainingBuilders {
                if stepDelayNs > 0 {
                    try? await Task.sleep(nanoseconds: stepDelayNs)
                }
                guard let self,
                      !Task.isCancelled,
                      self.whoop4AlarmGeneration == generation,
                      self.detectedFamily == .whoop4,
                      self.isReadyForCommands else {
                    return
                }
                _ = self.writeCommandFrame(buildFrame(self))
            }
            self?.log("Armed WHOOP 4.0 RTC alarm #\(alarmId) for \(wakeDate.formatted(date: .abbreviated, time: .shortened)) (clock synced + slot refreshed).")
        }
        return true
    }

    /// Triggers the stored strap alarm immediately via RUN_ALARM (cmd 68).
    @discardableResult
    func fireStoredAlarmNow(alarmId: UInt8 = 1) -> Bool {
        let frame = StrapProtocolAdapter.runAlarmFrame(alarmId: alarmId, seq: nextSeq(), family: detectedFamily)
        guard writeCommandFrame(frame) else { return false }
        log("Triggered stored strap alarm #\(alarmId) (cmd 68).")
        return true
    }

    /// Disables any armed strap RTC alarm via DISABLE_ALARM (cmd 69).
    @discardableResult
    func disableStrapAlarm() -> Bool {
        whoop4AlarmSyncTask?.cancel()
        whoop4AlarmSyncTask = nil
        whoop4AlarmGeneration &+= 1
        let frame = StrapProtocolAdapter.disableAlarmFrame(seq: nextSeq(), family: detectedFamily)
        guard writeCommandFrame(frame) else { return false }
        log("Disabled strap RTC alarm (cmd 69).")
        return true
    }

    /// Stops any active haptic vibration on the strap via STOP_HAPTICS (cmd 122).
    @discardableResult
    func stopHaptics() -> Bool {
        let frame = StrapProtocolAdapter.stopHapticsFrame(seq: nextSeq(), family: detectedFamily)
        guard writeCommandFrame(frame) else { return false }
        log("Stopped strap haptics (cmd 122).")
        return true
    }

    // MARK: - Helpers

    private var activeCmdWriteUUID: CBUUID {
        detectedFamily == .whoop4 ? Self.whoop4CmdWriteUUID : Self.whoop5CmdWriteUUID
    }

    private var activeNotifyUUIDs: [CBUUID] {
        detectedFamily == .whoop4 ? Self.whoop4NotifyUUIDs : Self.whoop5NotifyUUIDs
    }

    private func applyDetectedFamily(_ family: DeviceFamily, confirmed: Bool) {
        let changed = detectedFamily != family || (confirmed && !hasConfirmedFamily)
        detectedFamily = family
        if confirmed {
            hasConfirmedFamily = true
            UserDefaults.standard.set(family.rawValue, forKey: Self.savedFamilyKey)
        }
        if changed {
            reassemblers.removeAll()
            log("Detected strap generation: \(StrapProtocolAdapter.displayName(for: family)).")
            onFamilyDetected?(family)
        }
    }

    private func completeHandshake(for peripheral: CBPeripheral) {
        guard !helloAcked else { return }
        helloAcked = true
        bondingHint = nil
        state = .connected
        log("\(StrapProtocolAdapter.displayName(for: detectedFamily)) link established!")
        for nc in notifyChars {
            peripheral.setNotifyValue(true, for: nc)
        }
        // Enable live HR stream + query battery + kick off initial historical offload.
        sendCommand(cmd: 3, payload: [0x01])  // TOGGLE_REALTIME_HR
        sendCommand(cmd: 26, payload: [0x00]) // GET_BATTERY_LEVEL
        if detectedFamily == .whoop4 {
            let nowSec = UInt32(clamping: max(0, Int64(clockNow().timeIntervalSince1970.rounded())))
            let seq0 = nextSeq()
            let _ = nextSeq()
            for clockFrame in StrapProtocolAdapter.whoop4SetClockFrames(nowEpochSec: nowSec, seqStart: seq0) {
                _ = writeCommandFrame(clockFrame)
            }
        }
        startPeriodicOffloadTimer()
        onHandshaked?()
        Task { @MainActor [weak self = self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.triggerHistoricalOffload()
        }
    }

    private func beginScan() {
        guard let central, central.state == .poweredOn else { return }
        state = .scanning
        log("Scanning for WHOOP 4.0 (6108) & WHOOP 5.0 / MG (fd4b)…")
        central.scanForPeripherals(
            withServices: Self.allWhoopServiceUUIDs,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    private func connect(_ target: CBPeripheral) {
        guard let central else { return }
        central.stopScan()
        peripheral = target
        target.delegate = self
        strapName = target.name ?? StrapProtocolAdapter.shortModelLabel(for: detectedFamily)
        state = .connecting
        UserDefaults.standard.set(target.identifier.uuidString, forKey: Self.savedPeripheralKey)
        central.connect(target, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true,
        ])
    }

    private func resetLinkState() {
        whoop4AlarmSyncTask?.cancel()
        whoop4AlarmSyncTask = nil
        whoop4AlarmGeneration &+= 1
        cmdWriteChar = nil
        notifyChars.removeAll()
        batteryChar = nil
        reassemblers.removeAll()
        helloAcked = false
        isOffloading = false
        offloadChunkFrames.removeAll()
        offloadChunkCount = 0
    }

    private func nextSeq() -> UInt8 {
        let s = cmdSeq
        cmdSeq = cmdSeq &+ 1
        if cmdSeq == 0 { cmdSeq = 1 }
        return s
    }

    private func sendCommand(cmd: UInt8, payload: [UInt8]) {
        guard let p = peripheral, let writeChar = cmdWriteChar else { return }
        let frame = StrapProtocolAdapter.commandFrame(cmd: cmd, seq: nextSeq(), payload: payload, family: detectedFamily)
        p.writeValue(Data(frame), for: writeChar, type: .withResponse)
    }

    private func startPeriodicOffloadTimer() {
        stopPeriodicOffloadTimer()
        // Re-offload strap flash every 10 minutes while connected so SpO₂, resp rate,
        // skin temp, steps, and sleep stay near-real-time without hammering battery.
        periodicOffloadTimer = Timer.scheduledTimer(withTimeInterval: 10 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.triggerHistoricalOffload()
            }
        }
    }

    private func stopPeriodicOffloadTimer() {
        periodicOffloadTimer?.invalidate()
        periodicOffloadTimer = nil
    }

    private func scheduleReconnect() {
        guard !userRequestedDisconnect else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self, !self.userRequestedDisconnect else { return }
            self.startConnecting()
        }
    }

    private func updateCentralState(_ cbState: CBManagerState) {
        switch cbState {
        case .poweredOn:
            if !userRequestedDisconnect && !state.isActive {
                startConnecting()
            }
        case .poweredOff:
            state = .poweredOff
        case .unauthorized:
            state = .unauthorized
        default:
            state = .disconnected
        }
    }

    private func log(_ msg: String) {
        onLog?(msg)
    }

    // MARK: - Frame handling

    func handleProtocolNotification(
        _ bytes: [UInt8],
        from uuid: CBUUID,
        wallNow: Int = Int(Date().timeIntervalSince1970)
    ) {
        let family = detectedFamily
        let reassembler = reassemblers[uuid] ?? {
            let r = Reassembler(family: family)
            reassemblers[uuid] = r
            return r
        }()
        let frames = reassembler.feed(bytes)
        guard !frames.isEmpty else { return }
        lastFrameAt = Date()

        for frame in frames {
            let parsed = parseFrame(frame, family: family)
            guard parsed.ok else { continue }

            // 1. Historical offload metadata state machine
            if parsed.typeName == "METADATA" {
                switch classifyHistoricalMeta(parsed) {
                case .start:
                    isOffloading = true
                    offloadChunkFrames.removeAll(keepingCapacity: true)
                    state = .offLoading(chunks: offloadChunkCount)
                    log("\(StrapProtocolAdapter.shortModelLabel(for: family)) HISTORY_START received.")
                case .end(let unix, let trim):
                    let chunkFrames = offloadChunkFrames
                    offloadChunkFrames.removeAll(keepingCapacity: true)
                    let endFrameCopy = frame
                    let streams = extractHistoricalStreams(
                        chunkFrames,
                        deviceClockRef: wallNow,
                        wallClockRef: wallNow,
                        family: family
                    )
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let persisted = await (self.onHistoricalChunk?(streams) ?? true)
                        if persisted {
                            self.offloadChunkCount += 1
                            self.state = .offLoading(chunks: self.offloadChunkCount)
                            if self.passiveCoexistMode {
                                self.log("Chunk #\(self.offloadChunkCount) passively captured (no trim — hr=\(streams.hr.count), rr=\(streams.rr.count)).")
                            } else if let ack = StrapProtocolAdapter.historicalAckFrame(
                                historyEndFrame: endFrameCopy,
                                seq: self.nextSeq(),
                                family: family
                            ), let p = self.peripheral, let writeChar = self.cmdWriteChar {
                                p.writeValue(Data(ack), for: writeChar, type: .withResponse)
                                self.log("Chunk #\(self.offloadChunkCount) saved & acked (trim=\(trim), unix=\(unix), hr=\(streams.hr.count), rr=\(streams.rr.count)).")
                            }
                        } else {
                            self.log("Chunk persist failed — NOT acking strap so no data is trimmed.")
                        }
                    }
                case .complete:
                    let totalChunks = offloadChunkCount
                    isOffloading = false
                    lastOffloadAt = Date()
                    state = .connected
                    log("\(StrapProtocolAdapter.shortModelLabel(for: family)) HISTORY_COMPLETE (\(totalChunks) chunks).")
                    Task { @MainActor [weak self] in
                        await self?.onOffloadComplete?(totalChunks)
                    }
                case .other:
                    break
                }
                continue
            }

            // 2. Historical data frames (type 0x2F / HISTORICAL_DATA)
            if parsed.typeName == "HISTORICAL_DATA" {
                offloadChunkFrames.append(parsed)
                continue
            }

            // 3. Live REALTIME_DATA / EVENT / COMMAND_RESPONSE
            // WHOOP 4.0 REALTIME_DATA carries strap-uptime seconds (< 1_000_000_000), whereas WHOOP 5.0 / MG carries real Unix seconds.
            let rawTs = parsed.parsed["timestamp"]?.intValue
            let liveDeviceClockRef = (rawTs != nil && rawTs! > 0 && rawTs! < 1_000_000_000) ? rawTs! : wallNow
            let liveStreams = extractStreams([parsed], deviceClockRef: liveDeviceClockRef, wallClockRef: wallNow, family: family)
            if let lastBatt = liveStreams.battery.last?.soc {
                batteryPct = Int(lastBatt.rounded())
            }
            if let lastHR = liveStreams.hr.last?.bpm, lastHR >= 30, lastHR <= 230 {
                liveHeartRate = lastHR
            }
            if !liveStreams.hr.isEmpty || !liveStreams.rr.isEmpty || !liveStreams.events.isEmpty || !liveStreams.battery.isEmpty {
                onLiveStreams?(liveStreams)
            }
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension Whoop5BLEClient: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.updateCentralState(central.state)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        Task { @MainActor in
            if let p = restored.first {
                self.log("Restored background BLE session for \(p.name ?? p.identifier.uuidString).")
                self.peripheral = p
                p.delegate = self
                if p.state == .connected {
                    self.state = .handshaking
                    p.discoverServices(Self.allWhoopServiceUUIDs + [
                        Self.heartRateServiceUUID,
                        Self.batteryServiceUUID,
                        Self.disServiceUUID,
                    ])
                }
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advServiceStrings = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map(\.uuidString)
        let periphName = peripheral.name
        Task { @MainActor in
            if let fam = StrapProtocolAdapter.detectFamily(
                advertisedServiceUUIDStrings: advServiceStrings,
                peripheralName: periphName
            ) {
                self.applyDetectedFamily(fam, confirmed: !advServiceStrings.isEmpty)
                self.log("Discovered \(StrapProtocolAdapter.displayName(for: fam)): \(periphName ?? peripheral.identifier.uuidString) (RSSI \(RSSI))")
            } else {
                self.log("Discovered WHOOP: \(periphName ?? peripheral.identifier.uuidString) (RSSI \(RSSI))")
            }
            self.connect(peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.log("Connected to \(peripheral.name ?? StrapProtocolAdapter.shortModelLabel(for: self.detectedFamily)). Discovering services…")
            self.state = .handshaking
            peripheral.discoverServices(Self.allWhoopServiceUUIDs + [
                Self.heartRateServiceUUID,
                Self.batteryServiceUUID,
                Self.disServiceUUID,
            ])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.log("Failed to connect: \(error?.localizedDescription ?? "unknown error")")
            self.resetLinkState()
            self.state = .disconnected
            self.scheduleReconnect()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.log("Disconnected\(error.map { ": \($0.localizedDescription)" } ?? "").")
            self.stopPeriodicOffloadTimer()
            self.resetLinkState()
            self.state = .disconnected
            self.scheduleReconnect()
        }
    }
}

// MARK: - CBPeripheralDelegate

extension Whoop5BLEClient: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            if let error {
                self.log("Service discovery error: \(error.localizedDescription)")
                return
            }
            let discoveredServices = peripheral.services ?? []
            if let confirmed = StrapProtocolAdapter.detectFamily(
                discoveredServiceUUIDStrings: discoveredServices.map { $0.uuid.uuidString }
            ) {
                self.applyDetectedFamily(confirmed, confirmed: true)
            }
            for service in discoveredServices {
                switch service.uuid {
                case Self.whoop5ServiceUUID:
                    peripheral.discoverCharacteristics([Self.whoop5CmdWriteUUID] + Self.whoop5NotifyUUIDs, for: service)
                case Self.whoop4ServiceUUID:
                    peripheral.discoverCharacteristics([Self.whoop4CmdWriteUUID] + Self.whoop4NotifyUUIDs, for: service)
                case Self.heartRateServiceUUID:
                    peripheral.discoverCharacteristics([Self.heartRateCharUUID], for: service)
                case Self.batteryServiceUUID:
                    peripheral.discoverCharacteristics([Self.batteryCharUUID], for: service)
                case Self.disServiceUUID:
                    peripheral.discoverCharacteristics([Self.disModelCharUUID, Self.disSerialCharUUID, Self.disFwRevCharUUID], for: service)
                default:
                    break
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            if let error {
                self.log("Characteristic discovery error: \(error.localizedDescription)")
                return
            }
            if service.uuid == Self.whoop4ServiceUUID {
                self.applyDetectedFamily(.whoop4, confirmed: true)
            } else if service.uuid == Self.whoop5ServiceUUID {
                self.applyDetectedFamily(.whoop5, confirmed: true)
            }
            var discoveredCmdChar = false
            for c in service.characteristics ?? [] {
                switch c.uuid {
                case Self.whoop5CmdWriteUUID, Self.whoop4CmdWriteUUID:
                    self.cmdWriteChar = c
                    discoveredCmdChar = true
                case let u where Self.whoop5NotifyUUIDs.contains(u) || Self.whoop4NotifyUUIDs.contains(u):
                    if !self.notifyChars.contains(where: { $0.uuid == u }) {
                        self.notifyChars.append(c)
                    }
                    if self.helloAcked {
                        peripheral.setNotifyValue(true, for: c)
                    }
                case Self.heartRateCharUUID:
                    // Standard 0x2A37 works immediately (even before bonding).
                    peripheral.setNotifyValue(true, for: c)
                case Self.batteryCharUUID:
                    self.batteryChar = c
                    if c.properties.contains(.read) { peripheral.readValue(for: c) }
                    if c.properties.contains(.notify) { peripheral.setNotifyValue(true, for: c) }
                case Self.disModelCharUUID, Self.disSerialCharUUID, Self.disFwRevCharUUID:
                    if c.properties.contains(.read) { peripheral.readValue(for: c) }
                default:
                    break
                }
            }

            if discoveredCmdChar, let writeChar = self.cmdWriteChar, !self.helloAcked {
                if let hello = self.detectedFamily.clientHello {
                    // WHOOP 5.0 / MG: write static CLIENT_HELLO with response to trigger Just-Works bonding.
                    self.log("Writing WHOOP 5.0 CLIENT_HELLO (fd4b0002) with response…")
                    peripheral.writeValue(Data(hello), for: writeChar, type: .withResponse)
                } else {
                    // WHOOP 4.0: send a confirmed GET_BATTERY_LEVEL write on 61080002 first so iOS completes
                    // Just-Works bonding before completeHandshake subscribes and arms commands.
                    self.log("Writing WHOOP 4.0 initial confirmed probe (61080002) with response…")
                    let bondProbe = StrapProtocolAdapter.commandFrame(cmd: 26, seq: self.nextSeq(), payload: [0x00], family: .whoop4)
                    peripheral.writeValue(Data(bondProbe), for: writeChar, type: .withResponse)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if characteristic.uuid == self.activeCmdWriteUUID && !self.helloAcked {
                if let error {
                    self.log("CLIENT_HELLO failed: \(error.localizedDescription)")
                    self.bondingHint = "Bond refused. Make sure your \(StrapProtocolAdapter.shortModelLabel(for: self.detectedFamily)) is in pairing mode (tap until LEDs flash blue)."
                    return
                }
                self.completeHandshake(for: peripheral)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let bytes = [UInt8](data)
        let uuid = characteristic.uuid

        Task { @MainActor in
            switch uuid {
            case Self.heartRateCharUUID:
                guard let m = StandardHeartRate.parse(bytes) else { return }
                let nowTs = Int(Date().timeIntervalSince1970)
                self.skinContact = m.contact
                // Family-aware R-R decoding: 4.0 uses standard BLE 1/1024s (m.rr), 5.0 uses raw ms (m.rrRawTicks).
                let rrMs = StrapProtocolAdapter.decodeStandardRRMilliseconds(
                    rrConvertedMs: m.rr,
                    rrRawTicks: m.rrRawTicks,
                    family: self.detectedFamily
                )
                if m.hr >= 30, m.hr <= 230, m.contact != .supportedNotDetected {
                    self.liveHeartRate = m.hr
                    self.lastFrameAt = Date()
                }
                self.onStandardHR?(nowTs, m.hr, rrMs, m.contact)

            case Self.batteryCharUUID:
                if let pct = bytes.first {
                    self.batteryPct = Int(pct)
                }

            case Self.disSerialCharUUID:
                self.serialNumber = String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)

            case Self.disFwRevCharUUID:
                self.firmwareVersion = String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)

            case let u where Self.whoop5NotifyUUIDs.contains(u) || Self.whoop4NotifyUUIDs.contains(u):
                self.handleProtocolNotification(bytes, from: u)

            default:
                break
            }
        }
    }

    // MARK: - Simulator Preview Mock Helper

    /// Populates realistic live strap telemetry when launched with `-PREVIEW_MOCK` via `./scripts/preview-sim.sh`.
    func applyPreviewMock(bpm: Int) {
        state = .connected
        detectedFamily = .whoop5
        hasConfirmedFamily = true
        strapName = "WHOOP 5.0"
        firmwareVersion = "50.35.4.0"
        serialNumber = "W5-PREVIEW-01"
        batteryPct = 59
        liveHeartRate = bpm
        lastFrameAt = Date()
        lastOffloadAt = Date().addingTimeInterval(-600)
        bondingHint = nil
    }
}
