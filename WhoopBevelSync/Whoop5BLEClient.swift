import Foundation
import CoreBluetooth
import WhoopProtocol
import WhoopStore

/// Dedicated CoreBluetooth central for WHOOP 5.0 / MG (`fd4b0001-…` + standard `0x2A37` HR + `0x2A19` Battery).
///
/// Protocol logic is lifted from NOOP (`WhoopProtocol` + `StandardHeartRate`):
/// - Writes static `DeviceFamily.whoop5.clientHello` to `fd4b0002` with `.withResponse` to trigger Just-Works bonding.
/// - Subscribes to `fd4b0003/0004/0005/0007` notify channels after bonding succeeds.
/// - Streams 1 Hz HR + ms R-R intervals over standard `0x2A37` (WHOOP 5.0 sends ms directly in raw ticks)
///   AND enables puffin `REALTIME_DATA` (cmd 3).
/// - Listens by default. Direct downloads require confirmation in Settings.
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
            case .scanning: return "Scanning for strap…"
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
    var strapName: String? {
        guard peripheral != nil || state.isActive else { return nil }
        return hasConfirmedFamily ? StrapProtocolAdapter.displayName(for: detectedFamily) : "Bluetooth strap"
    }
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

    enum OffloadSync { case full, steps }

    // MARK: - Callbacks wired by SyncCoordinator

    /// Called on every live `0x2A37` sample (1 Hz) with HR bpm and WHOOP 5.0 ms R-R intervals.
    var onStandardHR: ((_ ts: Int, _ bpm: Int, _ rrMs: [Int], _ contact: StandardHRContact) -> Void)?
    /// Called when puffin live `REALTIME_DATA` / `EVENT` / `COMMAND_RESPONSE` streams decode.
    var onLiveStreams: ((_ streams: Streams) -> Void)?
    /// Stores completed chunks and intact records from interrupted downloads.
    var onHistoricalChunk: ((_ streams: Streams, _ source: (family: DeviceFamily, receivedAt: Int, peripheralID: String?)) async -> Bool)?
    var historyStore: (() async -> WhoopStore?)?
    /// Called when `HISTORY_COMPLETE` finishes an offload session.
    var onOffloadComplete: ((_ chunks: Int, _ sync: OffloadSync) async -> Void)?
    /// Called once `CLIENT_HELLO` is acked and the strap is ready for commands.
    var onHandshaked: (() -> Void)?
    /// Diagnostic log sink.
    var onLog: ((String) -> Void)?
    var onHistoryEvent: ((HistoryTransferLog.Entry) -> Void)?

    @Published private(set) var passiveCoexistMode = true
    private(set) var historyGeneration = 0

    // A delayed check must not inherit consent from a later connection or Off choice.
    private func revokeHistoryWrites() {
        historyGeneration &+= 1
        offload?.canTrim = false
    }

    func setCompanionMode(_ enabled: Bool) {
        guard enabled != passiveCoexistMode else { return }
        revokeHistoryWrites()
        passiveCoexistMode = enabled
    }

    var liveStepInterval: TimeInterval = 60 {
        didSet {
            if liveStepInterval != oldValue, periodicOffloadTimer != nil {
                startPeriodicOffloadTimer()
            }
        }
    }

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
    private static let fullOffloadInterval: TimeInterval = 10 * 60
    private static let idleTimeout: TimeInterval = 2 * 60
    private var nextFullOffloadAt = Date.distantPast
    private final class HistoryOffload {
        // Revoking permission must not change which transfer observed a gap.
        let direct: Bool
        var canTrim: Bool
        var sync: OffloadSync = .full
        var savedChunks = 0
        var pendingWrites = 0
        var incomplete = false
        var chunkStarted = false
        var lastActivityAt: Date?

        init(direct: Bool = false) {
            self.direct = direct
            canTrim = direct
        }
    }
    private var offload: HistoryOffload?
    private var testPeripheralID: String?
    private var historyPeripheralID: String? { peripheral?.identifier.uuidString ?? testPeripheralID }
    private var historyCursors: [String: StrapHistoryCursor] = [:]
    // A new connection can start a download before the interrupted one's final save finishes.
    private var pendingHistoryWrite: Task<Void, Never>?
    private var offloadChunkFrames: [HistoryFrame] = []
    private var discardedBytes: [CBUUID: [UInt8]] = [:]
    private var pendingHeaders: [CBUUID: StrapHistoryCursor.ReplayKey] = [:]
    private var periodicOffloadTimer: Timer?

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
        peripheralID: String = "simulator",
        isReady: Bool = true,
        stepDelayNs: UInt64 = 2_000_000,
        clockNow: @escaping () -> Date = { Date() },
        writeFrame: @escaping ([UInt8]) -> Void
    ) {
        if detectedFamily != family || testPeripheralID != peripheralID { revokeHistoryWrites() }
        detectedFamily = family
        hasConfirmedFamily = true
        helloAcked = isReady
        state = isReady ? .connected : .disconnected
        whoop4StepDelayNs = stepDelayNs
        self.clockNow = clockNow
        testPeripheralID = peripheralID
        testWriteFrame = writeFrame
    }

    #if DEBUG
    func simulateHistoryMode(preserve: Bool) {
        precondition(central == nil && testWriteFrame != nil)
        setCompanionMode(preserve)
    }
    #endif

    // MARK: - Public controls

    func resumeConnectionIfNeeded() {
        guard !userRequestedDisconnect else { return }
        if passiveCoexistMode, state.isActive {
            let now = clockNow()
            if let lastFrameAt, now.timeIntervalSince(lastFrameAt) >= Self.idleTimeout {
                record(.silentLink(seconds: Int(now.timeIntervalSince(lastFrameAt))))
                log("Strap notifications stopped. Restoring the Bluetooth connection.")
                resetLinkState()
                state = .disconnected
            } else if let lastHistoryAt = offload?.lastActivityAt,
                      now.timeIntervalSince(lastHistoryAt) >= Self.idleTimeout {
                saveStalledHistory(since: lastHistoryAt, now: now)
                offload = nil
                state = .connected
            }
        }
        guard central?.state == .poweredOn else { return }
        switch state {
        case .disconnected, .poweredOff, .unauthorized:
            if let peripheral, peripheral.state == .connected {
                discoverServices(on: peripheral)
            } else if peripheral?.state == .connecting {
                state = .connecting
            } else {
                startConnecting()
            }
        default:
            break
        }
    }

    func startConnecting() {
        guard state != .connecting else { return }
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
            log("Found a connected strap.")
            connect(existing)
            return
        }
        // 2. Try saved peripheral UUID for instant background reconnect.
        if let saved = UserDefaults.standard.string(forKey: Self.savedPeripheralKey),
           let uuid = UUID(uuidString: saved),
           let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            log("Reconnecting to the saved strap…")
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
        if userInitiated { record(.manualDisconnect) }
        userRequestedDisconnect = userInitiated
        central?.stopScan()
        resetLinkState()
        if let p = peripheral {
            p.delegate = nil
            peripheral = nil
            central?.cancelPeripheralConnection(p)
        }
        state = .disconnected
    }

    private func saveStalledHistory(since last: Date, now: Date) {
        record(.stalledHistory(seconds: Int(now.timeIntervalSince(last))))
        log("Strap history stopped. Keeping the live connection.")
        saveHistoryChunk(at: Int(now.timeIntervalSince1970))
    }

    func triggerHistoricalOffload(periodic: Bool = false) {
        guard !passiveCoexistMode else {
            log("Waiting for the companion app to download strap history.")
            return
        }
        // History can stop before START, END or COMPLETE while live heart rate continues.
        let now = clockNow()
        let retry = offload != nil
        if let session = offload {
            guard session.pendingWrites == 0,
                  let last = session.lastActivityAt, now.timeIntervalSince(last) >= Self.idleTimeout else {
                log("Offload already in progress.")
                return
            }
            let unfinished = reassemblers.contains { uuid, assembler in
                guard let prefix = assembler.pendingHistory else { return false }
                return pendingHeaders[uuid] == nil || prefix.type != nil
            }
            if session.chunkStarted || !offloadChunkFrames.isEmpty || unfinished {
                saveStalledHistory(since: last, now: now)
                pendingHistoryWrite = Task { @MainActor [weak self, pendingHistoryWrite, historyGeneration] in
                    await pendingHistoryWrite?.value
                    guard let self, self.historyGeneration == historyGeneration, self.offload === session, !self.passiveCoexistMode,
                          session.lastActivityAt == last, !session.chunkStarted, self.offloadChunkFrames.isEmpty else { return }
                    self.triggerHistoricalOffload(periodic: periodic)
                }
                return
            }
        }
        if periodic, detectedFamily == .whoop5, let id = historyPeripheralID, let cursor = historyCursors[id],
           cursor.unsupportedVersion != nil || cursor.unidentifiedLoss || cursor.awaitingHeader {
            offload = nil
            if state.isActive { state = .connected }
            return
        }
        guard hasConfirmedFamily, historyPeripheralID != nil, isReadyForCommands,
              writeCommandFrame(StrapProtocolAdapter.commandFrame(cmd: 22, seq: nextSeq(), payload: [0x00], family: detectedFamily)) else {
            log("History download skipped: strap not ready.")
            return
        }
        let session = HistoryOffload(direct: true)
        session.lastActivityAt = now
        if retry { record(.directRetry) }
        if periodic, !retry, StrapProtocolAdapter.supportsSteps(for: detectedFamily),
           liveStepInterval < Self.fullOffloadInterval, now < nextFullOffloadAt {
            session.sync = .steps
        } else {
            nextFullOffloadAt = now.addingTimeInterval(Self.fullOffloadInterval)
        }
        offload = session
        state = .offLoading(chunks: 0)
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
            self?.log("Armed 4.0 strap alarm #\(alarmId) for \(wakeDate.formatted(date: .abbreviated, time: .shortened)) (clock synced + slot refreshed).")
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
            revokeHistoryWrites()
            reassemblers.removeAll()
            discardedBytes.removeAll()
            pendingHeaders.removeAll()
            log("Detected strap generation: \(StrapProtocolAdapter.displayName(for: family)).")
            onFamilyDetected?(family)
        }
    }

    private func completeHandshake(for peripheral: CBPeripheral) {
        guard !helloAcked else { return }
        helloAcked = true
        lastFrameAt = clockNow()
        bondingHint = nil
        state = .connected
        record(.connected)
        log("\(StrapProtocolAdapter.displayName(for: detectedFamily)) link established!")
        for nc in notifyChars {
            peripheral.setNotifyValue(true, for: nc)
        }
        // Enable live HR and query the battery independently of history.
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
        Task { @MainActor [weak self, historyGeneration] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.historyGeneration == historyGeneration, self.peripheral === peripheral else { return }
            await self.automaticHistoryCheck()
        }
    }

    private func beginScan() {
        guard let central, central.state == .poweredOn else { return }
        state = .scanning
        log("Scanning for 4.0 (6108) and 5.0 / MG (fd4b) straps…")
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
        state = .connecting
        UserDefaults.standard.set(target.identifier.uuidString, forKey: Self.savedPeripheralKey)
        central.connect(target, options: Self.connectionOptions)
    }

    private static var connectionOptions: [String: Any] {
        [
            CBConnectPeripheralOptionEnableAutoReconnect: true,
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true,
        ]
    }

    private func discoverServices(on target: CBPeripheral) {
        state = .handshaking
        target.discoverServices(Self.allWhoopServiceUUIDs + [
            Self.heartRateServiceUUID, Self.batteryServiceUUID, Self.disServiceUUID,
        ])
    }

    private func resetLinkState() {
        revokeHistoryWrites()
        stopPeriodicOffloadTimer()
        saveHistoryChunk(at: Int(clockNow().timeIntervalSince1970), disconnecting: true)
        whoop4AlarmSyncTask?.cancel()
        whoop4AlarmSyncTask = nil
        whoop4AlarmGeneration &+= 1
        cmdWriteChar = nil
        notifyChars.removeAll()
        batteryChar = nil
        reassemblers.removeAll()
        pendingHeaders.removeAll()
        helloAcked = false
        lastFrameAt = nil
        offload = nil
        nextFullOffloadAt = .distantPast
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

    @discardableResult
    func startPeriodicOffloadTimer() -> Timer {
        stopPeriodicOffloadTimer()
        // Steps arrive in history, not the live heart-rate feed.
        let interval = StrapProtocolAdapter.supportsSteps(for: detectedFamily)
            ? min(liveStepInterval, Self.fullOffloadInterval) : Self.fullOffloadInterval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.periodicOffloadTimer === timer else { return }
                let generation = self.historyGeneration
                Task { @MainActor [weak self] in
                    guard let self, self.historyGeneration == generation else { return }
                    if self.passiveCoexistMode {
                        self.resumeConnectionIfNeeded()
                    } else {
                        await self.automaticHistoryCheck()
                    }
                }
            }
        }
        periodicOffloadTimer = timer
        return timer
    }

    private func stopPeriodicOffloadTimer() {
        periodicOffloadTimer?.invalidate()
        periodicOffloadTimer = nil
    }

    func handleLinkLoss(isReconnecting: Bool, queueRetry: ([String: Any]) -> Void) {
        guard !userRequestedDisconnect else { return }
        record(.disconnected(autoReconnect: isReconnecting))
        resetLinkState()
        state = .connecting
        guard !isReconnecting else { return }
        // Let CoreBluetooth own the backoff. A sleeping app task may not run until morning.
        var options = Self.connectionOptions
        options[CBConnectPeripheralOptionStartDelayKey] = 3
        queueRetry(options)
    }

    private func updateCentralState(_ cbState: CBManagerState) {
        if cbState != .poweredOn {
            resetLinkState()
            peripheral = nil
        }
        switch cbState {
        case .poweredOn:
            resumeConnectionIfNeeded()
        case .poweredOff:
            record(.bluetoothOff)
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

    func record(_ event: HistoryTransferLog.Event) {
        onHistoryEvent?(.init(atUnix: Int(clockNow().timeIntervalSince1970),
                              preserveStrapHistory: passiveCoexistMode, event: event))
    }

    func recordAppState(active: Bool) {
        let now = clockNow()
        record(.appState(active: active, bufferedFrames: offloadChunkFrames.count,
                         secondsSinceFrame: lastFrameAt.map { max(0, Int(now.timeIntervalSince($0))) },
                         secondsSinceHistory: offload?.lastActivityAt.map { max(0, Int(now.timeIntervalSince($0))) }))
    }

    // MARK: - Frame handling

    func waitForPendingHistory() async {
        await pendingHistoryWrite?.value
    }

    private func noteHistoryActivity() {
        // After reconnect we can join a companion download without seeing its start.
        if offload == nil { offload = HistoryOffload() }
        offload?.lastActivityAt = lastFrameAt
    }

    private struct HistoryFrame: Equatable {
        var frame: ParsedFrame?
        var hint: Whoop5HistoryHint?
        var losses: [StrapHistoryCursor.ReplayKey] = []

        var version: Int? {
            guard let frame, frame.ok else { return nil }
            return frame.parsed["hist_version"]?.intValue ?? -1
        }

        var completeWhoop4Layout: Bool {
            guard let fields = frame?.parsed, fields["unix"] != nil else { return false }
            switch version {
            case 25:
                return fields["gravity_z"] != nil
            case 12, 24:
                guard fields["signal_quality"] != nil else { return false }
                fallthrough
            case 5, 7, 9:
                return fields["heart_rate"] != nil && fields["rr_count"]?.intValue == fields["rr_intervals"]?.intArrayValue?.count
            default:
                return false
            }
        }

        // A valid envelope alone can describe just a header. Never let a partial
        // decode occupy the timestamp that the full replay will need.
        var completeLayout: Bool {
            guard let frame, let version, Whoop5HistoryHint.lengths[version] == frame.lenBytes else { return false }
            let fields = frame.parsed
            switch version {
            case 18:
                return fields["step_motion_counter"] != nil && fields["sleep_state_byte"] != nil
                    && fields["rr_count"]?.intValue == fields["rr_intervals"]?.intArrayValue?.count
            case 26:
                return fields["ppg_base_code"] != nil
                    && fields["ppg_sample_count"]?.intValue == PpgHr.sampleRateHz
            case 16:
                return fields["ecg_record"] != nil
            default:
                return false
            }
        }
    }

    private struct HistoryRecord {
        let index: Int?
        let version: Int?
        let unix: Int?
        let hint: Whoop5HistoryHint?
        let losses: [StrapHistoryCursor.ReplayKey]
    }

    private func captureInterruptedHistory(except markerSource: CBUUID?, disconnecting: Bool) {
        // The marker's own assembler has already read ahead to the next chunk.
        for (uuid, assembler) in reassemblers where uuid != markerSource {
            guard let prefix = assembler.pendingHistory else { continue }
            let fragment = StrapHistoryCursor.Fragment(prefix)
            if !disconnecting && (markerSource != nil || prefix.type == nil) {
                // A marker on another channel doesn't end this packet. Hold
                // trim on disk while the rest of the notification arrives.
                guard pendingHeaders[uuid] == nil else { continue }
                if offload == nil { noteHistoryActivity() }
                let key = StrapHistoryCursor.ReplayKey.pendingHeader(UUID(), fragment)
                pendingHeaders[uuid] = key
                offloadChunkFrames.append(HistoryFrame(losses: [key]))
                continue
            }
            if offload == nil { noteHistoryActivity() }
            reassemblers[uuid] = nil
            let losses = fragment.map { [StrapHistoryCursor.ReplayKey.fragment($0)] } ?? []
            resolveHeader(from: uuid, replacingWith: losses.isEmpty ? nil : losses)
            offloadChunkFrames.append(HistoryFrame(losses: losses))
        }
    }

    // Only a verified non-history packet can retire a header without replacing
    // it. A broken packet with no usable evidence leaves a permanent hold.
    private func resolveHeader(from uuid: CBUUID, replacingWith losses: [StrapHistoryCursor.ReplayKey]?) {
        guard let key = pendingHeaders.removeValue(forKey: uuid), let id = historyPeripheralID else { return }
        pendingHistoryWrite = Task { @MainActor [weak self, pendingHistoryWrite] in
            await pendingHistoryWrite?.value
            guard let self, var cursor = self.historyCursors[id],
                  cursor.damagedRecords.remove(key) != nil else { return }
            if let losses {
                cursor.damagedRecords.formUnion(losses)
            } else if !cursor.unidentifiedLoss {
                cursor.unidentifiedLoss = true
                self.reportUnidentifiedLoss()
            }
            let store = await self.historyStore?()
            guard store != nil || (self.historyStore == nil && self.testWriteFrame != nil) else {
                self.cursorUnavailable()
                return
            }
            do {
                try await store?.saveStrapHistoryCursor(cursor)
                self.historyCursors[id] = cursor
            } catch {
                self.cursorUnavailable()
            }
        }
    }

    private func finishDiscardedRun(from uuid: CBUUID) {
        guard let bytes = discardedBytes.removeValue(forKey: uuid) else { return }
        noteHistoryLoss(bytes, from: uuid)
    }

    private func noteHistoryLoss(_ bytes: [UInt8], from uuid: CBUUID, prefix: Reassembler.HistoryPrefix? = nil) {
        let hint = Whoop5HistoryHint(bytes)
        guard pendingHeaders[uuid] != nil || Whoop5HistoryHint.resemblesHistory(bytes) || hint != nil ||
              offload?.chunkStarted == true || !offloadChunkFrames.isEmpty else { return }
        noteHistoryActivity()
        let losses = hint.map { StrapHistoryCursor.ReplayKey.damaged($0, prefix: prefix) } ?? []
        resolveHeader(from: uuid, replacingWith: losses.isEmpty ? nil : losses)
        offloadChunkFrames.append(HistoryFrame(losses: losses))
    }

    private func historyRecords(in streams: Streams, conflictingSummaries: IndexSet) -> [HistoryRecord] {
        struct Key: Hashable {
            let version: Int
            let index: Int?
            let unix: Int?
        }
        var decoded = Set<Key>()
        for sample in streams.v18Aux {
            if let index = sample.recordIndex, conflictingSummaries.contains(index) { continue }
            decoded.insert(Key(version: 18, index: sample.recordIndex, unix: sample.ts))
        }
        for sample in streams.ppgWaveform {
            decoded.insert(Key(version: 26, index: sample.recordIndex, unix: sample.ts))
        }
        for sample in streams.ecgWaveform {
            decoded.insert(Key(version: 16, index: sample.sequence, unix: sample.ts))
        }

        return offloadChunkFrames.map { input in
            guard let frame = input.frame, let version = input.version else {
                return HistoryRecord(index: nil, version: nil, unix: nil, hint: nil, losses: input.losses)
            }
            let index = frame.parsed[version == 16 ? "ecg_sequence" : V18AuxSlot.recordIndex.decoderKey]?.intValue
            let ts = frame.parsed["unix"]?.intValue
            let extracted: Bool
            if let hint = input.hint {
                extracted = input.completeLayout && hint.version == version && hint.index == index && hint.unix == ts
                    && decoded.contains(Key(version: version, index: index, unix: ts))
            } else {
                extracted = false
            }
            return HistoryRecord(index: index, version: version, unix: extracted ? ts : nil, hint: input.hint, losses: [])
        }
    }

    private func loadHistoryCursor(_ id: String, store: WhoopStore?) async throws -> StrapHistoryCursor {
        if let cursor = historyCursors[id] { return cursor }
        let deviceId = StrapProtocolAdapter.storeDeviceId(for: .whoop5)
        var stored = try await store?.strapHistoryCursor(deviceId: deviceId, peripheralId: id)
            ?? StrapHistoryCursor(deviceId: deviceId, peripheralId: id)
        if let cursor = historyCursors[id] { return cursor }
        if stored.awaitingHeader {
            // The old connection's assembler cannot be resumed after a relaunch.
            stored.abandonPendingHeaders()
            if stored.unidentifiedLoss { reportUnidentifiedLoss() }
        }
        return stored
    }

    private func reportUnidentifiedLoss() {
        record(.unidentifiedLoss)
        log("A damaged history record could not be identified. No history cleared.")
    }

    private func cursorUnavailable() {
        record(.cursorUnavailable)
        log("Could not check strap download progress. Not clearing strap history.")
    }

    private func automaticHistoryCheck() async {
        guard !passiveCoexistMode else { return }
        let generation = historyGeneration
        if detectedFamily == .whoop5, let id = historyPeripheralID, historyCursors[id] == nil,
           let historyStore {
            guard let store = await historyStore() else { cursorUnavailable(); return }
            do {
                let cursor = try await loadHistoryCursor(id, store: store)
                guard historyGeneration == generation, historyPeripheralID == id,
                      detectedFamily == .whoop5, isReadyForCommands else { return }
                if historyCursors[id] == nil { historyCursors[id] = cursor }
            } catch {
                cursorUnavailable()
                return
            }
        }
        triggerHistoricalOffload(periodic: true)
    }

    // Report newly exposed gaps on either side without logging the same gap on
    // every companion download. Only the actual confirmed ranges authorize trim.
    private func checkHistoryGaps(_ records: [HistoryRecord], after cursor: StrapHistoryCursor,
                                  confirmed: IndexSet) -> Bool {
        let ranges = confirmed.rangeView
        guard ranges.count > 1 else { return true }
        var times: [Int: Int] = [:]
        if let last = cursor.confirmed.last {
            times[last] = cursor.expectedUnix.map { $0 - 1 }
        }
        for reading in records {
            guard let index = reading.index, let unix = reading.unix else { continue }
            times[index] = unix
        }
        for (left, right) in zip(ranges, ranges.dropFirst()) {
            if cursor.confirmed.contains(left.upperBound - 1), cursor.confirmed.contains(right.lowerBound) { continue }
            let missing = right.lowerBound - left.upperBound
            record(.gap(missingRecords: missing, expectedUnix: times[left.upperBound - 1].map { $0 + 1 },
                        resumedUnix: times[right.lowerBound]))
            log("Strap history skipped \(missing) records.")
        }
        return false
    }

    private func persistHistory(_ streams: Streams, records: [HistoryRecord], family: DeviceFamily,
                                peripheralID: String?, receivedAt: Int, direct: Bool) async -> (Bool, Bool) {
        func saveReadings() async -> Bool {
            guard !streams.isEmpty else { return false }
            return await onHistoricalChunk?(streams, (family, receivedAt, peripheralID)) == true
        }
        guard family == .whoop5, !records.isEmpty else { return (await saveReadings(), true) }
        let store = await historyStore?()
        guard let id = peripheralID, store != nil || (historyStore == nil && testWriteFrame != nil) else {
            cursorUnavailable()
            return (await saveReadings(), false)
        }
        let previous: StrapHistoryCursor
        var pending: StrapHistoryCursor
        do {
            previous = try await loadHistoryCursor(id, store: store)
            pending = previous
            // Reserve every layout before insertion. A crash, failed save or
            // different kind of reading at the same index cannot retire it.
            for reading in records {
                if let version = reading.version {
                    if Whoop5HistoryHint.lengths[version] == nil {
                        pending.unsupportedVersion = version
                    } else if let index = reading.index {
                        pending.reserve(index: index, version: version)
                    } else {
                        pending.unidentifiedLoss = true
                    }
                } else if !reading.losses.isEmpty {
                    pending.damagedRecords.formUnion(reading.losses)
                } else {
                    pending.unidentifiedLoss = true
                }
            }
            if let version = pending.unsupportedVersion, version != previous.unsupportedVersion {
                record(.unsupported(version: version))
                log("Unsupported strap history format (\(version)). Keeping the other readings.")
            }
            if pending.unidentifiedLoss && !previous.unidentifiedLoss {
                reportUnidentifiedLoss()
            }
            historyCursors[id] = pending
            try await store?.saveStrapHistoryCursor(pending)
        } catch {
            cursorUnavailable()
            return (await saveReadings(), false)
        }

        guard await saveReadings() else { return (false, false) }
        var updated = pending
        for reading in records {
            if reading.unix != nil, let saved = reading.hint {
                updated.confirm(saved)
            }
        }
        do {
            if updated != pending { try await store?.saveStrapHistoryCursor(updated) }
            historyCursors[id] = updated
        } catch {
            cursorUnavailable()
            return (true, false)
        }
        let continuous = checkHistoryGaps(records, after: previous, confirmed: updated.confirmed)
        let complete = continuous && records.allSatisfy { $0.unix != nil }
        return (true, complete && (!direct || updated.canTrim))
    }

    private func saveHistoryChunk(at wallNow: Int, markerFrom source: CBUUID? = nil,
                                  disconnecting: Bool = false,
                                  end: (frame: [UInt8], unix: UInt32, trim: UInt32)? = nil) {
        for uuid in discardedBytes.keys { finishDiscardedRun(from: uuid) }
        captureInterruptedHistory(except: source, disconnecting: disconnecting)
        defer { offloadChunkFrames.removeAll(keepingCapacity: true) }
        // A new chunk or disconnect can arrive without the previous HISTORY_END.
        guard let session = offload, session.chunkStarted || end != nil || !offloadChunkFrames.isEmpty else { return }
        let family = detectedFamily
        let started = session.chunkStarted
        session.chunkStarted = false
        // Deduplicate records before extraction flattens their beat arrays.
        // Keep the first observation, but a conflict still needs a clean retry.
        var summaries: [Int: HistoryFrame] = [:]
        var seconds = Set<Int>()
        var conflicts = IndexSet()
        var duplicates = 0
        let frames = offloadChunkFrames.compactMap { input -> ParsedFrame? in
            guard let frame = input.frame, frame.ok, family == .whoop4 || input.completeLayout else { return nil }
            if let hint = input.hint, hint.version == 18 {
                if let first = summaries[hint.index] {
                    if first == input { duplicates += 1 } else { conflicts.insert(hint.index) }
                    return nil
                }
                guard seconds.insert(hint.unix).inserted else {
                    conflicts.insert(hint.index)
                    return nil
                }
                summaries[hint.index] = input
            }
            return frame
        }
        if duplicates > 0 || !conflicts.isEmpty {
            record(.repeatedRecords(duplicates: duplicates, conflicts: conflicts.count))
        }
        let streams = extractHistoricalStreams(frames, deviceClockRef: wallNow, wallClockRef: wallNow, family: family)
        let frameCount = offloadChunkFrames.count
        let damaged = frameCount - frames.count - duplicates
        // Keep usable rows from a partial 4.0 decode, but never acknowledge the batch.
        let completeRecords = family != .whoop4 || !session.direct ||
            (offloadChunkFrames.allSatisfy(\.completeWhoop4Layout) &&
             !reassemblers.contains { $0.key != source && $0.value.hasPendingWhoop4History })
        let intact = started && damaged == 0 && streams.droppedImplausible == 0 && completeRecords
        let peripheralID = historyPeripheralID
        let records = family == .whoop5 ? historyRecords(in: streams, conflictingSummaries: conflicts) : []
        session.pendingWrites += 1
        let previous = pendingHistoryWrite
        pendingHistoryWrite = Task { @MainActor [weak self] in
            await previous?.value
            defer { session.pendingWrites -= 1 }
            guard let self else { return }
            // A reconnect can change the active strap while an earlier write is still queued.
            let (saved, continuous) = await self.persistHistory(
                streams, records: records, family: family, peripheralID: peripheralID,
                receivedAt: wallNow, direct: session.direct
            )
            guard !streams.isEmpty else {
                session.incomplete = true
                self.record(.emptyChunk)
                self.log("History chunk had no usable readings. Not trimming strap history.")
                return
            }
            guard saved else {
                session.incomplete = true
                self.record(.saveFailed(frames: frameCount))
                self.log("Chunk persist failed — NOT acking strap so no data is trimmed.")
                return
            }
            guard let end, intact, continuous else {
                session.incomplete = true
                self.record(.partialSave(frames: frameCount, damaged: damaged, rejectedTimes: streams.droppedImplausible,
                                         sawStart: started, sawEnd: end != nil))
                self.log("Saved available readings from an incomplete history chunk without trimming.")
                return
            }
            session.savedChunks += 1
            guard self.offload === session, self.detectedFamily == family, self.historyPeripheralID == peripheralID else { return }
            self.state = .offLoading(chunks: session.savedChunks)
            if !session.canTrim {
                self.log("Chunk #\(session.savedChunks) passively captured (no trim — hr=\(streams.hr.count), rr=\(streams.rr.count)).")
            } else if !session.incomplete, !self.passiveCoexistMode, self.hasConfirmedFamily, self.isReadyForCommands,
                      let ack = StrapProtocolAdapter.historicalAckFrame(
                historyEndFrame: end.frame, seq: self.nextSeq(), family: family
            ), self.writeCommandFrame(ack) {
                self.log("Chunk #\(session.savedChunks) saved & acked (trim=\(end.trim), unix=\(end.unix), hr=\(streams.hr.count), rr=\(streams.rr.count)).")
            }
        }
    }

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
        let pending = reassembler.pendingHistory
        for (position, output) in reassembler.feedReportingLoss(bytes).enumerated() {
            let frame: [UInt8]
            switch output {
            case .discarded(let lost):
                if family == .whoop5 {
                    // One byte beyond the cap distinguishes overflow from a full-size frame.
                    let room = Reassembler.maxFrameBytes + 1 - (discardedBytes[uuid]?.count ?? 0)
                    discardedBytes[uuid, default: []].append(contentsOf: lost.prefix(room))
                } else if offload?.direct == true {
                    offload?.incomplete = true
                }
                continue
            case .frame(let bytes):
                lastFrameAt = clockNow()
                finishDiscardedRun(from: uuid)
                frame = bytes
            }
            let parsed = parseFrame(frame, family: family)
            if !parsed.ok {
                if family == .whoop5 {
                    noteHistoryLoss(frame, from: uuid, prefix: position == 0 ? pending : nil)
                } else if offload != nil {
                    offloadChunkFrames.append(HistoryFrame())
                }
                continue
            }
            if parsed.typeName == "HISTORICAL_DATA" ||
                (family == .whoop5 && parsed.typeName == "HISTORICAL_IMU_DATA_STREAM") {
                noteHistoryActivity()
                let hint = family == .whoop5 ? Whoop5HistoryHint(frame) : nil
                resolveHeader(from: uuid, replacingWith: hint.map { [.record($0, .whole)] })
                offloadChunkFrames.append(HistoryFrame(frame: parsed, hint: hint))
                continue
            }
            resolveHeader(from: uuid, replacingWith: [])

            if parsed.typeName == "METADATA" {
                switch classifyHistoricalMeta(parsed) {
                case .start:
                    saveHistoryChunk(at: wallNow, markerFrom: uuid)
                    noteHistoryActivity()
                    offload?.chunkStarted = true
                    state = .offLoading(chunks: offload?.savedChunks ?? 0)
                    log("\(StrapProtocolAdapter.shortModelLabel(for: family)) HISTORY_START received.")
                case .end(let unix, let trim):
                    noteHistoryActivity()
                    // The eight trim bytes must precede the four-byte checksum.
                    let hasTrim = family == .whoop4 || frame.count >= 33
                    saveHistoryChunk(at: wallNow, markerFrom: uuid, end: hasTrim ? (frame, unix, trim) : nil)
                case .complete:
                    saveHistoryChunk(at: wallNow, markerFrom: uuid)
                    let finished = offload
                    let peripheralID = historyPeripheralID
                    offload = nil
                    if pendingHeaders.keys.contains(where: { reassemblers[$0]?.pendingHistory?.type != nil }) {
                        noteHistoryActivity()
                    }
                    state = .connected
                    pendingHistoryWrite = Task { @MainActor [weak self, pendingHistoryWrite] in
                        await pendingHistoryWrite?.value
                        guard let self, self.detectedFamily == family, self.historyPeripheralID == peripheralID else { return }
                        let totalChunks = finished?.savedChunks ?? 0
                        if finished?.incomplete == true {
                            self.record(.incomplete(completeChunks: totalChunks))
                            self.log("History download incomplete. Some readings may be missing.")
                        } else if totalChunks > 0 {
                            self.record(.complete(chunks: totalChunks))
                            self.lastOffloadAt = self.clockNow()
                            self.log("\(StrapProtocolAdapter.shortModelLabel(for: family)) HISTORY_COMPLETE (\(totalChunks) chunks).")
                        }
                    }
                    // Rescoring waits for pending history, so run it outside the write queue.
                    Task { @MainActor [weak self, pendingHistoryWrite] in
                        await pendingHistoryWrite?.value
                        guard let self, self.detectedFamily == family, self.historyPeripheralID == peripheralID else { return }
                        await self.onOffloadComplete?(finished?.savedChunks ?? 0, finished?.sync ?? .full)
                    }
                case .other:
                    break
                }
                continue
            }

            // Live REALTIME_DATA / EVENT / COMMAND_RESPONSE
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
        if let prefix = reassembler.pendingHistory {
            lastFrameAt = clockNow()
            // A split live packet also starts with an eight-byte envelope.
            if prefix.type == 47 || prefix.type == 52 { noteHistoryActivity() }
            // Another channel may already have ended its chunk. Persist the
            // identity as soon as it arrives, even if iOS never reports a disconnect.
            if case let .pendingHeader(id, nil)? = pendingHeaders[uuid],
               let fragment = StrapHistoryCursor.Fragment(prefix) {
                let identified = StrapHistoryCursor.ReplayKey.pendingHeader(id, fragment)
                resolveHeader(from: uuid, replacingWith: [identified])
                pendingHeaders[uuid] = identified
            }
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension Whoop5BLEClient: CBCentralManagerDelegate {
    // The central uses the main queue. Handle callbacks inline so a link reset
    // cannot overtake a notification, or leave a retry waiting for another turn.
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            self.updateCentralState(central.state)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        MainActor.assumeIsolated {
            if let p = restored.first {
                self.record(.restored)
                self.log("Restored background Bluetooth state.")
                self.peripheral = p
                p.delegate = self
                self.resumeConnectionIfNeeded()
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
        MainActor.assumeIsolated {
            guard self.state == .scanning else { return }
            if let fam = StrapProtocolAdapter.detectFamily(
                advertisedServiceUUIDStrings: advServiceStrings,
                peripheralName: periphName
            ) {
                self.applyDetectedFamily(fam, confirmed: !advServiceStrings.isEmpty)
                self.log("Discovered \(StrapProtocolAdapter.displayName(for: fam)) (RSSI \(RSSI)).")
            } else {
                self.log("Discovered strap (RSSI \(RSSI)).")
            }
            self.connect(peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            guard self.peripheral === peripheral, self.state == .connecting else { return }
            self.log("Connected to strap. Discovering services…")
            self.discoverServices(on: peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard self.peripheral === peripheral else { return }
            self.record(.connectionFailed)
            self.log("Failed to connect: \(error?.localizedDescription ?? "unknown error")")
            self.retryConnection(to: peripheral, isReconnecting: false)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?
    ) {
        MainActor.assumeIsolated {
            guard self.peripheral === peripheral else { return }
            self.log("Disconnected\(error.map { ": \($0.localizedDescription)" } ?? "").")
            self.retryConnection(to: peripheral, isReconnecting: isReconnecting)
        }
    }

    private func retryConnection(to target: CBPeripheral, isReconnecting: Bool) {
        guard let central else { return }
        guard central.state == .poweredOn else {
            updateCentralState(central.state)
            return
        }
        handleLinkLoss(isReconnecting: isReconnecting) { options in
            central.connect(target, options: options)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension Whoop5BLEClient: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard self.peripheral === peripheral else { return }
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
        MainActor.assumeIsolated {
            guard self.peripheral === peripheral else { return }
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
                    self.log("Writing 5.0 / MG CLIENT_HELLO (fd4b0002) with response…")
                    peripheral.writeValue(Data(hello), for: writeChar, type: .withResponse)
                } else {
                    // WHOOP 4.0: send a confirmed GET_BATTERY_LEVEL write on 61080002 first so iOS completes
                    // Just-Works bonding before completeHandshake subscribes and arms commands.
                    self.log("Writing 4.0 initial confirmed probe (61080002) with response…")
                    let bondProbe = StrapProtocolAdapter.commandFrame(cmd: 26, seq: self.nextSeq(), payload: [0x00], family: .whoop4)
                    peripheral.writeValue(Data(bondProbe), for: writeChar, type: .withResponse)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard self.peripheral === peripheral else { return }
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

        MainActor.assumeIsolated {
            guard self.peripheral === peripheral else { return }
            switch uuid {
            case Self.heartRateCharUUID:
                guard let m = StandardHeartRate.parse(bytes) else { return }
                let now = self.clockNow()
                self.lastFrameAt = now
                let nowTs = Int(now.timeIntervalSince1970)
                self.skinContact = m.contact
                // Family-aware R-R decoding: 4.0 uses standard BLE 1/1024s (m.rr), 5.0 uses raw ms (m.rrRawTicks).
                let rrMs = StrapProtocolAdapter.decodeStandardRRMilliseconds(
                    rrConvertedMs: m.rr,
                    rrRawTicks: m.rrRawTicks,
                    family: self.detectedFamily
                )
                if m.hr >= 30, m.hr <= 230, m.contact != .supportedNotDetected {
                    self.liveHeartRate = m.hr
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

    #if DEBUG && targetEnvironment(simulator)
    func applyPreviewMock(bpm: Int) {
        state = .connected
        detectedFamily = .whoop5
        hasConfirmedFamily = true
        firmwareVersion = "50.35.4.0"
        serialNumber = "W5-PREVIEW-01"
        batteryPct = 59
        liveHeartRate = bpm
        lastFrameAt = Date()
        lastOffloadAt = Date().addingTimeInterval(-600)
        bondingHint = nil
    }
    #endif
}
