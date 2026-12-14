import Foundation
import Combine
import BackgroundTasks
import WhoopProtocol
import WhoopStore
import StrandAnalytics

/// Orchestrates the live pipeline:
/// `Whoop5BLEClient` → `WhoopStore` (SQLite) → `StrandAnalytics` (`AnalyticsEngine.analyzeDay`) → `BevelHealthKitWriter`.
///
/// Designed for **continuous live sync**, not once-a-day:
/// - Buffers live 1 Hz `0x2A37` HR + WHOOP 5.0 ms R-R intervals and flushes to SQLite + Apple Health
///   every `liveSyncIntervalSeconds` (default 60s — configurable 1m / 5m / 15m).
/// - Runs `AnalyticsEngine.analyzeDay` + full Apple Health writeback (sleep stages, overnight RHR/HRV/SpO₂/resp,
///   workouts) immediately after every WHOOP 5.0 historical offload (every 10 min while connected),
///   on foreground entry, on manual "Sync Now", and on `BGAppRefreshTask` / `BGProcessingTask` wakes.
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

    let ble = Whoop5BLEClient()
    let health = BevelHealthKitWriter(deviceId: StrapProtocolAdapter.storeDeviceId(for: .whoop5))
    let alarm: SmartAlarmController
    let monitor = StrapMonitor()

    @Published var liveCadence: LiveCadence = .oneMinute {
        didSet {
            UserDefaults.standard.set(liveCadence.rawValue, forKey: "wbs.liveCadence")
            restartLiveFlushTimer()
        }
    }
    @Published var includeBodyTemp: Bool = false {
        didSet {
            UserDefaults.standard.set(includeBodyTemp, forKey: "wbs.includeBodyTemp")
        }
    }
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
    @Published var hrvExportMode: HRVExportMode = .rmssd {
        didSet {
            UserDefaults.standard.set(hrvExportMode.rawValue, forKey: "wbs.hrvExportMode")
            health.invalidateHRVMigration()
        }
    }
    var exportHrvAsRmssd: Bool { hrvExportMode == .rmssd }
    var deepSleepHrvOnly: Bool { hrvExportMode == .sdnn }
    @Published var coexistWithWhoopApp: Bool = true {
        didSet {
            UserDefaults.standard.set(coexistWithWhoopApp, forKey: "wbs.coexistWithWhoopApp")
            ble.passiveCoexistMode = coexistWithWhoopApp
        }
    }
    @Published var hasCompletedOnboarding: Bool = false

    func completeOnboarding() {
        hasCompletedOnboarding = true
        UserDefaults.standard.set(true, forKey: "wbs.hasCompletedOnboarding.v1")
    }

    // Latest live + scored metrics for the dashboard
    @Published private(set) var rollingRmssdMs: Double?
    @Published private(set) var rollingSdnnMs: Double?
    @Published private(set) var liveHRHistory: [Int] = []
    @Published private(set) var latestDaily: DailyMetric?
    @Published private(set) var isSyncing = false
    @Published private(set) var diagHR24h: Int = 0
    @Published private(set) var diagRR24h: Int = 0
    @Published private(set) var diagSleeps48h: Int = 0
    @Published private(set) var lastShortcutExportAt: Date?
    @Published private(set) var lastShortcutExportSummary: String = "No export yet"
    @Published private(set) var lastShortcutExportError: String?
    @Published private(set) var logs: [String] = []

    private var store: WhoopStore?
    private var dbURL: URL?
    private var liveHRBuffer: [HRSample] = []
    private var liveRRBuffer: [RRInterval] = []
    private var rollingRRWindow: [Double] = []
    private var lastLiveHRSecond: Int?
    private var lastStandardRRSecond: Int?
    private var liveFlushTimer: Timer?
    private var previewMockTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private let isPreviewMockMode = ProcessInfo.processInfo.arguments.contains("-PREVIEW_MOCK")

    init() {
        self.alarm = SmartAlarmController(ble: ble)

        let savedCadence = UserDefaults.standard.integer(forKey: "wbs.liveCadence")
        if let c = LiveCadence(rawValue: savedCadence) {
            liveCadence = c
        }
        includeBodyTemp = UserDefaults.standard.bool(forKey: "wbs.includeBodyTemp")
        if UserDefaults.standard.object(forKey: "wbs.includeSpo2") == nil {
            UserDefaults.standard.set(true, forKey: "wbs.includeSpo2")
        }
        includeSpo2 = UserDefaults.standard.bool(forKey: "wbs.includeSpo2")
        includeWorkouts = UserDefaults.standard.bool(forKey: "wbs.includeWorkouts")
        if UserDefaults.standard.object(forKey: "wbs.includeSleep") == nil {
            UserDefaults.standard.set(true, forKey: "wbs.includeSleep")
        }
        includeSleep = UserDefaults.standard.bool(forKey: "wbs.includeSleep")
        if let savedMode = UserDefaults.standard.string(forKey: "wbs.hrvExportMode"),
           let mode = HRVExportMode(rawValue: savedMode) {
            hrvExportMode = mode
        } else {
            hrvExportMode = .rmssd
        }
        if UserDefaults.standard.object(forKey: "wbs.coexistWithWhoopApp") == nil {
            UserDefaults.standard.set(true, forKey: "wbs.coexistWithWhoopApp")
        }
        coexistWithWhoopApp = UserDefaults.standard.bool(forKey: "wbs.coexistWithWhoopApp")
        ble.passiveCoexistMode = coexistWithWhoopApp
        if isPreviewMockMode {
            hasCompletedOnboarding = !ProcessInfo.processInfo.arguments.contains("-PREVIEW_ONBOARDING")
        } else {
            hasCompletedOnboarding = UserDefaults.standard.bool(forKey: "wbs.hasCompletedOnboarding.v1")
        }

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

        if isPreviewMockMode {
            startPreviewMockMode()
        } else {
            wireBLECallbacks()
            Task { await openStoreAndStart() }
        }
    }

    private func startPreviewMockMode() {
        ble.applyPreviewMock(bpm: 64)
        health.applyPreviewMock()
        alarm.applyPreviewMock()
        rollingRmssdMs = 40
        rollingSdnnMs = 44
        liveHRHistory = [62, 63, 61, 60, 62, 65, 67, 66, 64, 63, 61, 60, 59, 60, 62, 64, 68, 71, 69, 66, 65, 63, 62, 64, 65, 63, 62, 64, 66, 65, 64]
        diagHR24h = 84_120
        diagRR24h = 89_450
        latestDaily = DailyMetric(
            day: BevelHealthKitWriter.dayString(Date()),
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
        )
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

    // MARK: - Bootstrap

    private func openStoreAndStart() async {
        do {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            _ = try? ShortcutHealthExporter.seedInitialFileIfNeeded(
                directory: docs,
                family: activeFamily,
                exportHrvAsRmssd: exportHrvAsRmssd
            )
            let dbURL = docs.appendingPathComponent("whoop_bevel_sync.sqlite")
            self.dbURL = dbURL
            let s = try await WhoopStore(path: dbURL.path)
            health.setActiveDeviceId(activeDeviceId)
            try await s.upsertDevice(
                id: activeDeviceId,
                mac: nil,
                name: StrapProtocolAdapter.shortModelLabel(for: activeFamily)
            )
            self.store = s
            appendLog("Opened local SQLite store at \(dbURL.lastPathComponent) (\(StrapProtocolAdapter.displayName(for: activeFamily))).")
            if !UserDefaults.standard.bool(forKey: "wbs.spo2BackfillMigrated.v1") {
                await rescoreAndSyncFull(days: 7)
                UserDefaults.standard.set(true, forKey: "wbs.spo2BackfillMigrated.v1")
            } else {
                await loadLatestDaily()
                if health.syncRoute == .shortcuts {
                    await exportForShortcuts(trigger: .appLaunch)
                }
            }
            restartLiveFlushTimer()
            ble.startConnecting()
        } catch {
            appendLog("Failed to open SQLite store: \(error.localizedDescription)")
        }
    }

    private func wireBLECallbacks() {
        ble.onLog = { [weak self] msg in
            self?.appendLog(msg)
        }

        ble.onHandshaked = { [weak self] in
            self?.alarm.syncAlarmToStrap()
        }

        ble.onFamilyDetected = { [weak self] family in
            guard let self else { return }
            let devId = StrapProtocolAdapter.storeDeviceId(for: family)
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
            self.monitor.recordFreshSync()
            if bpm >= 30, bpm <= 230, contact != .supportedNotDetected {
                self.liveHRBuffer.append(HRSample(ts: ts, bpm: bpm))
                self.recordLiveHRSample(ts: ts, bpm: bpm)
            }
            let rrChannel = StrapProtocolAdapter.standardHRSourceChannel(for: self.activeFamily)
            let validRRs = rrMs.filter { (300...2000).contains($0) }
            if !validRRs.isEmpty {
                self.lastStandardRRSecond = ts
            }
            for ms in validRRs {
                self.liveRRBuffer.append(RRInterval(ts: ts, rrMs: ms, srcChannel: rrChannel))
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
            Task { @MainActor [weak self = self] in
                await self?.persistStreams(streams)
            }
        }

        ble.onHistoricalChunk = { [weak self] streams in
            guard let self else { return false }
            return await self.persistStreams(streams)
        }

        ble.onOffloadComplete = { [weak self] chunks in
            guard let self else { return }
            self.appendLog("Offload complete (\(chunks) chunks). Re-scoring & syncing to Apple Health…")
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
        liveFlushTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.flushLiveToHealth()
            }
        }
    }

    /// Flush buffered 1 Hz HR & R-R intervals to SQLite, then push live HR, HKHeartbeatSeriesSample (RMSSD),
    /// 5-min SDNN, and incremental steps to Apple Health.
    func flushLiveToHealth() async {
        guard let store else { return }
        let hrBatch = liveHRBuffer
        let rrBatch = liveRRBuffer
        liveHRBuffer.removeAll(keepingCapacity: true)
        liveRRBuffer.removeAll(keepingCapacity: true)

        if !hrBatch.isEmpty || !rrBatch.isEmpty {
            let streams = Streams(hr: hrBatch, rr: rrBatch)
            _ = await persistStreams(streams)
        }

        if health.syncRoute == .shortcuts {
            _ = await exportForShortcuts(trigger: .liveSync)
        } else {
            let written = await health.writeLiveIncrement(store: store, exportHrvAsRmssd: exportHrvAsRmssd)
            if written > 0 {
                monitor.recordFreshSync()
                pushWidgetSnapshot()
                appendLog("Live synced \(written) sample(s) to Apple Health.")
            }
        }
    }

    // MARK: - Full Sync (Manual, Post-Offload, Foreground, Background Tasks)

    func syncNow() async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        await flushLiveToHealth()
        if ble.state == .connected {
            ble.triggerHistoricalOffload()
        }
        await rescoreAndSyncFull(days: 7)
    }

    func rescoreAndSyncFull(days: Int = 7) async {
        guard let store else { return }
        let cal = Calendar.current
        let today = Date()
        let tzOffset = TimeZone.current.secondsFromGMT()
        let profile = UserProfile()

        var dailies: [DailyMetric] = []
        var allSleeps: [CachedSleepSession] = []
        var allWorkouts: [WorkoutRow] = []

        for offset in (0..<days).reversed() {
            guard let dayDate = cal.date(byAdding: .day, value: -offset, to: today) else { continue }
            let dayStr = BevelHealthKitWriter.dayString(dayDate)
            let dayStart = Int(cal.startOfDay(for: dayDate).timeIntervalSince1970)
            let dayEnd = dayStart + 86_400
            // Night window: 18h before local midnight through local noon (matches NOOP's sleep-staging window)
            let nightStart = dayStart - 18 * 3600
            let nightEnd = dayStart + 12 * 3600

            let devId = activeDeviceId
            let hr = (try? await store.hrSamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 200_000)) ?? []
            let dayHr = (try? await store.hrSamples(deviceId: devId, from: dayStart, to: dayEnd, limit: 200_000)) ?? []
            guard !hr.isEmpty || !dayHr.isEmpty else { continue }

            let rr = (try? await store.rrIntervals(deviceId: devId, from: nightStart, to: nightEnd, limit: 300_000)) ?? []
            let resp = (try? await store.respSamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 100_000)) ?? []
            let gravity = (try? await store.gravitySamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 200_000)) ?? []
            let dayGravity = (try? await store.gravitySamples(deviceId: devId, from: dayStart, to: dayEnd, limit: 200_000)) ?? []
            let nightSteps = (try? await store.stepSamples(deviceId: devId, from: nightStart, to: nightEnd, limit: 150_000)) ?? []
            let steps = (try? await store.stepSamples(deviceId: devId, from: dayStart, to: dayEnd, limit: 100_000)) ?? []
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
                skinTempFamily: activeFamily,
                spo2: spo2,
                profile: profile,
                tzOffsetSeconds: tzOffset,
                wristOff: offWrist,
                bandSleepState: bandSleepTuples,
                useSleepStagerV2: true,
                useMotionAwareWake: true,
                deepHrvWindow: deepSleepHrvOnly
            )

            let nowTs = Int(today.timeIntervalSince1970)
            let newestHrTs = [hr.last?.ts, dayHr.last?.ts].compactMap { $0 }.max()
            let enrichedDaily = Spo2Scoring.enrichDailyMetric(
                result.daily,
                sessions: result.sleepSessions,
                aux: v18Aux,
                newestHeartRateTs: newestHrTs,
                nowTs: nowTs
            )
            dailies.append(enrichedDaily)
            allSleeps.append(contentsOf: result.cachedSleep)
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

        let compId = activeComputedDeviceId
        if !dailies.isEmpty {
            _ = try? await store.upsertDailyMetrics(dailies, deviceId: compId)
            latestDaily = Spo2Scoring.resolveDashboardDaily(days: dailies)
            if rollingRmssdMs == nil, let r = latestDaily?.avgHrv {
                rollingRmssdMs = r
            }
            if rollingSdnnMs == nil, let s = latestDaily?.avgSdnn {
                rollingSdnnMs = s
            }
        }
        if !allSleeps.isEmpty {
            _ = try? await store.upsertSleepSessions(allSleeps, deviceId: compId)
        }
        if !allWorkouts.isEmpty {
            _ = try? await store.upsertWorkouts(allWorkouts, deviceId: compId)
        }
        await seedLiveHRHistoryIfNeeded()

        if health.syncRoute == .shortcuts {
            _ = await exportForShortcuts(trigger: .fullSync)
        } else {
            await health.writeFullBackfill(
                store: store,
                computedDeviceId: compId,
                days: max(days, 7),
                includeBodyTemp: includeBodyTemp,
                includeSpo2: includeSpo2,
                includeWorkouts: includeWorkouts,
                includeSleep: includeSleep,
                deepSleepHrvOnly: deepSleepHrvOnly,
                exportHrvAsRmssd: exportHrvAsRmssd
            )
        }
        await refreshPipelineDiagnostics()
        monitor.recordFreshSync()
        pushWidgetSnapshot()
        if health.syncRoute == .shortcuts {
            appendLog("Scored \(dailies.count) day(s), \(allSleeps.count) sleep(s) → Shortcuts export (\(lastShortcutExportSummary)).")
        } else {
            appendLog("Scored \(dailies.count) day(s), \(allSleeps.count) sleep(s), \(allWorkouts.count) workout(s) → Apple Health (HR24h=\(diagHR24h), RR24h=\(diagRR24h), HRV buckets=\(health.writtenHRVBucketCount), \(health.lastHRVFilterSummary)).")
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
        // Flush any buffered live 1 Hz HR & R-R samples into SQLite first so manual exports
        // ("Export Now" / "Run Shortcut") include the latest completed minute immediately.
        if !liveHRBuffer.isEmpty || !liveRRBuffer.isEmpty {
            let hrBatch = liveHRBuffer
            let rrBatch = liveRRBuffer
            liveHRBuffer.removeAll(keepingCapacity: true)
            liveRRBuffer.removeAll(keepingCapacity: true)
            _ = await persistStreams(Streams(hr: hrBatch, rr: rrBatch))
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
                includeBodyTemp: includeBodyTemp,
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

    func refreshPipelineDiagnostics() async {
        guard let store else { return }
        let nowTs = Int(Date().timeIntervalSince1970)
        diagHR24h = (try? await store.hrSamples(deviceId: activeDeviceId, from: nowTs - 86_400, to: nowTs, limit: 200_000).count) ?? 0
        diagRR24h = (try? await store.rrIntervals(deviceId: activeDeviceId, from: nowTs - 86_400, to: nowTs, limit: 300_000).count) ?? 0
        diagSleeps48h = (try? await store.sleepSessions(deviceId: activeComputedDeviceId, from: nowTs - 48 * 3600, to: nowTs, limit: 50).count) ?? 0
    }

    /// Exports the full local SQLite store (raw HR, R-R, sleep stages, gravity, steps, SpO₂,
    /// respiratory rate, skin temp, band sleep state, workouts) plus a pre-analyzed `summary.json`
    /// and sync logs into a single `.zip` archive ready for the iOS Share Sheet.
    func exportDiagnosticBundle() async throws -> URL {
        guard let store, let dbURL else {
            throw NSError(
                domain: "RelaySync.DiagnosticExporter",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Local database is not ready yet."]
            )
        }
        // Flush any buffered live HR/R-R beats into SQLite before snapshotting.
        if !liveHRBuffer.isEmpty || !liveRRBuffer.isEmpty {
            let streams = Streams(hr: liveHRBuffer, rr: liveRRBuffer)
            liveHRBuffer.removeAll(keepingCapacity: true)
            liveRRBuffer.removeAll(keepingCapacity: true)
            _ = await persistStreams(streams)
        }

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
            coexistWithWhoopApp: coexistWithWhoopApp,
            deepSleepHrvOnly: deepSleepHrvOnly,
            exportHrvAsRmssd: exportHrvAsRmssd,
            includeSleep: includeSleep,
            includeSpo2: includeSpo2,
            includeBodyTemp: includeBodyTemp,
            includeWorkouts: includeWorkouts,
            liveCadenceSeconds: liveCadence.rawValue
        )
        let healthSync = DiagnosticExporter.HealthSyncSnapshot(
            authState: String(describing: health.authState),
            lastHRVFilterSummary: health.lastHRVFilterSummary,
            writtenHRVBucketCount: health.writtenHRVBucketCount,
            lastLiveWriteAt: health.lastLiveWriteAt.map { isoFmt.string(from: $0) },
            lastFullWriteAt: health.lastFullWriteAt.map { isoFmt.string(from: $0) },
            lastError: health.lastError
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
            logs: snapshotLogs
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
                lastSyncAt: health.lastLiveWriteAt ?? health.lastFullWriteAt ?? ble.lastFrameAt,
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
                task.setTaskCompleted(success: true)
            }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.rescoreTaskId, using: nil) { [weak self] task in
            Task { @MainActor in
                self?.scheduleBackgroundTasks()
                await self?.rescoreAndSyncFull(days: 3)
                task.setTaskCompleted(success: true)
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

    @discardableResult
    private func persistStreams(_ streams: Streams) async -> Bool {
        guard let store else { return false }
        do {
            _ = try await store.insert(streams, deviceId: activeDeviceId)
            return true
        } catch {
            appendLog("SQLite insert error: \(error.localizedDescription)")
            return false
        }
    }

    private func loadLatestDaily() async {
        guard let store else { return }
        let to = BevelHealthKitWriter.dayString(Date())
        let fromDate = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        let from = BevelHealthKitWriter.dayString(fromDate)
        let rows = (try? await store.dailyMetrics(deviceId: activeComputedDeviceId, from: from, to: to)) ?? []
        latestDaily = Spo2Scoring.resolveDashboardDaily(days: rows)
        await seedLiveHRHistoryIfNeeded()
    }

    private func seedLiveHRHistoryIfNeeded() async {
        guard liveHRHistory.count < 2, let store else { return }
        let nowTs = Int(Date().timeIntervalSince1970)
        if let recent1Hz = try? await store.hrBuckets(
            deviceId: activeDeviceId,
            from: nowTs - 600,
            to: nowTs + 5,
            bucketSeconds: 1
        ), recent1Hz.count >= 2 {
            let recentSlice = Array(recent1Hz.suffix(48))
            liveHRHistory = recentSlice.map { Int($0.bpm.rounded()) }
            if let newest = recentSlice.last {
                lastLiveHRSecond = max(lastLiveHRSecond ?? newest.ts, newest.ts)
            }
            return
        }
        if let recentMinutes = try? await store.hrBuckets(
            deviceId: activeDeviceId,
            from: nowTs - 12 * 3600,
            to: nowTs + 5,
            bucketSeconds: 60
        ), !recentMinutes.isEmpty {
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
