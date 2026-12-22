import Foundation
import Combine
import BackgroundTasks
import UIKit
import WhoopProtocol
import WhoopStore
import StrandAnalytics

enum LaunchSetup: Equatable {
    case walkthrough(showCalorieReview: Bool)
    case calorieReview

    private static let walkthroughKey = "wbs.hasCompletedOnboarding.v1"
    private static let reviewBuildKey = "wbs.lastCalorieReviewBuild"
    private static let currentBuild: String = {
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String, !build.isEmpty else {
            preconditionFailure("RelaySync requires a build number for launch setup.")
        }
        return build
    }()

    static func pending(in defaults: UserDefaults, build: String = currentBuild) -> Self? {
        let needsReview = defaults.string(forKey: reviewBuildKey) != build
        guard defaults.bool(forKey: walkthroughKey) else {
            return .walkthrough(showCalorieReview: needsReview)
        }
        return needsReview ? .calorieReview : nil
    }

    // A background Bluetooth launch must not consume the invitation.
    func reviewPresented(in defaults: UserDefaults, build: String = currentBuild) -> Self? {
        defaults.set(build, forKey: Self.reviewBuildKey)
        return self == .calorieReview ? nil : .walkthrough(showCalorieReview: false)
    }

    static func completeWalkthrough(in defaults: UserDefaults) {
        defaults.set(true, forKey: walkthroughKey)
    }
}

/// Orchestrates the live pipeline:
/// `Whoop5BLEClient` → `WhoopStore` (SQLite) → `StrandAnalytics` (`AnalyticsEngine.analyzeDay`) → `HealthKitWriter`.
///
/// Designed for **continuous live sync**, not once-a-day:
/// - Buffers live 1 Hz `0x2A37` HR + WHOOP 5.0 ms R-R intervals and flushes to SQLite + Apple Health
///   every `liveSyncIntervalSeconds` (default 60s — configurable 1m / 5m / 15m).
/// - Runs `AnalyticsEngine.analyzeDay` + full Apple Health writeback (sleep stages, overnight RHR/HRV/SpO₂/resp,
///   workouts) after full offloads. Extra step refreshes skip the multi-day rescore.
@MainActor
final class SyncCoordinator: ObservableObject {

    enum LiveCadence: Int, CaseIterable, Identifiable {
        case oneMinute = 60
        case fiveMinutes = 300
        case fifteenMinutes = 900

        var id: Int { rawValue }
        var label: String {
            switch self {
            case .oneMinute: return "1 min"
            case .fiveMinutes: return "5 min"
            case .fifteenMinutes: return "15 min"
            }
        }
    }

    enum HRVExportMode: String, CaseIterable, Identifiable {
        case rmssd
        case sdnn

        var id: String { rawValue }
        var label: String {
            switch self {
            case .rmssd: return "RMSSD (WHOOP)"
            case .sdnn: return "SDNN (Watch)"
            }
        }
        var shortLabel: String {
            switch self {
            case .rmssd: return "RMSSD"
            case .sdnn: return "SDNN"
            }
        }
    }

    var activeFamily: DeviceFamily { ble.detectedFamily }
    var activeDeviceId: String { StrapProtocolAdapter.storeDeviceId(for: activeFamily) }
    var activeComputedDeviceId: String { StrapProtocolAdapter.computedDeviceId(for: activeFamily) }

    static let liveSyncTaskId = (Bundle.main.bundleIdentifier ?? "com.relaysync.app") + ".livesync"
    static let rescoreTaskId = (Bundle.main.bundleIdentifier ?? "com.relaysync.app") + ".rescore"

    let ble: Whoop5BLEClient
    let health: HealthKitWriter
    let alarm: SmartAlarmController
    let monitor = StrapMonitor()

    @Published var liveCadence: LiveCadence = .oneMinute {
        didSet {
            UserDefaults.standard.set(liveCadence.rawValue, forKey: "wbs.liveCadence")
            restartLiveFlushTimer()
        }
    }
    @Published var hrvExportMode: HRVExportMode = .rmssd {
        didSet {
            UserDefaults.standard.set(hrvExportMode.rawValue, forKey: "wbs.hrvExportMode")
        }
    }
    var exportHrvAsRmssd: Bool { hrvExportMode == .rmssd }
    @Published private(set) var lastShortcutExportAt: Date?
    @Published private(set) var lastShortcutExportSummary: String = "No export yet"
    @Published private(set) var lastShortcutExportError: String?
    @Published var includeSpo2: Bool = true {
        didSet {
            UserDefaults.standard.set(includeSpo2, forKey: "wbs.includeSpo2")
        }
    }
    @Published var includeWorkouts: Bool = false {
        didSet {
            UserDefaults.standard.set(includeWorkouts, forKey: "wbs.includeWorkouts")
        }
    }
    @Published var includeSleep: Bool = true {
        didSet {
            UserDefaults.standard.set(includeSleep, forKey: "wbs.includeSleep")
        }
    }
    @Published var deepSleepHrvOnly: Bool {
        didSet {
            guard oldValue != deepSleepHrvOnly else { return }
            UserDefaults.standard.set(deepSleepHrvOnly, forKey: "wbs.deepSleepHrvOnly")
            health.invalidateHRVFilter()
        }
    }
    // The old coexistence preference predates explicit consent to clearing downloads.
    private static let directHistoryKey = "wbs.directHistoryConfirmed"
    var preserveStrapHistory: Bool {
        get { ble.passiveCoexistMode }
        set {
            ble.setCompanionMode(newValue)
            UserDefaults.standard.set(!newValue, forKey: Self.directHistoryKey)
        }
    }
    private(set) var launchSetup: LaunchSetup?
    private var isPreviewMockMode = false

    func calorieReviewPresented() {
        guard !isPreviewMockMode else { return }
        launchSetup = launchSetup?.reviewPresented(in: .standard)
    }

    func completeLaunchSetup() {
        if !isPreviewMockMode {
            LaunchSetup.completeWalkthrough(in: .standard)
        }
        launchSetup = nil
    }

    // Latest live + scored metrics for the dashboard
    @Published private(set) var rollingRmssdMs: Double?
    @Published private(set) var rollingSdnnMs: Double?
    @Published private(set) var overnightRMSSDMs: Double?
    @Published private(set) var liveHRHistory: [Int] = []
    @Published private var dashboardDays: [DailyMetric] = []
    private var incompleteNight: String?
    var dashboardDaily: Spo2Scoring.DashboardDaily {
        Spo2Scoring.resolveDashboardDaily(days: dashboardDays, today: HealthKitWriter.dayString(Date()),
                                         incompleteNight: incompleteNight)
    }
    @Published private(set) var isSyncing = false
    @Published private(set) var diagHR24h: Int = 0
    @Published private(set) var diagRR24h: Int = 0
    @Published private(set) var diagSleeps48h: Int = 0
    @Published private(set) var logs: [String] = []
    @Published private var storageError: String?
    var syncError: String? { storageError ?? health.lastError }

    private var store: WhoopStore?
    private var openingStore: Task<Void, Never>?
    private let transferLog: HistoryTransferLog
    private var pendingTransferLog: Task<Void, Never>?
    private var dbURL: URL?
    private var liveBuffers: [String: Streams] = [:]
    private var pendingLive: [(deviceId: String, streams: Streams)] = []
    private var liveSave: Task<Bool, Never>?
    private var resumingSync = false
    private var rollingRRWindow: [Double] = []
    private var lastLiveHRSecond: Int?
    private var lastStandardRRSecond: Int?
    private var liveFlushTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    #if DEBUG && targetEnvironment(simulator)
    private var previewMockTimer: Timer?
    #endif

    convenience init() {
        let ble = Whoop5BLEClient()
        let health = HealthKitWriter(deviceId: StrapProtocolAdapter.storeDeviceId(for: ble.detectedFamily))
        self.init(ble: ble, health: health, store: nil)
    }

    init(ble: Whoop5BLEClient, health: HealthKitWriter, store: WhoopStore?, transferLog: HistoryTransferLog = .shared) {
        self.ble = ble
        self.health = health
        self.store = store
        self.transferLog = transferLog
        ble.setCompanionMode((UserDefaults.standard.object(forKey: Self.directHistoryKey) as? Bool) != true)
        // Initialize the preference without treating a relaunch as a change to the sleep filter.
        let hrvKey = "wbs.deepSleepHrvOnly"
        if UserDefaults.standard.object(forKey: hrvKey) == nil {
            UserDefaults.standard.set(UserDefaults.standard.string(forKey: "wbs.hrvExportMode") == "sdnn", forKey: hrvKey)
        }
        deepSleepHrvOnly = UserDefaults.standard.bool(forKey: hrvKey)
        self.alarm = SmartAlarmController(ble: ble)

        if let savedMode = UserDefaults.standard.string(forKey: "wbs.hrvExportMode"),
           let mode = HRVExportMode(rawValue: savedMode) {
            hrvExportMode = mode
        } else {
            hrvExportMode = .rmssd
        }
        let savedCadence = UserDefaults.standard.integer(forKey: "wbs.liveCadence")
        if let c = LiveCadence(rawValue: savedCadence) {
            liveCadence = c
        }
        if UserDefaults.standard.object(forKey: "wbs.includeSpo2") == nil {
            UserDefaults.standard.set(true, forKey: "wbs.includeSpo2")
        }
        includeSpo2 = UserDefaults.standard.bool(forKey: "wbs.includeSpo2")
        includeWorkouts = UserDefaults.standard.bool(forKey: "wbs.includeWorkouts")
        if UserDefaults.standard.object(forKey: "wbs.includeSleep") == nil {
            UserDefaults.standard.set(true, forKey: "wbs.includeSleep")
        }
        includeSleep = UserDefaults.standard.bool(forKey: "wbs.includeSleep")
        launchSetup = LaunchSetup.pending(in: .standard)

        // Forward nested ObservableObject changes so SwiftUI updates on 1 Hz HR, alarms, monitor & HealthKit writes.
        ble.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        ble.$batteryPct
            .compactMap { $0 }
            .sink { [weak self] pct in
                self?.monitor.handleBatteryUpdate(pct)
                self?.pushWidgetSnapshot()
            }
            .store(in: &cancellables)
        health.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        alarm.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.pushWidgetSnapshot()
            }
            .store(in: &cancellables)
        monitor.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        alarm.onLog = { [weak self] msg in
            self?.appendLog(msg)
        }

        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-PREVIEW_MOCK") {
            isPreviewMockMode = true
            launchSetup = ProcessInfo.processInfo.arguments.contains("-PREVIEW_ONBOARDING")
                ? .walkthrough(showCalorieReview: true) : nil
            startPreviewMockMode()
            return
        }
        #endif
        wireBLECallbacks()
        NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in await self?.resumeSync(afterUnlock: true) }
            }
            .store(in: &cancellables)
        if store == nil {
            ble.record(.launch)
            openingStore = Task { await openStore() }
            Task { await startSync() }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private func startPreviewMockMode() {
        ble.applyPreviewMock(bpm: 64)
        health.setActiveDeviceId(activeDeviceId)
        health.applyPreviewMock()
        alarm.applyPreviewMock()
        rollingRmssdMs = 40
        rollingSdnnMs = 44
        overnightRMSSDMs = 34.2
        liveHRHistory = [62, 63, 61, 60, 62, 65, 67, 66, 64, 63, 61, 60, 59, 60, 62, 64, 68, 71, 69, 66, 65, 63, 62, 64, 65, 63, 62, 64, 66, 65, 64]
        diagHR24h = 84_120
        diagRR24h = 89_450
        dashboardDays = [DailyMetric(
            day: HealthKitWriter.dayString(Date()),
            totalSleepMin: 449,
            efficiency: 0.94,
            deepMin: 88,
            remMin: 104,
            lightMin: 257,
            disturbances: 4,
            restingHr: 66,
            avgHrv: 40,
            recovery: 66,
            strain: 6.2,
            exerciseCount: 0,
            spo2Pct: 96.9,
            skinTempDevC: 0.1,
            respRateBpm: 13.8,
            steps: 2627,
            activeKcalEst: 412,
            avgSdnn: 44,
            skinTempC: 34.28
        )]
        appendLog("Preview mock mode active (live 1 Hz simulated stream).")
        previewMockTimer = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let prev = self.liveHRHistory.last ?? 64
                let delta = Int.random(in: -2...2)
                let next = min(76, max(56, prev + delta))
                self.liveHRHistory.append(next)
                if self.liveHRHistory.count > 36 {
                    self.liveHRHistory.removeFirst(self.liveHRHistory.count - 36)
                }
                self.ble.applyPreviewMock(bpm: next)
            }
        }
    }
    #endif

    // MARK: - Bootstrap

    private func openStore() async {
        do {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            if health.syncRoute == .shortcuts {
                do {
                    _ = try ShortcutHealthExporter.seedInitialFileIfNeeded(
                        directory: docs, family: activeFamily, exportHrvAsRmssd: exportHrvAsRmssd
                    )
                } catch {
                    lastShortcutExportError = "Could not prepare Shortcuts: \(error.localizedDescription)"
                }
            }
            let dbURL = docs.appendingPathComponent("whoop_bevel_sync.sqlite")
            self.dbURL = dbURL
            let s = try await WhoopStore(path: dbURL.path)
            try await s.upsertDevice(
                id: activeDeviceId,
                mac: nil,
                name: StrapProtocolAdapter.shortModelLabel(for: activeFamily)
            )
            self.store = s
            storageError = nil
            ble.record(.storeReady)
            appendLog("Opened local data store.")
        } catch {
            ble.record(.storeUnavailable)
            storageError = "RelaySync couldn't open local storage. Unlock your iPhone and try syncing again."
            appendLog("Failed to open SQLite store: \(error.localizedDescription)")
        }
    }

    private func startSync() async {
        await openingStore?.value
        openingStore = nil
        guard store != nil else { return }
        if !UserDefaults.standard.bool(forKey: "wbs.spo2BackfillMigrated.v1") {
            await rescoreAndSyncFull(days: 7)
            UserDefaults.standard.set(true, forKey: "wbs.spo2BackfillMigrated.v1")
        } else {
            await loadLatestDaily()
            if health.syncRoute == .shortcuts {
                await exportForShortcuts(trigger: .appLaunch)
            } else if health.needsBackfill {
                await resumeSync()
            }
        }
        restartLiveFlushTimer()
        ble.resumeConnectionIfNeeded()
    }

    func resumeSync(afterUnlock: Bool = false) async {
        guard !isPreviewMockMode, !resumingSync,
              !afterUnlock || health.needsUnlockRetry || storageError != nil else { return }
        resumingSync = true
        defer { resumingSync = false }
        health.resumeHealthAccess()
        let family = activeFamily
        await flushLiveToHealth()
        guard store != nil, storageError == nil, family == activeFamily else { return }
        let stale = health.lastFullWriteAt.map { Date().timeIntervalSince($0) > 15 * 60 } ?? true
        if health.needsBackfill || (!afterUnlock && stale) {
            await rescoreAndSyncFull(days: 3)
        }
    }

    private func wireBLECallbacks() {
        ble.onLog = { [weak self] msg in
            self?.appendLog(msg)
        }

        ble.onHistoryEvent = { [weak self] entry in
            guard let self else { return }
            let previous = self.pendingTransferLog
            self.pendingTransferLog = Task { @MainActor [weak self, transferLog = self.transferLog] in
                await previous?.value
                do {
                    try await transferLog.record(entry)
                } catch {
                    self?.appendLog("Could not save transfer diagnostics: \(error.localizedDescription)")
                }
            }
        }

        ble.onHandshaked = { [weak self] in
            self?.alarm.syncAlarmToStrap()
        }

        ble.onFamilyDetected = { [weak self] family in
            guard let self else { return }
            let devId = StrapProtocolAdapter.storeDeviceId(for: family)
            if devId != self.health.deviceId {
                self.dashboardDays = []
                self.incompleteNight = nil
                self.overnightRMSSDMs = nil
                self.liveHRHistory = []
                self.lastLiveHRSecond = nil
                self.lastStandardRRSecond = nil
                self.rollingRRWindow = []
                self.rollingRmssdMs = nil
                self.rollingSdnnMs = nil
            }
            self.health.setActiveDeviceId(devId)
            Task { @MainActor in
                if let store = self.store {
                    try? await store.upsertDevice(
                        id: devId,
                        mac: nil,
                        name: StrapProtocolAdapter.shortModelLabel(for: family)
                    )
                    await self.loadLatestDaily()
                }
            }
        }

        ble.onStandardHR = { [weak self] ts, bpm, rrMs, contact in
            guard let self else { return }
            let deviceId = self.activeDeviceId
            self.monitor.recordFreshSync()
            if bpm >= 30, bpm <= 230, contact != .supportedNotDetected {
                self.liveBuffers[deviceId, default: Streams()].hr.append(HRSample(ts: ts, bpm: bpm))
                self.recordLiveHRSample(ts: ts, bpm: bpm)
            }
            let rrChannel = StrapProtocolAdapter.standardHRSourceChannel(for: self.activeFamily)
            let validRRs = rrMs.filter { (300...2000).contains($0) }
            if !validRRs.isEmpty {
                self.lastStandardRRSecond = ts
            }
            for ms in validRRs {
                self.liveBuffers[deviceId, default: Streams()].rr.append(RRInterval(ts: ts, rrMs: ms, srcChannel: rrChannel))
                self.rollingRRWindow.append(Double(ms))
            }
            if self.rollingRRWindow.count > 120 {
                self.rollingRRWindow.removeFirst(self.rollingRRWindow.count - 120)
            }
            if self.rollingRRWindow.count >= HRVAnalyzer.minBeats {
                let res = HRVAnalyzer.analyze(rawRR: self.rollingRRWindow)
                self.rollingRmssdMs = res.rmssd
                self.rollingSdnnMs = res.sdnn
            }
        }

        ble.onLiveStreams = { [weak self] streams in
            guard let self else { return }
            if !streams.hr.isEmpty || !streams.rr.isEmpty {
                self.monitor.recordFreshSync()
            }
            if !streams.rr.isEmpty {
                for r in streams.rr where (300...2000).contains(r.rrMs) {
                    if let lastStd = self.lastStandardRRSecond, abs(r.ts - lastStd) <= 2 {
                        continue
                    }
                    self.rollingRRWindow.append(Double(r.rrMs))
                }
                if self.rollingRRWindow.count > 120 {
                    self.rollingRRWindow.removeFirst(self.rollingRRWindow.count - 120)
                }
                if self.rollingRRWindow.count >= HRVAnalyzer.minBeats {
                    let res = HRVAnalyzer.analyze(rawRR: self.rollingRRWindow)
                    self.rollingRmssdMs = res.rmssd
                    self.rollingSdnnMs = res.sdnn
                }
            }
            for sample in streams.hr {
                self.recordLiveHRSample(ts: sample.ts, bpm: sample.bpm)
            }
            if !streams.events.isEmpty {
                self.alarm.handleStrapEvents(streams.events)
            }
            self.pendingLive.append((self.activeDeviceId, streams))
            if self.pendingLive.count == 1 { self.savePendingLive() }
        }

        ble.historyStore = { [weak self] in await self?.readyStore() }
        ble.onHistoricalChunk = { [weak self] streams, source in
            guard let self else { return false }
            let deviceId = StrapProtocolAdapter.storeDeviceId(for: source.family)
            if source.family == .whoop4 {
                return await self.persistStreams(streams, deviceId: deviceId, source: .whoop4History)
            }
            guard let peripheralID = source.peripheralID else {
                self.appendLog("Could not identify the strap. Not clearing strap history.")
                return false
            }
            return await self.persistStreams(streams, deviceId: deviceId, source: .whoop5History(peripheralID))
        }

        ble.onOffloadComplete = { [weak self] chunks, sync in
            guard let self, let store = self.store else { return }
            if sync == .steps {
                let compId = self.activeComputedDeviceId
                _ = await self.health.writeLiveSteps(store: store)
                if compId == self.activeComputedDeviceId, self.health.energySetup?.walkingStart != nil {
                    _ = await self.health.writeLiveEnergy(store: store, computedDeviceId: compId)
                }
                return
            }
            self.appendLog("Updating measurements from available strap history (\(chunks) complete chunks).")
            await self.rescoreAndSyncFull(days: 3)
        }
    }

    // MARK: - Live Flush Timer

    private func recordLiveHRSample(ts: Int, bpm: Int) {
        guard (30...230).contains(bpm) else { return }
        if let lastTs = lastLiveHRSecond, ts <= lastTs, (lastTs - ts) <= 60 {
            return
        }
        lastLiveHRSecond = ts
        liveHRHistory.append(bpm)
        if liveHRHistory.count > 48 {
            liveHRHistory.removeFirst(liveHRHistory.count - 48)
        }
        alarm.ingestLiveTelemetry(
            now: Date(timeIntervalSince1970: TimeInterval(ts)),
            bpm: bpm,
            rmssdMs: rollingRmssdMs
        )
    }

    private func restartLiveFlushTimer() {
        liveFlushTimer?.invalidate()
        let interval = TimeInterval(liveCadence.rawValue)
        ble.liveStepInterval = interval
        liveFlushTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.flushLiveToHealth()
            }
        }
    }

    // Keep original packet boundaries: equal beats in one packet are not duplicate packets.
    @discardableResult
    private func savePendingLive() -> Task<Bool, Never> {
        if let liveSave { return liveSave }
        let task = Task { @MainActor in
            var saved = 0
            defer {
                pendingLive.removeFirst(saved)
                liveSave = nil
            }
            while saved < pendingLive.count {
                let batch = pendingLive[saved]
                guard await persistStreams(batch.streams, deviceId: batch.deviceId) else {
                    storageError = "Some readings are still in memory. Keep RelaySync open and try syncing again."
                    return false
                }
                saved += 1
            }
            if storageError != nil { storageError = nil }
            return true
        }
        liveSave = task
        return task
    }

    private func persistLiveBuffers() async -> Bool {
        for (deviceId, streams) in liveBuffers { pendingLive.append((deviceId, streams)) }
        liveBuffers.removeAll(keepingCapacity: true)
        let saved = pendingLive.isEmpty ? true : await savePendingLive().value
        // A stall check can queue a partial chunk on the same turn as a sync or export.
        await ble.waitForPendingHistory()
        return saved
    }

    /// Flush buffered 1 Hz HR & R-R intervals to SQLite, then push live HR, heartbeat series,
    /// 5-min SDNN, and incremental steps to Apple Health.
    func flushLiveToHealth() async {
        if store == nil, openingStore == nil, !isPreviewMockMode {
            openingStore = Task { await openStore() }
            await startSync()
        }
        guard let store = await readyStore() else { return }
        ble.resumeConnectionIfNeeded()
        let compId = activeComputedDeviceId
        guard await persistLiveBuffers(), compId == activeComputedDeviceId else { return }
        if health.syncRoute == .shortcuts {
            await exportForShortcuts(trigger: .liveSync)
            return
        }
        var written = await health.writeLiveIncrement(store: store)
        guard compId == activeComputedDeviceId else { return }
        written += await health.writeLiveEnergy(store: store, computedDeviceId: compId)
        guard compId == activeComputedDeviceId else { return }
        if let error = syncError {
            pushWidgetSnapshot()
            appendLog(error)
        } else if written > 0 {
            monitor.recordFreshSync()
            pushWidgetSnapshot()
            appendLog("Live synced \(written) sample(s) to Apple Health.")
        }
    }

    func stepPreview(profile: EnergyProfile) async throws -> EnergyExport.StepPreview {
        guard let store else {
            throw NSError(
                domain: "RelaySync.StepPreview",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Strap history isn't ready yet. Try again after sync."]
            )
        }
        return try await health.stepPreview(store: store, computedDeviceId: activeComputedDeviceId, profile: profile)
    }

    // MARK: - Full Sync (Manual, Post-Offload, Foreground, Background Tasks)

    func syncNow() async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        let family = activeFamily
        let historyGeneration = ble.historyGeneration
        await flushLiveToHealth()
        guard storageError == nil else { return }
        guard activeFamily == family else {
            appendLog("The strap changed. Sync again with the connected strap.")
            return
        }
        if ble.state.isActive, ble.historyGeneration == historyGeneration {
            ble.triggerHistoricalOffload()
        }
        await rescoreAndSyncFull(days: 7)
    }

    func rescoreAndSyncFull(days: Int = 7, dayScored: (DailyMetric) -> Void = { _ in }) async {
        guard let store, await persistLiveBuffers() else { return }
        // Bluetooth can change the active strap during any await, including the first step write.
        let family = activeFamily
        let devId = StrapProtocolAdapter.storeDeviceId(for: family)
        let compId = StrapProtocolAdapter.computedDeviceId(for: family)
        _ = await health.writeLiveSteps(store: store)
        let cal = Calendar.current
        let today = Date()
        let nowTs = Int(today.timeIntervalSince1970)
        let tzOffset = TimeZone.current.secondsFromGMT()
        let profile = health.energySetup?.activeProfile?.user ?? UserProfile()
        var written = 0

        var dailies: [DailyMetric] = []
        var retriedNights: [DailyMetric] = []
        var allSleeps: [CachedSleepSession] = []
        var allWorkouts: [WorkoutRow] = []

        let requested = Set((0..<days).compactMap { offset in
            cal.date(byAdding: .day, value: -offset, to: today).map { cal.startOfDay(for: $0) }
        })
        let allDay = health.energySetup?.allDayStart != nil
        let retryDates = health.pendingEnergyDays(through: today, calendar: cal, only: allDay ? EnergyExport.active : nil)
        let energyDates = requested.union(retryDates)
        if allDay, devId == health.deviceId {
            written += await health.catchUpAllDay(store: store, before: requested.min() ?? cal.startOfDay(for: today),
                                                  calendar: cal, excluding: retryDates)
        }
        let temperatureDates = health.pendingTemperatureDays.filter { $0 <= today }
        // Sleep is attributed to its wake date. Hold just one day of raw data until
        // the next night has been staged, so its pre-midnight portion is excluded too.
        var pendingEnergy: (day: EnergyExport.Day, sleep: [CachedSleepSession])?
        func flushEnergy(before next: EnergyExport.Day? = nil, sleep: [CachedSleepSession] = []) async -> Int {
            defer { pendingEnergy = next.map { ($0, sleep) } }
            guard let pending = pendingEnergy, devId == health.deviceId else { return 0 }
            return await health.writeEnergy(store: store) { setup in
                var day = pending.day
                if setup.estimatesActive {
                    try await HealthKitWriter.addActivityContext(to: &day, store: store, deviceId: devId,
                                                                computedDeviceId: compId, rescored: pending.sleep + sleep)
                }
                return [day]
            }
        }
        for dayDate in energyDates.union(temperatureDates).sorted() {
            guard let day = cal.dateInterval(of: .day, for: dayDate) else { continue }
            let dayStr = HealthKitWriter.dayString(dayDate)
            let dayStart = Int(day.start.timeIntervalSince1970)
            let dayEnd = Int(day.end.timeIntervalSince1970)
            // Night window: 18h before local midnight through local noon (matches NOOP's sleep-staging window)
            let nightStart = dayStart - 18 * 3600
            let nightEnd = dayStart + 12 * 3600

            let hr = (try? await store.hrSamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 200_000)) ?? []
            var energyInputsReady = true
            let dayHr: [HRSample]
            do {
                dayHr = try await store.hrSamples(deviceId: devId, from: dayStart, to: dayEnd - 1, limit: 200_000)
            } catch {
                appendLog("Could not read daytime heart rate for \(dayStr): \(error.localizedDescription)")
                energyInputsReady = false
                dayHr = []
            }
            let steps: [StepSample]
            do {
                steps = try await HealthKitWriter.energySteps(store: store, deviceId: devId, in: dayStart..<dayEnd)
            } catch {
                appendLog("Could not read steps for \(dayStr): \(error.localizedDescription)")
                energyInputsReady = false
                steps = []
            }
            var energy = energyDates.contains(dayDate) && energyInputsReady && health.energySetup?.activeProfile != nil
                ? EnergyExport.Day(range: dayStart..<min(dayEnd, nowTs), readings: dayHr, steps: steps,
                                   isRetryOnly: !requested.contains(dayDate)) : nil
            let dayGravity: [GravitySample]
            do {
                dayGravity = try await store.gravitySamples(deviceId: devId, from: dayStart, to: dayEnd, limit: 200_000)
            } catch {
                appendLog("Could not read motion for \(dayStr): \(error.localizedDescription)")
                dayGravity = []
            }
            energy?.context.gravity = dayGravity
            guard !hr.isEmpty || !dayHr.isEmpty else {
                written += await flushEnergy(before: energy)
                continue
            }

            let rr = (try? await store.rrIntervals(deviceId: devId, from: nightStart, to: nightEnd, limit: 300_000)) ?? []
            let resp = (try? await store.respSamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 100_000)) ?? []
            let gravity = (try? await store.gravitySamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 200_000)) ?? []
            let nightSteps = (try? await store.stepSamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 150_000)) ?? []
            let skinTemp = (try? await store.skinTempSamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 100_000)) ?? []
            let spo2 = (try? await store.spo2Samples(deviceId: devId, from: nightStart, to: nightEnd, limit: 100_000)) ?? []
            let v18Aux = (try? await store.v18AuxSamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 200_000)) ?? []
            let events = (try? await store.events(deviceId: devId, from: nightStart, to: nightEnd, limit: 10_000)) ?? []
            let offWrist = AnalyticsEngine.offWristIntervals(events: events, windowEnd: nightEnd)
            let bandSleep = (try? await store.sleepStateSamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 100_000)) ?? []
            let bandSleepTuples = bandSleep.map { (ts: $0.ts, state: $0.state) }

            let result = AnalyticsEngine.analyzeDay(
                day: dayStr,
                hr: hr,
                rr: rr,
                resp: resp,
                gravity: gravity,
                steps: nightSteps,
                dayHr: dayHr,
                daySteps: steps,
                dayGravity: dayGravity,
                skinTemp: skinTemp,
                skinTempFamily: family,
                spo2: spo2,
                profile: profile,
                tzOffsetSeconds: tzOffset,
                wristOff: offWrist,
                bandSleepState: bandSleepTuples,
                useSleepStagerV2: true,
                useMotionAwareWake: true,
                deepHrvWindow: deepSleepHrvOnly
            )

            energy?.restingHR = result.daily.restingHr
            written += await flushEnergy(before: energy, sleep: result.cachedSleep)
            if !requested.contains(dayDate) {
                guard temperatureDates.contains(dayDate), result.daily.skinTempC != nil else { continue }
            }
            let newestHrTs = [hr.last?.ts, dayHr.last?.ts].compactMap { $0 }.max()
            let enrichedDaily = Spo2Scoring.enrichDailyMetric(
                result.daily,
                sessions: result.sleepSessions,
                aux: v18Aux,
                newestHeartRateTs: newestHrTs,
                nowTs: nowTs
            )
            allSleeps.append(contentsOf: result.cachedSleep)
            guard requested.contains(dayDate) else {
                // Keep older retries out of the dashboard and workout export.
                retriedNights.append(enrichedDaily)
                continue
            }
            dailies.append(enrichedDaily)
            dayScored(enrichedDaily)
            for w in result.workouts {
                allWorkouts.append(WorkoutRow(
                    startTs: w.start,
                    endTs: w.end,
                    sport: "Workout",
                    source: devId,
                    durationS: w.durationS,
                    energyKcal: w.caloriesKcal,
                    avgHr: Int(w.avgHR.rounded()),
                    maxHr: w.peakHR,
                    strain: w.strain,
                    distanceM: nil,
                    zonesJSON: nil,
                    notes: nil,
                    steps: nil
                ))
            }
        }

        written += await flushEnergy()
        let rescoredDays = retriedNights + dailies
        do {
            if !allSleeps.isEmpty { try await store.upsertSleepSessions(allSleeps, deviceId: compId) }
            if !rescoredDays.isEmpty { try await store.upsertDailyMetrics(rescoredDays, deviceId: compId) }
            if !allWorkouts.isEmpty { try await store.upsertWorkouts(allWorkouts, deviceId: compId) }
        } catch {
            appendLog("Could not save scored strap history: \(error.localizedDescription)")
            return
        }
        func stillActive() -> Bool {
            guard family == activeFamily, devId == health.deviceId else {
                appendLog("The strap changed. Scores stayed with the original strap. Sync again to update Apple Health.")
                return false
            }
            return true
        }
        guard stillActive() else { return }
        if !dailies.isEmpty {
            await updateDashboard(days: dailies, store: store)
            guard stillActive() else { return }
            let night = dashboardDaily.overnight
            if rollingRmssdMs == nil, let r = night?.avgHrv {
                rollingRmssdMs = r
            }
            if rollingSdnnMs == nil, let s = night?.avgSdnn {
                rollingSdnnMs = s
            }
        }
        await seedLiveHRHistoryIfNeeded()

        guard stillActive() else { return }
        if health.syncRoute == .shortcuts {
            await exportForShortcuts(trigger: .fullSync)
            await refreshPipelineDiagnostics()
            pushWidgetSnapshot()
            return
        }
        written += await health.writeFullBackfill(
            store: store,
            computedDeviceId: compId,
            rescoredDays: rescoredDays,
            days: max(days, 7),
            includeSpo2: includeSpo2,
            includeWorkouts: includeWorkouts,
            includeSleep: includeSleep,
            deepSleepHrvOnly: deepSleepHrvOnly
        )
        guard stillActive() else { return }
        await refreshPipelineDiagnostics()
        pushWidgetSnapshot()
        if let error = syncError {
            appendLog(error)
        } else if health.authState != .authorized {
            appendLog("Scored \(dailies.count) day(s) locally. Apple Health sync is off.")
        } else if written == 0 {
            appendLog("Scored \(dailies.count) day(s) locally. No new measurements to save to Apple Health.")
        } else {
            monitor.recordFreshSync()
            appendLog("Saved \(written) sample(s) to Apple Health (HR24h=\(diagHR24h), RR24h=\(diagRR24h), HRV buckets=\(health.writtenHRVBucketCount), \(health.lastHRVFilterSummary)).")
        }
    }

    // MARK: - Apple Shortcuts Bridge (Free Apple ID / No-Dev-Account Sync)

    enum ShortcutExportTrigger: String {
        case appLaunch, exportNow, runShortcut, liveSync, fullSync
    }

    @discardableResult
    func exportForShortcuts(trigger: ShortcutExportTrigger = .exportNow) async -> ShortcutHealthExporter.ExportResult? {
        guard let store else {
            let error = "Shortcuts export unavailable: RelaySync hasn't opened its local data yet. Try again after the app finishes loading."
            lastShortcutExportError = error
            appendLog(error)
            return nil
        }
        if trigger == .runShortcut || trigger == .exportNow {
            guard await persistLiveBuffers() else {
                lastShortcutExportError = storageError ?? "Could not save readings before export."
                return nil
            }
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let result = try await ShortcutHealthExporter.export(
                source: store,
                deviceId: activeDeviceId,
                computedDeviceId: activeComputedDeviceId,
                family: activeFamily,
                directory: docs,
                exportHrvAsRmssd: exportHrvAsRmssd,
                includeBodyTemp: health.includeBodyTemp,
                includeSpo2: includeSpo2,
                includeSleep: includeSleep
            )
            lastShortcutExportAt = Date()
            lastShortcutExportError = nil
            if result.payload.hasNewData {
                lastShortcutExportSummary = "\(result.payload.sampleCount) new sample(s) ready"
                appendLog("Shortcuts export updated: \(result.payload.sampleCount) new sample(s) → \(ShortcutHealthExporter.fileName).")
            } else {
                lastShortcutExportSummary = "Up to date (0 new)"
            }
            #if RELAYSYNC_EXPORT_DIAGNOSTICS
            let trace = result.diagnostics
            let route = health.syncRoute == .shortcuts ? "shortcuts" : "direct"
            let previousCursor = trace.hadWatermark ? "yes" : "no"
            let written = result.payload
            appendLog(
                "Export trace [\(trigger.rawValue), \(route)]: windows=\(trace.eligibleWindows) priorCursor=\(previousCursor) "
                + "read HR/RR/steps/day/sleep=\(trace.heartRateBuckets)/\(trace.rrIntervals)/\(trace.stepRows)/\(trace.dailyRows)/\(trace.sleepSessions) "
                + "wrote \(written.sampleCount) (HR=\(written.heartRate.count), HRV=\(written.hrv.count), steps=\(written.steps.count))."
            )
            #endif
            return result
        } catch {
            lastShortcutExportError = "Shortcuts export failed: \(error.localizedDescription)"
            appendLog("Shortcuts export error: \(error.localizedDescription)")
            return nil
        }
    }

    func handleIncomingURL(_ url: URL) {
        guard ShortcutHealthExporter.isShortcutCompletionCallback(url) else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        _ = try? ShortcutHealthExporter.clearPendingFile(
            directory: docs,
            family: activeFamily,
            exportHrvAsRmssd: exportHrvAsRmssd
        )
        lastShortcutExportAt = Date()
        lastShortcutExportError = nil
        lastShortcutExportSummary = "Synced to Apple Health"
        monitor.recordFreshSync()
        pushWidgetSnapshot()
        appendLog("Apple Shortcuts finished importing batch to Apple Health.")
    }

    func resetShortcutWatermark() {
        ShortcutHealthExporter.resetWatermarks(deviceId: activeDeviceId)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        _ = try? ShortcutHealthExporter.clearPendingFile(
            directory: docs,
            family: activeFamily,
            exportHrvAsRmssd: exportHrvAsRmssd
        )
        lastShortcutExportSummary = "Watermark reset (next: 24h HR + 7d vitals)"
        appendLog("Reset Shortcuts export watermark for \(activeDeviceId).")
    }

    // MARK: - Diagnostics

    func refreshPipelineDiagnostics() async {
        guard let store else { return }
        let nowTs = Int(Date().timeIntervalSince1970)
        diagHR24h = (try? await store.hrSamples(deviceId: activeDeviceId, from: nowTs - 86_400, to: nowTs, limit: 200_000).count) ?? 0
        diagRR24h = (try? await store.rrIntervals(deviceId: activeDeviceId, from: nowTs - 86_400, to: nowTs, limit: 300_000).count) ?? 0
        diagSleeps48h = (try? await store.sleepSessions(deviceId: activeComputedDeviceId, from: nowTs - 48 * 3600, to: nowTs, limit: 50).count) ?? 0
    }

    func transferDiagnostics() async -> [HistoryTransferLog.Entry]? {
        await pendingTransferLog?.value
        do {
            return try await transferLog.entries()
        } catch {
            appendLog("Transfer diagnostics unavailable: \(error.localizedDescription)")
            return nil
        }
    }

    /// Exports the full local SQLite store (raw HR, R-R, sleep stages, gravity, steps, SpO₂,
    /// respiratory rate, skin temp, band sleep state, workouts), `summary.json` with sync logs,
    /// and a separate `strap-history.json` transfer log when available.
    func exportDiagnosticBundle() async throws -> URL {
        guard let store, let dbURL else {
            throw NSError(
                domain: "RelaySync.DiagnosticExporter",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Local database is not ready yet."]
            )
        }
        _ = await persistLiveBuffers()
        let transfers = await transferDiagnostics()

        let isoFmt = ISO8601DateFormatter()
        isoFmt.timeZone = .current
        isoFmt.formatOptions = [.withInternetDateTime]

        let strap = DiagnosticExporter.StrapSnapshot(
            name: ble.strapName,
            family: StrapProtocolAdapter.displayName(for: activeFamily),
            state: ble.state.label,
            firmware: ble.firmwareVersion,
            serial: ble.serialNumber,
            batteryPct: ble.batteryPct,
            lastOffloadAt: ble.lastOffloadAt.map { isoFmt.string(from: $0) }
        )
        let settings = DiagnosticExporter.SettingsSnapshot(
            preserveStrapHistory: preserveStrapHistory,
            deepSleepHrvOnly: deepSleepHrvOnly,
            includeSleep: includeSleep,
            includeSpo2: includeSpo2,
            includeBodyTemp: health.includeBodyTemp,
            includeWorkouts: includeWorkouts,
            liveCadenceSeconds: liveCadence.rawValue
        )
        let healthSync = DiagnosticExporter.HealthSyncSnapshot(
            authState: String(describing: health.authState),
            lastHRVFilterSummary: health.lastHRVFilterSummary,
            writtenHRVBucketCount: health.writtenHRVBucketCount,
            lastLiveWriteAt: health.lastLiveWriteAt.map { isoFmt.string(from: $0) },
            lastFullWriteAt: health.lastFullWriteAt.map { isoFmt.string(from: $0) },
            lastError: syncError,
            lastLiveActiveEnergy: health.lastLiveActiveEnergy,
            lastDailyActiveEnergy: health.lastDailyActiveEnergy
        )
        let snapshotLogs = logs

        let zipURL = try await DiagnosticExporter.exportBundle(
            store: store,
            dbURL: dbURL,
            deviceId: activeDeviceId,
            computedDeviceId: activeComputedDeviceId,
            strap: strap,
            settings: settings,
            healthSync: healthSync,
            logs: snapshotLogs,
            transfers: transfers
        )
        appendLog("Exported diagnostic bundle: \(zipURL.lastPathComponent)")
        return zipURL
    }

    private func pushWidgetSnapshot() {
        let nextLabel: String? = alarm.nextWake().map { next in
            let end = next.latestWake.formatted(date: .omitted, time: .shortened)
            if next.smartWindowMinutes > 0 {
                return "\(next.windowStart.formatted(date: .omitted, time: .shortened))–\(end)"
            }
            return end
        }
        SharedWidgetStore.save(
            RelayWidgetSnapshot(
                batteryPct: ble.batteryPct,
                liveHeartRate: ble.liveHeartRate,
                lastSyncAt: health.lastSyncAt,
                nextWakeLabel: nextLabel,
                updatedAt: Date()
            )
        )
    }

    // MARK: - Background Tasks

    func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.liveSyncTaskId, using: nil) { [weak self] task in
            Task { @MainActor in
                self?.scheduleBackgroundTasks()
                await self?.flushLiveToHealth()
                task.setTaskCompleted(success: self?.store != nil && self?.syncError == nil)
            }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.rescoreTaskId, using: nil) { [weak self] task in
            Task { @MainActor in
                self?.scheduleBackgroundTasks()
                self?.ble.resumeConnectionIfNeeded()
                await self?.rescoreAndSyncFull(days: 3)
                task.setTaskCompleted(success: self?.store != nil && self?.syncError == nil)
            }
        }
        scheduleBackgroundTasks()
    }

    func scheduleBackgroundTasks() {
        let refresh = BGAppRefreshTaskRequest(identifier: Self.liveSyncTaskId)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(refresh)

        let processing = BGProcessingTaskRequest(identifier: Self.rescoreTaskId)
        processing.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        processing.requiresNetworkConnectivity = false
        try? BGTaskScheduler.shared.submit(processing)
    }

    // MARK: - Private helpers

    private func readyStore() async -> WhoopStore? {
        // Bluetooth restoration can beat SQLite startup. Wait for the open, not the rescore.
        if store == nil { await openingStore?.value }
        return store
    }

    private enum StreamSource {
        case live, whoop4History, whoop5History(String)
    }

    @discardableResult
    private func persistStreams(_ streams: Streams, deviceId: String, source: StreamSource = .live) async -> Bool {
        guard let store = await readyStore() else {
            appendLog("Could not save strap readings: local storage is unavailable.")
            return false
        }
        do {
            let verified: Bool
            switch source {
            case .live:
                try await store.insert(streams, deviceId: deviceId)
                return true
            case .whoop4History:
                try await store.insert(streams, deviceId: deviceId)
                verified = try await store.containsHistoryRecords(streams, deviceId: deviceId, family: .whoop4)
            case .whoop5History(let peripheralID):
                verified = try await store.insertHistory(streams, deviceId: deviceId, peripheralId: peripheralID)
            }
            if !verified { appendLog("Could not verify all saved readings. Not clearing strap history.") }
            return verified
        } catch {
            appendLog("Could not save or check strap readings: \(error.localizedDescription)")
            return false
        }
    }

    private func updateDashboard(days: [DailyMetric], store: WhoopStore) async {
        let deviceId = activeDeviceId
        let today = HealthKitWriter.dayString(Date())
        var gap: String?
        do {
            gap = try await Spo2Scoring.incompleteNight(days: days, today: today, store: store, deviceId: deviceId)
        } catch {
            appendLog("Could not check overnight history: \(error.localizedDescription)")
        }
        guard deviceId == activeDeviceId else { return }
        let night = Spo2Scoring.resolveDashboardDaily(days: days, today: today, incompleteNight: gap).overnight
        var rmssd: Double?
        if let day = night?.day, let wakeDate = HealthKitWriter.date(from: day) {
            do {
                rmssd = try await Self.overnightRMSSD(
                    store: store, deviceId: deviceId, computedDeviceId: activeComputedDeviceId, wakeDate: wakeDate
                )
            } catch {
                appendLog("Could not calculate overnight HRV: \(error.localizedDescription)")
            }
        }
        guard deviceId == activeDeviceId else { return }
        incompleteNight = gap
        overnightRMSSDMs = rmssd
        dashboardDays = days
    }

    nonisolated static func overnightRMSSD(
        store: WhoopStore, deviceId: String, computedDeviceId: String, wakeDate: Date
    ) async throws -> Double? {
        guard let day = Calendar.current.dateInterval(of: .day, for: wakeDate) else { return nil }
        let midnight = Int(day.start.timeIntervalSince1970)
        let end = Int(day.end.timeIntervalSince1970)
        let from = midnight - 18 * 3600
        let sessions = try await store.sleepSessions(deviceId: computedDeviceId, from: from, to: end - 1, limit: 200)
        let readings = try await HRVExportPlanner.recoveryReadings(
            store: store, deviceId: deviceId, sessions: sessions.filter { (midnight..<end).contains($0.endTs) },
            from: from, nowTs: Int(Date().timeIntervalSince1970)
        )
        return readings.isEmpty ? nil : readings.values.reduce(0, +) / Double(readings.count)
    }

    private func loadLatestDaily() async {
        guard let store else { return }
        let to = HealthKitWriter.dayString(Date())
        let fromDate = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        let from = HealthKitWriter.dayString(fromDate)
        let compId = activeComputedDeviceId
        let rows = (try? await store.dailyMetrics(deviceId: compId, from: from, to: to)) ?? []
        guard compId == activeComputedDeviceId else { return }
        await updateDashboard(days: rows, store: store)
        await seedLiveHRHistoryIfNeeded()
    }

    private func seedLiveHRHistoryIfNeeded() async {
        guard liveHRHistory.count < 2, let store else { return }
        let deviceId = activeDeviceId
        let nowTs = Int(Date().timeIntervalSince1970)
        if let recent1Hz = try? await store.hrBuckets(
            deviceId: deviceId,
            from: nowTs - 600,
            to: nowTs + 5,
            bucketSeconds: 1
        ), deviceId == activeDeviceId, recent1Hz.count >= 2 {
            let recentSlice = Array(recent1Hz.suffix(48))
            liveHRHistory = recentSlice.map { Int($0.bpm.rounded()) }
            if let newest = recentSlice.last {
                lastLiveHRSecond = max(lastLiveHRSecond ?? newest.ts, newest.ts)
            }
            return
        }
        if let recentMinutes = try? await store.hrBuckets(
            deviceId: deviceId,
            from: nowTs - 12 * 3600,
            to: nowTs + 5,
            bucketSeconds: 60
        ), deviceId == activeDeviceId, !recentMinutes.isEmpty {
            liveHRHistory = Array(recentMinutes.suffix(48)).map { Int($0.bpm.rounded()) }
        }
    }

    private func appendLog(_ message: String) {
        let ts = Self.logFormatter.string(from: Date())
        logs.insert("[\(ts)] \(message)", at: 0)
        if logs.count > 120 {
            logs.removeLast(logs.count - 120)
        }
    }

    private static let logFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()
}
