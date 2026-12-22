import CryptoKit
import Foundation
import HealthKit
import WhoopProtocol
import WhoopStore
import StrandAnalytics
import StrandImport

extension HKError {
    var isMissingOrPrivateRead: Bool {
        [.errorNoData, .errorAuthorizationDenied, .errorAuthorizationNotDetermined].contains(code)
    }
}

@MainActor
final class HealthKitWriter: ObservableObject {

    enum AuthState: Equatable {
        case unknown
        case unavailable
        case authorized
        case denied
    }

    @Published private(set) var authState: AuthState = .unknown
    @Published private(set) var canRequestHealthAccess = false
    @Published private(set) var lastLiveWriteAt: Date?
    @Published private(set) var lastFullWriteAt: Date?
    @Published private(set) var liveSamplesWrittenToday: Int = 0
    @Published private(set) var writtenHRVBucketCount: Int = 0
    @Published private(set) var energySetup: EnergySetup?
    @Published private var authorizationError: String?
    @Published private var profileError: String?
    @Published private var energyPermissionNotice: String?
    private(set) var lastLiveActiveEnergy: DiagnosticExporter.ActiveEnergyWindow?
    private(set) var lastDailyActiveEnergy: DiagnosticExporter.ActiveEnergyWindow?

    private enum Write: String {
        case energy = "Could not sync calorie estimates"
        case steps = "Apple Health step sync failed"
        case live = "Live Apple Health write failed"
        case backfill = "Full Apple Health sync failed"
    }

    private struct Failure {
        let message: String
        let locked: Bool
        let from: Date?
    }

    // A lock can interrupt a Health query, or prevent a later day from even being evaluated.
    private struct PendingEnergy: Codable, Equatable {
        var queries = IndexSet()
        var unprocessed = IndexSet()
        // A resting read can fail after we found activity but before we asked Health about it.
        var awaitingRead: IndexSet?
        var overlapChecks: IndexSet?
        var cleanup: IndexSet?
        var inputs: EnergyExport.Inputs?
        var retiring: Set<UUID>?
        var hasAttemptedWork: Bool { !queries.isEmpty || !(cleanup?.isEmpty ?? true) }
        var isEmpty: Bool {
            !hasAttemptedWork && unprocessed.isEmpty && (awaitingRead?.isEmpty ?? true) && (overlapChecks?.isEmpty ?? true)
        }

        var ranges: IndexSet {
            var result = queries.union(unprocessed)
            if let awaitingRead { result.formUnion(awaitingRead) }
            if let overlapChecks { result.formUnion(overlapChecks) }
            if let cleanup { result.formUnion(cleanup) }
            return result
        }

        mutating func require(_ evidence: EnergyExport.Inputs) {
            guard !evidence.required.isEmpty else { return }
            if inputs == nil { inputs = evidence }
            else { inputs?.include(evidence) }
        }

        mutating func confirm(_ checks: EnergyExport.Reconciliation, active: Bool, onSource: Bool, allDay: Bool) {
            let evidence = active ? checks.activity : checks.strapRest
            cleanup?.subtract(active ? checks.activeCleanup : checks.resting)
            var done = evidence.covered
            if active {
                overlapChecks?.subtract(checks.cachedActivity.union(checks.activeCleanup))
                if onSource { done.formUnion(checks.active) }
            } else if onSource || allDay {
                done.formUnion(checks.resting)
                unprocessed.subtract(checks.resting)
            }
            if var inputs {
                for (key, needed) in inputs.required {
                    let replay = active && needed.needsChange ? evidence.changes : evidence.observed
                    let matched = needed.confirmed(in: checks.confirmedIDs)
                    let applied = replay.required[key].map { $0.count >= needed.count } == true
                    let removed = key.signal == .exclusion && checks.absent.contains(key.start)
                    let superseded = active ? onSource && checks.excluded.contains(key.start) : allDay && checks.resting.contains(key.start)
                    if matched || removed || superseded || evidence.covered.contains(key.start) || (onSource && applied) {
                        inputs.required[key] = nil
                        done.insert(integersIn: key.start..<(key.start + 60))
                    }
                }
                for key in inputs.required.keys { done.remove(integersIn: key.start..<(key.start + 60)) }
                self.inputs = inputs.required.isEmpty ? nil : inputs
            }
            queries.subtract(done)
            awaitingRead?.subtract(done)
        }
    }

    private struct VitalID: Codable, Hashable {
        let metric: String
        let day: String

        var key: String { HealthWriteback.appleHealthVitalKey(metricId: metric, day: day) }
    }

    private struct Backfill {
        let source: String
        var vitals: Set<VitalID> = []
        var heartMinutes = IndexSet()
        var energyCleanup: [String: IndexSet] = [:]
        var energySaves: [String: IndexSet] = [:]
        var energyInputs: [String: EnergyExport.Inputs] = [:]
        var retiringActivity = Set<UUID>()

        var isEmpty: Bool { heartMinutes.isEmpty && vitals.isEmpty && energyCleanup.isEmpty && energySaves.isEmpty }

        static func energyWindows(_ samples: [HKQuantitySample]) -> [String: IndexSet] {
            var windows: [String: IndexSet] = [:]
            for sample in samples {
                let start = Int(sample.startDate.timeIntervalSince1970)
                let end = Int(sample.endDate.timeIntervalSince1970)
                windows[sample.quantityType.identifier, default: IndexSet()].insert(integersIn: start..<end)
            }
            return windows
        }
    }

    // Retry metadata only. No pulse, step or calorie values leave the protected credit store.
    private struct PendingWrites: Codable, Equatable {
        var heartMinutes = IndexSet()
        var energy: [String: PendingEnergy] = [:]
        var vitals: Set<VitalID>?
        var restingChecked: IndexSet?

        var hasPendingWrites: Bool { !heartMinutes.isEmpty || !energy.isEmpty || !(vitals?.isEmpty ?? true) }

        mutating func include(_ batch: Backfill) {
            heartMinutes.formUnion(batch.heartMinutes)
            if !batch.vitals.isEmpty { vitals = (vitals ?? []).union(batch.vitals) }
            for (type, ranges) in batch.energySaves {
                var missed = energy[type] ?? PendingEnergy()
                if type == EnergyExport.active.identifier {
                    missed.cleanup = (missed.cleanup ?? []).union(ranges)
                } else {
                    missed.queries.formUnion(ranges)
                }
                energy[type] = missed
            }
            for (type, inputs) in batch.energyInputs where !inputs.required.isEmpty {
                var missed = energy[type] ?? PendingEnergy()
                missed.require(inputs)
                for key in inputs.required.keys {
                    missed.queries.insert(integersIn: key.start..<(key.start + 60))
                }
                energy[type] = missed
            }
            for (type, ranges) in batch.energyCleanup {
                var missed = energy[type] ?? PendingEnergy()
                missed.cleanup = (missed.cleanup ?? []).union(ranges)
                if type == EnergyExport.active.identifier, !batch.retiringActivity.isEmpty {
                    missed.retiring = (missed.retiring ?? []).union(batch.retiringActivity)
                }
                energy[type] = missed
            }
        }
    }

    @Published private var failures: [Write: Failure] = [:]
    @Published private var retries: [String: PendingWrites] = [:]
    @Published private var retryError: String?
    private var inFlightBackfills: [UUID: Backfill] = [:]
    private static let retryFile = "health-retries.json"
    private var retryFileLoaded = false
    private var pending: PendingWrites {
        var result = retries[deviceId] ?? PendingWrites()
        guard let start = energySetup?.allDayStart else { return result }
        // All day is profile-wide. Before consent, only an exact overlap can be rechecked.
        let key = EnergyExport.resting.identifier
        for (owner, state) in retries where owner != deviceId {
            guard let missed = state.energy[key] else { continue }
            var due = missed.queries
            due.remove(integersIn: 0..<start)
            if !due.isEmpty { result.energy[key, default: PendingEnergy()].queries.formUnion(due) }
            if let cleanup = missed.cleanup, !cleanup.isEmpty {
                result.include(Backfill(source: owner, energyCleanup: [key: cleanup]))
            }
        }
        return result
    }
    private var pendingVitals: Set<VitalID> { pending.vitals ?? [] }

    private var hasPendingEnergy: Bool { retries.values.contains { !$0.energy.isEmpty } }

    // Show unfinished activity without scheduling it on the wrong strap.
    private var otherActivityStrap: String? {
        guard let owner = retries.first(where: { id, state in
            id != deviceId && state.energy[EnergyExport.active.identifier]?.hasAttemptedWork == true
        })?.key else { return nil }
        let family = DeviceFamily.allCases.first { StrapProtocolAdapter.storeDeviceId(for: $0) == owner }
        return family.map { StrapProtocolAdapter.displayName(for: $0) } ?? "other strap"
    }

    var syncWarning: String? {
        if !pending.hasPendingWrites, failures.isEmpty, retryError == nil, let strap = otherActivityStrap {
            return "Active Energy is waiting for your \(strap)."
        }
        guard pending.hasPendingWrites || hasPendingEnergy || !failures.isEmpty || retryError != nil else { return nil }
        return "Some readings haven't synced to Apple Health yet."
    }

    var energyNotice: String? {
        if let profileError { return profileError }
        if let issue = failures[.energy], issue.locked { return issue.message }
        if let notice = energyPermissionNotice ?? failures[.energy]?.message { return notice }
        if pending.energy.isEmpty, let strap = otherActivityStrap {
            return "To finish syncing Active Energy, connect your \(strap) and tap Sync Now."
        }
        return hasPendingEnergy ? "Some calorie estimates haven't synced to Apple Health yet." : nil
    }
    var lastError: String? {
        let writeError = failures[.steps]?.message ?? failures[.live]?.message ?? failures[.backfill]?.message
        return retryError ?? authorizationError ?? energyNotice ?? writeError ?? syncWarning
    }
    var needsUnlockRetry: Bool {
        profileError != nil || retryError != nil || pending.hasPendingWrites || failures.values.contains(where: \.locked)
    }
    var needsBackfill: Bool {
        failures[.backfill] != nil || !pending.heartMinutes.isEmpty || !pendingVitals.isEmpty
            || (!pending.energy.isEmpty && writableEnergy.contains { pending.energy[$0.identifier] != nil })
            || !pendingAllDay(before: Calendar.current.startOfDay(for: Date())).isEmpty
    }

    var pendingTemperatureDays: Set<Date> {
        guard bodyTemperatureAccess == .sharingAuthorized else { return [] }
        return Set(pendingVitals.compactMap {
            $0.metric == HKQuantityTypeIdentifier.bodyTemperature.rawValue ? Self.date(from: $0.day) : nil
        })
    }

    // Resting Energy belongs to the profile. A sync on either strap can fill a gap.
    private var restingChecked: IndexSet {
        retries.values.reduce(into: IndexSet()) { result, state in
            if let checked = state.restingChecked { result.formUnion(checked) }
        }
    }

    private func pendingAllDay(before date: Date) -> IndexSet {
        guard let start = energySetup?.allDayStart, writableEnergy.contains(EnergyExport.resting) else { return [] }
        let end = Int(date.timeIntervalSince1970)
        let eligible = IndexSet(integersIn: min(start, end)..<end)
        var missing = eligible.subtracting(restingChecked)
        if let missed = pending.energy[EnergyExport.resting.identifier] {
            missing.formUnion(eligible.intersection(missed.queries.union(missed.unprocessed)))
            if let cleanup = missed.cleanup {
                missing.formUnion(cleanup.intersection(IndexSet(integersIn: 0..<end)))
            }
        }
        return missing
    }

    func pendingEnergyDays(through now: Date, calendar: Calendar, only metric: HKQuantityType? = nil) -> Set<Date> {
        var ranges = IndexSet()
        for type in writableEnergy where metric == nil || type == metric {
            guard let missed = pending.energy[type.identifier] else { continue }
            ranges.formUnion(missed.ranges)
        }
        var dates = Set<Date>()
        for range in ranges.rangeView {
            var date = Date(timeIntervalSince1970: TimeInterval(range.lowerBound))
            let end = Date(timeIntervalSince1970: TimeInterval(range.upperBound))
            while date < end, date <= now, let day = calendar.dateInterval(of: .day, for: date) {
                dates.insert(day.start)
                date = day.end
            }
        }
        return dates
    }

    func catchUpAllDay(store: WhoopStore, before cutoff: Date, calendar: Calendar, excluding scheduled: Set<Date>) async -> Int {
        guard retryFileLoaded, let setup = energySetup, setup.allDayStart != nil else { return 0 }
        let source = deviceId
        var written = 0
        // Checkpoint one local-day slice at a time. The rest stays implicit, even on a long absence.
        for gap in pendingAllDay(before: cutoff).rangeView {
            var start = gap.lowerBound
            while start < gap.upperBound {
                guard !Task.isCancelled, source == deviceId, setup == energySetup,
                      writableEnergy.contains(EnergyExport.resting) else { return written }
                let date = Date(timeIntervalSince1970: TimeInterval(start))
                guard let day = calendar.dateInterval(of: .day, for: date) else {
                    recordFailure(HKError(.errorInvalidArgument), for: .energy)
                    return written
                }
                let range = start..<min(gap.upperBound, Int(day.end.timeIntervalSince1970))
                start = range.upperBound
                guard !scheduled.contains(day.start) else { continue }
                written += await writeEnergy(store: store, allDayOnly: true) { _ in [.init(range: range)] }
                // A slice already saved by RelaySync succeeds without writing new samples.
                if retryError != nil || pendingAllDay(before: cutoff).intersects(integersIn: range) { return written }
            }
        }
        return written
    }

    private func loadRetries() {
        do {
            let data = try Data(contentsOf: energyDirectory.appending(path: Self.retryFile))
            retries = try JSONDecoder().decode([String: PendingWrites].self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            retries = [:]
        } catch {
            retryError = "RelaySync couldn't read the list of missed Apple Health updates. Unlock your iPhone and reopen RelaySync."
            return
        }
        retryFileLoaded = true
        retryError = nil
    }

    private var retryCheckpoint: [String: PendingWrites] {
        // Other writes can refresh this file during a HealthKit await. Keep every active
        // batch on disk without showing an in-progress save as a failed sync.
        var checkpoint = retries
        for batch in inFlightBackfills.values where !batch.isEmpty {
            checkpoint[batch.source, default: PendingWrites()].include(batch)
        }
        return checkpoint
    }

    @discardableResult
    private func saveRetries() -> Error? {
        do {
            try EnergySetup.saveProtected(retryCheckpoint, named: Self.retryFile, in: energyDirectory)
            retryError = nil
            return nil
        } catch {
            retryError = "RelaySync couldn't save the list of missed Apple Health updates. Keep the app open and try syncing again."
            return error
        }
    }

    private func updateRetries(for source: String, checkpointChanged: Bool = false, _ change: (inout PendingWrites) -> Void) {
        let previous = retries[source] ?? PendingWrites()
        var next = previous
        change(&next)
        guard next != previous || checkpointChanged else { return }
        retries[source] = next.hasPendingWrites || next.restingChecked != nil ? next : nil
        saveRetries()
    }

    private func recordFailure(_ error: Error, for write: Write, from: Date? = nil) {
        let locked = (error as? HKError)?.code == .errorDatabaseInaccessible
        let detail = locked ? "Apple Health was locked. RelaySync will retry after you unlock your iPhone or reopen the app." : error.localizedDescription
        failures[write] = Failure(message: "\(write.rawValue): \(detail)", locked: locked,
                                  from: [from, failures[write]?.from].compactMap { $0 }.min())
    }

    private static let bodyTempKey = "wbs.includeBodyTemp"
    @Published var includeBodyTemp: Bool {
        didSet {
            UserDefaults.standard.set(includeBodyTemp, forKey: Self.bodyTempKey)
            refreshAuthStatus()
        }
    }

    var supportsBodyTemperature: Bool {
        deviceId == StrapProtocolAdapter.storeDeviceId(for: .whoop5)
    }

    private var bodyTemperatureType: HKQuantityType? {
        includeBodyTemp && supportsBodyTemperature ? HKQuantityType(.bodyTemperature) : nil
    }

    var bodyTemperatureAccess: HKAuthorizationStatus? {
        guard Self.installedSyncRoute == .direct, let type = bodyTemperatureType else { return nil }
        return healthStore.authorizationStatus(for: type)
    }

    private func canWriteVital(_ type: HKQuantityType) -> Bool {
        if type == HKQuantityType(.bodyTemperature) { return bodyTemperatureAccess == .sharingAuthorized }
        return healthStore.authorizationStatus(for: type) == .sharingAuthorized
    }

    var showsHealthAccessCard: Bool {
        guard authState == .authorized else { return true }
        guard canRequestHealthAccess else { return false }
        if bodyTemperatureAccess == .notDetermined { return true }
        guard let recovery = Self.recoveryHRVType else { return false }
        return healthStore.authorizationStatus(for: recovery) == .notDetermined
    }

    var lastSyncAt: Date? {
        guard authState == .authorized, syncWarning == nil else { return nil }
        return [lastLiveWriteAt, lastFullWriteAt].compactMap { $0 }.max()
    }

    private static let installedSyncRoute: HealthSyncRoute = {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-PREVIEW_SHORTCUTS") {
            return .shortcuts
        }
        #endif
        let profileURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        let profileData = profileURL.flatMap { try? Data(contentsOf: $0) }
        return HealthSyncRoute.resolve(
            profileData: profileData,
            healthDataAvailable: HKHealthStore.isHealthDataAvailable()
        )
    }()

    var syncRoute: HealthSyncRoute { Self.installedSyncRoute }
    private lazy var healthStore = HKHealthStore()
    typealias RestingPulseQuery = (HKHealthStore, Range<Date>) async throws -> [(sample: HKQuantitySample, fromThisApp: Bool)]
    private let restingPulseQuery: RestingPulseQuery
    typealias EnergyQuery = (HKHealthStore, Date, Date, Set<HKQuantityType>) async throws -> EnergyExport.History
    private let energyQuery: EnergyQuery
    private let energyDirectory: URL
    private(set) var deviceId: String

    /// Updates the active HealthKit cursor namespace when switching between WHOOP 4.0 and 5.0 / MG.
    func setActiveDeviceId(_ newDeviceId: String) {
        guard deviceId != newDeviceId else { return }
        deviceId = newDeviceId
        failures.removeAll()
        lastLiveActiveEnergy = nil
        lastDailyActiveEnergy = nil
        refreshAuthStatus()
    }

    // Cursor keys in UserDefaults so live writes stay fast & idempotent.
    private var hrCursorKey: String { "wbs.hrCursor.v1.\(deviceId)" }
    private var rrSeriesCursorKey: String { "wbs.rrSeriesCursor.v1.\(deviceId)" }
    private var writtenRRBucketsKey: String { "wbs.writtenRRBuckets.v11.\(deviceId)" }
    private var recoveryProgressKey: String { "wbs.recoveryProgress.v1.\(deviceId)" }
    // Reconsider nights that the old, truncated reader could mark complete without writing anything.
    private var prunedSleepNightsKey: String { "wbs.prunedSleepNights.v12.\(deviceId)" }
    private var isWritingSteps = false
    private var isWritingHRV = false
    private var hrvFilterRevision = 0
    @Published private(set) var lastHRVFilterSummary: String = ""

    /// Re-evaluate scored nights, not daytime windows or the next two-hour live sync.
    func invalidateHRVFilter() {
        hrvFilterRevision += 1
        UserDefaults.standard.removeObject(forKey: prunedSleepNightsKey)
    }

    init(deviceId: String, healthStore: HKHealthStore? = nil,
         restingPulseQuery: @escaping RestingPulseQuery = HealthKitWriter.queryRestingPulse,
         energyDirectory: URL = EnergySetup.directory,
         energyQuery: @escaping EnergyQuery = HealthKitWriter.queryEnergyHistory) {
        self.deviceId = deviceId
        self.restingPulseQuery = restingPulseQuery
        self.energyDirectory = energyDirectory
        self.energyQuery = energyQuery
        includeBodyTemp = UserDefaults.standard.bool(forKey: Self.bodyTempKey)
        if let healthStore { self.healthStore = healthStore }
        if Self.installedSyncRoute == .direct {
            loadProfile()
            loadRetries()
        }
        refreshAuthStatus()
    }

    private func loadProfile() {
        do {
            energySetup = try EnergySetup.load(in: energyDirectory)
            profileError = nil
        } catch {
            profileError = "Could not load your calorie profile: \(error.localizedDescription)"
        }
    }

    func resumeHealthAccess() {
        if profileError != nil { loadProfile() }
        if Self.installedSyncRoute == .direct {
            if !retryFileLoaded { loadRetries() }
            else if retryError != nil { saveRetries() }
        }
        refreshAuthStatus()
    }

    private static let recoveryHRVType: HKQuantityType? = {
        guard #available(iOS 27.0, *) else { return nil }
        // Resolve at runtime so builds made with the iOS 26 SDK also work on iOS 27.
        return HKObjectType.quantityType(forIdentifier: .init(rawValue: "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"))
    }()

    private var shareTypes: Set<HKSampleType> {
        let quantityIds: [HKQuantityTypeIdentifier] = [
            .heartRate,
            .restingHeartRate,
            .heartRateVariabilitySDNN,
            .oxygenSaturation,
            .respiratoryRate,
            .stepCount,
            .activeEnergyBurned,
        ]
        var types = Set<HKSampleType>()
        for id in quantityIds {
            if let q = HKObjectType.quantityType(forIdentifier: id) { types.insert(q) }
        }
        if let recovery = Self.recoveryHRVType { types.insert(recovery) }
        if let bodyTemperatureType { types.insert(bodyTemperatureType) }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            types.insert(sleep)
        }
        types.insert(HKSeriesType.heartbeat())
        types.insert(HKObjectType.workoutType())
        return types
    }

    func requestAuthorization(forCalorieProfile: Bool = false) async {
        guard Self.installedSyncRoute == .direct else {
            authState = .unavailable
            return
        }
        do {
            if forCalorieProfile {
                let weight = HKQuantityType(.bodyMass)
                let height = HKQuantityType(.height)
                try await healthStore.requestAuthorization(
                    toShare: [weight, height, EnergyExport.active, EnergyExport.resting],
                    read: [weight, height, HKCharacteristicType(.dateOfBirth), HKCharacteristicType(.biologicalSex)]
                )
            } else {
                try await healthStore.requestAuthorization(toShare: shareTypes, read: [])
            }
            refreshAuthStatus()
            authorizationError = nil
        } catch {
            refreshAuthStatus()
            authorizationError = "HealthKit authorization failed: \(error.localizedDescription)"
        }
    }

    func refreshAuthStatus() {
        guard Self.installedSyncRoute == .direct else {
            authState = .unavailable
            return
        }
        let permissions = shareTypes.map { healthStore.authorizationStatus(for: $0) }
        canRequestHealthAccess = permissions.contains(.notDetermined)
        if permissions.contains(.sharingAuthorized) || writableEnergy.contains(EnergyExport.resting) {
            authState = .authorized
        } else {
            authState = canRequestHealthAccess ? .unknown : .denied
        }
        energyPermissionNotice = energySetup?.permissionNotice(allowed: writableEnergy)
    }

    // MARK: - Calorie profile

    func energyPrefill() async -> (values: EnergySetup, notice: String?) {
        guard Self.installedSyncRoute == .direct else { return (EnergySetup(), "Apple Health is unavailable.") }
        var notice: String?
        func field<T>(_ read: () async throws -> T?) async -> T? {
            do {
                return try await read()
            } catch let error as HKError where error.isMissingOrPrivateRead {
                // HealthKit intentionally doesn't distinguish a private value from a missing one.
                return nil
            } catch {
                notice = "RelaySync couldn't read all your details from Apple Health. Check the fields above and enter any missing values."
                return nil
            }
        }
        func latest(_ id: HKQuantityTypeIdentifier) async throws -> HKQuantity? {
            let past = HKQuery.predicateForSamples(withStart: nil, end: Date(), options: .strictEndDate)
            let query = HKSampleQueryDescriptor<HKQuantitySample>(
                predicates: [.quantitySample(type: HKQuantityType(id), predicate: past)],
                sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)], limit: 1
            )
            return try await query.result(for: healthStore).first?.quantity
        }
        let weight = await field { try await latest(.bodyMass) }
        let height = await field { try await latest(.height) }
        let birthday = await field { try healthStore.dateOfBirthComponents() }
        let sex = await field { try healthStore.biologicalSex().biologicalSex }
        return (EnergySetup(weight: weight, height: height, birthday: birthday, sex: sex), notice)
    }

    func saveEnergySetup(_ updated: EnergySetup, from original: EnergySetup) async throws -> String? {
        guard Self.installedSyncRoute == .direct else { throw HKError(.errorHealthDataUnavailable) }
        guard updated.profile != nil else { throw EnergySetup.InvalidProfile() }
        var reads = Set<HKObjectType>()
        if updated.sleepStart != nil, energySetup?.sleepStart == nil {
            reads.insert(HKCategoryType(.sleepAnalysis))
        }
        if updated.healthPulseStart != nil, energySetup?.healthPulseStart == nil {
            reads.insert(HKQuantityType(.restingHeartRate))
        }
        if !reads.isEmpty { try await healthStore.requestAuthorization(toShare: [], read: reads) }
        try updated.save(in: energyDirectory)
        let enabled = Set(updated.exportTypes.map(\.identifier))
        let checkedBeforeChange = restingChecked
        for source in retries.keys {
            updateRetries(for: source) {
                $0.energy = $0.energy.filter { enabled.contains($0.key) }
                if !updated.estimatesResting {
                    $0.restingChecked = nil
                } else if let start = updated.allDayStart, start != energySetup?.allDayStart {
                    let earlier = IndexSet(integersIn: 0..<start)
                    $0.restingChecked?.formIntersection(earlier)
                    let key = EnergyExport.resting.identifier
                    if var missed = $0.energy[key] {
                        // An interrupted read can still owe an overlap check for previously
                        // synced minutes, but it must never turn into a pre-consent save.
                        let prior = missed.queries.intersection(earlier).intersection(checkedBeforeChange)
                        if !prior.isEmpty { missed.cleanup = (missed.cleanup ?? []).union(prior) }
                        $0.restingChecked?.subtract(missed.queries)
                        missed.queries.subtract(earlier)
                        missed.unprocessed.subtract(earlier)
                        missed.inputs = nil
                        $0.energy[key] = missed.isEmpty ? nil : missed
                    }
                }
            }
        }
        energySetup = updated
        if pending.energy.isEmpty { failures[.energy] = nil }
        if !updated.estimatesActive {
            lastLiveActiveEnergy = nil
            lastDailyActiveEnergy = nil
        }
        profileError = nil
        energyPermissionNotice = updated.permissionNotice(allowed: writableEnergy)
        var notices: [String] = []
        do {
            let denied = try await updated.writeMeasurements(
                from: original,
                allowed: { healthStore.authorizationStatus(for: $0) == .sharingAuthorized },
                save: { try await healthStore.save($0) }
            )
            if !denied.isEmpty {
                notices.append("Allow \(denied.joined(separator: " and ")) writes to update Apple Health too.")
            }
        } catch {
            notices.append("Apple Health could not save your measurements: \(error.localizedDescription)")
        }
        if let energyPermissionNotice { notices.append(energyPermissionNotice) }
        return notices.isEmpty ? nil : "Saved in RelaySync. " + notices.joined(separator: " ")
    }

    private var writableEnergy: Set<HKQuantityType> {
        Set([EnergyExport.resting, EnergyExport.active].filter {
            healthStore.authorizationStatus(for: $0) == .sharingAuthorized
        })
    }

    func stepPreview(store: WhoopStore, computedDeviceId: String, profile: EnergyProfile) async throws -> EnergyExport.StepPreview {
        guard Self.installedSyncRoute == .direct else { throw HKError(.errorHealthDataUnavailable) }
        let now = Date()
        let midnight = Calendar.current.startOfDay(for: now)
        let range = Int(midnight.timeIntervalSince1970)..<Int(now.timeIntervalSince1970)
        let source = deviceId
        var day = EnergyExport.Day(range: range)
        day.steps = try await Self.energySteps(store: store, deviceId: source, in: range)
        try await Self.addActivityContext(to: &day, store: store, deviceId: source, computedDeviceId: computedDeviceId)
        try Task.checkCancellation()
        guard deviceId == source else { throw CancellationError() }
        return EnergyExport.preview(day, profile: profile)
    }

    private nonisolated static func queryRestingPulse(_ store: HKHealthStore, in range: Range<Date>) async throws
        -> [(sample: HKQuantitySample, fromThisApp: Bool)] {
        let window = HKQuery.predicateForSamples(withStart: range.lowerBound, end: range.upperBound, options: .strictStartDate)
        let query = HKSampleQueryDescriptor<HKQuantitySample>(
            predicates: [.quantitySample(type: HKQuantityType(.restingHeartRate), predicate: window)],
            sortDescriptors: []
        )
        let source = HKSource.default()
        return try await query.result(for: store).map { ($0, $0.sourceRevision.source == source) }
    }

    private func restingPulseForEnergy(_ day: EnergyExport.Day, since consent: Int) async throws -> Int? {
        guard let night = day.primaryNight, night.upperBound > consent,
              day.readings.contains(where: { $0.ts >= consent && EnergyProfile.validPulse.contains($0.bpm) }) else { return nil }
        let start = Date(timeIntervalSince1970: TimeInterval(max(night.lowerBound, consent)))
        let end = Date(timeIntervalSince1970: TimeInterval(night.upperBound))
        do {
            let rows = try await restingPulseQuery(healthStore, start..<end)
            let unit = HKUnit.count().unitDivided(by: .minute())
            for (sample, own) in rows.sorted(by: { $0.sample.startDate > $1.sample.startDate }) {
                guard !own, (start..<end).contains(sample.startDate), sample.endDate <= end else { continue }
                let bpm = sample.quantity.doubleValue(for: unit)
                guard bpm.isFinite, (30...120).contains(bpm) else { continue }
                return Int(bpm.rounded())
            }
        } catch let error as HKError where error.isMissingOrPrivateRead || error.code == .errorHealthDataUnavailable {
            // A private resting pulse is optional. Keep the strap's baseline, if any.
            return nil
        }
        return nil
    }

    private func sleepForEnergy(in range: Range<Date>) async throws -> [HKCategorySample] {
        let window = HKQuery.predicateForSamples(withStart: range.lowerBound, end: range.upperBound, options: [])
        let query = HKSampleQueryDescriptor<HKCategorySample>(
            predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: window)],
            sortDescriptors: []
        )
        // Health can return our own sleep estimates even when access to other sources is off.
        let source = HKSource.default()
        return try await query.result(for: healthStore).filter { $0.sourceRevision.source != source }
    }

    private func energyHistory(from start: Date, to end: Date, types: Set<HKQuantityType>) async throws -> EnergyExport.History {
        try await energyQuery(healthStore, start, end, types)
    }

    private nonisolated static func queryEnergyHistory(_ healthStore: HKHealthStore, from start: Date, to end: Date,
                                                      types: Set<HKQuantityType>) async throws -> EnergyExport.History {
        let source = HKSource.default()
        let window = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end, options: []),
            HKQuery.predicateForObjects(from: source)
        ])
        let query = HKSampleQueryDescriptor<HKQuantitySample>(
            predicates: types.map { .quantitySample(type: $0, predicate: window) },
            sortDescriptors: []
        )
        var history = EnergyExport.History()
        for sample in try await query.result(for: healthStore) {
            history.record(sample, fromThisApp: sample.sourceRevision.source == source)
        }
        if types.contains(EnergyExport.active), healthStore.authorizationStatus(for: .workoutType()) == .sharingAuthorized {
            let workouts = HKSampleQueryDescriptor<HKWorkout>(predicates: [.workout(window)], sortDescriptors: [])
            for workout in try await workouts.result(for: healthStore) {
                let energy = workout.statistics(for: EnergyExport.active)?.sumQuantity()
                history.recordWorkout(workout.startDate..<workout.endDate,
                                      fromThisApp: workout.sourceRevision.source == source,
                                      activeKcal: energy?.doubleValue(for: .kilocalorie()))
            }
        }
        return history
    }

    static func energySteps(store: WhoopStore, deviceId: String, in range: Range<Int>) async throws -> [StepSample] {
        guard deviceId == StrapProtocolAdapter.storeDeviceId(for: .whoop5), !range.isEmpty else { return [] }
        var rows = try await store.stepSamples(deviceId: deviceId, from: range.lowerBound,
                                               to: range.upperBound - 1, limit: range.count)
        if let first = rows.first, let prior = try await store.stepSampleBefore(deviceId: deviceId, before: first.ts),
           first.ts == prior.ts + 1 || Calendar.current.isDate(
            Date(timeIntervalSince1970: TimeInterval(prior.ts)),
            inSameDayAs: Date(timeIntervalSince1970: TimeInterval(first.ts))
           ) {
            rows.insert(prior, at: 0)
        }
        return rows
    }

    static func addActivityContext(to day: inout EnergyExport.Day, store: WhoopStore, deviceId: String,
                                   computedDeviceId: String, rescored: [CachedSleepSession] = []) async throws {
        let range = day.range
        guard !range.isEmpty else { return }
        // These store queries select by start, so include sessions already in progress at midnight.
        let from = range.lowerBound - 86_400
        let to = range.upperBound - 1
        let events = try await store.events(deviceId: deviceId, from: from, to: range.upperBound, limit: Int.max)
        let gaps = AnalyticsEngine.offWristIntervals(events: events, windowEnd: range.upperBound, hr: day.readings)
        for gap in gaps where gap.end > range.lowerBound {
            day.context.offWrist.insert(integersIn: max(gap.start, range.lowerBound)..<gap.end)
        }
        // A late live sync can be more than 24 hours past the start of its main night.
        let date = Date(timeIntervalSince1970: TimeInterval(range.lowerBound))
        let midnight = Int(Calendar.current.startOfDay(for: date).timeIntervalSince1970)
        let cached = try await store.sleepSessions(deviceId: computedDeviceId, from: midnight - 86_400, to: to, limit: Int.max)
        var sessions = Dictionary(uniqueKeysWithValues: cached.map { ($0.startTs, $0) })
        for row in rescored where sessions[row.startTs]?.userEdited != true {
            sessions[row.startTs] = row
        }
        let nights = sessions.values.filter {
            $0.endTs > $0.effectiveStartTs && $0.endTs <= range.upperBound &&
                Calendar.current.isDate(Date(timeIntervalSince1970: TimeInterval($0.endTs)), inSameDayAs: date)
        }.sorted { $0.effectiveStartTs < $1.effectiveStartTs }
        if let primary = nights.max(by: { ($0.endTs - $0.effectiveStartTs) < ($1.endTs - $1.effectiveStartTs) }) {
            day.primaryNight = primary.effectiveStartTs..<primary.endTs
        }
        let overlapping = sessions.values.filter { $0.endTs > range.lowerBound && $0.effectiveStartTs < range.upperBound }
        for entry in sleepPlan(overlapping) {
            for stage in entry.intervals where stage.kind != .awake {
                let overlap = (stage.start..<stage.end).clamped(to: range)
                if !overlap.isEmpty { day.context.asleep.insert(integersIn: overlap) }
            }
        }
        let workouts = try await store.workouts(deviceId: computedDeviceId, from: from, to: to, limit: Int.max)
        // Only manual starts recorded locally affect effort.
        for row in workouts where row.source == "manual" && row.endTs > row.startTs {
            let overlap = (row.startTs..<row.endTs).clamped(to: range)
            if !overlap.isEmpty { day.context.workouts.insert(integersIn: overlap) }
        }
    }

    static func liveEnergyDays(store: WhoopStore, deviceId: String, computedDeviceId: String,
                               before nowTs: Int, setup: EnergySetup) async throws -> [EnergyExport.Day] {
        let end = nowTs / 60 * 60
        let recent = end - 30 * 60
        let start = setup.estimatesActive ? recent / EnergyExport.batchSeconds * EnergyExport.batchSeconds : recent
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(end)))
        let split = max(start, Int(midnight.timeIntervalSince1970))
        var days: [EnergyExport.Day] = []
        // Each side of midnight needs its own measured resting pulse.
        for range in [start..<split, split..<end] where !range.isEmpty {
            var day = EnergyExport.Day(range: range)
            if let consent = setup.walkingStart, consent < range.upperBound {
                day.steps = try await energySteps(store: store, deviceId: deviceId, in: range)
                if !day.steps.isEmpty {
                    day.context.gravity = try await store.gravitySamples(deviceId: deviceId, from: range.lowerBound,
                                                                          to: range.upperBound - 1, limit: range.count)
                }
            }
            let needsPulse = setup.pulseStart.map { $0 < range.upperBound } == true
            if (setup.estimatesResting && setup.allDayStart == nil) || needsPulse {
                day.readings = try await store.hrSamples(deviceId: deviceId, from: range.lowerBound,
                                                         to: range.upperBound - 1, limit: range.count)
            }
            if needsPulse, let first = day.readings.first {
                let key = dayString(Date(timeIntervalSince1970: TimeInterval(first.ts)))
                let metrics = try await store.dailyMetrics(deviceId: computedDeviceId, from: key, to: key)
                day.restingHR = metrics.first?.restingHr
            }
            if needsPulse || !day.steps.isEmpty {
                try await addActivityContext(to: &day, store: store, deviceId: deviceId, computedDeviceId: computedDeviceId)
            }
            if setup.estimatesResting || !day.readings.isEmpty || !day.steps.isEmpty ||
                !day.context.asleep.isEmpty || !day.context.offWrist.isEmpty {
                days.append(day)
            }
        }
        return days
    }

    static func postMidnightPulse(store: WhoopStore, deviceId: String, midnight: Int, through now: Int) async throws -> Int? {
        // Only a recent reading can shorten the two-hour hold on the previous day's sleep.
        let start = max(midnight, now - HealthWriteback.openNightMaxHoldSeconds)
        let rows = try await store.hrSamples(deviceId: deviceId, from: start, to: now, limit: now - start + 1)
        return rows.last { EnergyProfile.validPulse.contains($0.bpm) }?.ts
    }

    private func confirmEnergy(_ checks: EnergyExport.Reconciliation, for source: String, range: Range<Int>,
                               types: Set<HKQuantityType>, checkpointChanged: Bool) {
        let allDayStart = energySetup?.allDayStart
        for owner in Set(retries.keys).union([source]) {
            updateRetries(for: owner, checkpointChanged: owner == source && checkpointChanged) { retry in
                if owner == source {
                    var confirmed = checks.resting
                    if let allDayStart { confirmed.remove(integersIn: 0..<allDayStart) }
                    if !confirmed.isEmpty {
                        retry.restingChecked = (retry.restingChecked ?? []).union(confirmed)
                    }
                }
                for type in types {
                    let key = type.identifier
                    guard var missed = retry.energy[key] else { continue }
                    if owner == source { missed.unprocessed.remove(integersIn: range) }
                    missed.confirm(checks, active: type == EnergyExport.active, onSource: owner == source, allDay: allDayStart != nil)
                    retry.energy[key] = missed.isEmpty ? nil : missed
                }
            }
        }
    }

    private func confirmDeletion(_ deleted: [String: IndexSet], batch: UUID) {
        for (key, windows) in deleted {
            inFlightBackfills[batch]?.energyCleanup[key]?.subtract(windows)
            if inFlightBackfills[batch]?.energyCleanup[key]?.isEmpty == true {
                inFlightBackfills[batch]?.energyCleanup[key] = nil
            }
            // Both straps can have tried to remove the same Health sample. A later
            // failed save must not resurrect an already completed deletion.
            for owner in retries.keys {
                guard var missed = retries[owner]?.energy[key],
                      missed.cleanup?.isDisjoint(with: windows) == false else { continue }
                missed.cleanup?.subtract(windows)
                updateRetries(for: owner) { $0.energy[key] = missed.isEmpty ? nil : missed }
            }
        }
    }

    func writeEnergy(store: WhoopStore, live: Bool = false, allDayOnly: Bool = false,
                     days: (EnergySetup) async throws -> [EnergyExport.Day]) async -> Int {
        guard Self.installedSyncRoute == .direct, retryFileLoaded,
              let setup = energySetup, !setup.exportTypes.isEmpty, !allDayOnly || setup.allDayStart != nil else { return 0 }
        let types = writableEnergy.intersection(allDayOnly ? [EnergyExport.resting] : setup.exportTypes)
        guard !types.isEmpty else { return 0 }
        let source = deviceId
        func checkSource() throws {
            try Task.checkCancellation()
            guard energySetup == setup, deviceId == source else { throw CancellationError() }
        }
        var written = 0
        var remaining = IndexSet()
        var current: Range<Int>?
        var checks: EnergyExport.Reconciliation?
        var queriedActivity = false
        var changesPlanned = false
        do {
            let inputs = try await days(setup)
            for day in inputs { remaining.insert(integersIn: day.range) }
            let now = Date()
            let midnight = Int(Calendar.current.startOfDay(for: now).timeIntervalSince1970)
            for var day in inputs {
                try checkSource()
                checks = nil
                queriedActivity = false
                changesPlanned = false
                let range = day.range
                current = range
                if types.contains(EnergyExport.active), let consent = setup.healthPulseStart,
                   let bpm = try await restingPulseForEnergy(day, since: consent) {
                    day.context.sharedRestingPulse = (consent, bpm)
                }
                try checkSource()
                if types.contains(EnergyExport.resting), let consent = setup.sleepStart,
                   consent < midnight, day.range.upperBound == midnight {
                    day.nextDayPulse = try await Self.postMidnightPulse(
                        store: store, deviceId: source, midnight: midnight, through: Int(now.timeIntervalSince1970)
                    )
                    try checkSource()
                }
                var totals: EnergyExport.ActiveTotals?
                var completed = false
                let batch = UUID()
                defer {
                    if var interrupted = inFlightBackfills.removeValue(forKey: batch) {
                        let enabled = Set(energySetup?.exportTypes.map(\.identifier) ?? [])
                        interrupted.energyCleanup = interrupted.energyCleanup.filter { enabled.contains($0.key) }
                        interrupted.energySaves = interrupted.energySaves.filter { enabled.contains($0.key) }
                        interrupted.energyInputs = interrupted.energyInputs.filter { enabled.contains($0.key) }
                        updateRetries(for: source, checkpointChanged: true) { $0.include(interrupted) }
                    }
                    if let totals, let window = day.completeWindow(), deviceId == source, energySetup == setup {
                        let report = DiagnosticExporter.ActiveEnergyWindow(
                            fromUnix: Int(window.lowerBound.timeIntervalSince1970),
                            beforeUnix: Int(window.upperBound.timeIntervalSince1970),
                            completed: completed, totals: totals
                        )
                        if live { lastLiveActiveEnergy = report } else { lastDailyActiveEnergy = report }
                    }
                }
                let missed = pending.energy
                let activeKey = EnergyExport.active.identifier
                let restKey = EnergyExport.resting.identifier
                let retiring = retries.values.reduce(into: Set<UUID>()) { ids, state in
                    if let old = state.energy[activeKey]?.retiring { ids.formUnion(old) }
                }
                let activeChecks = (missed[activeKey]?.cleanup ?? []).union(missed[activeKey]?.overlapChecks ?? [])
                var cleanup = missed[restKey]?.cleanup ?? []
                // An older day scheduled only for a retry must not widen the saved overlap.
                if !day.isRetryOnly, let start = setup.allDayStart, range.lowerBound < start {
                    let prior = IndexSet(integersIn: range.lowerBound..<min(start, range.upperBound))
                    cleanup.formUnion(restingChecked.intersection(prior))
                }
                _ = try await EnergyExport.sync(
                    day, setup: setup, allowed: types, now: now, deviceId: source, creditDirectory: energyDirectory,
                    restingCleanup: cleanup, activeCleanup: activeChecks,
                    pendingRest: missed[restKey]?.inputs ?? .init(), pendingActivity: missed[activeKey]?.inputs ?? .init(),
                    retiring: retiring,
                    pendingCreditRanges: {
                        // A live write on either strap shares the same protected credit pages.
                        var ranges = IndexSet()
                        for state in retryCheckpoint.values {
                            for pending in state.energy.values { ranges.formUnion(pending.ranges) }
                        }
                        return ranges
                    },
                    reportActivity: { totals = $0 },
                    trackReconciliation: { checks = $0 },
                    readSleep: { range in
                        try checkSource()
                        return try await sleepForEnergy(in: range)
                    },
                    existing: { start, end, types in
                        try checkSource()
                        if types.contains(EnergyExport.active) { queriedActivity = true }
                        let history = try await energyHistory(from: start, to: end, types: types)
                        try checkSource()
                        return history
                    },
                    checkpointChanges: { obsolete, saves in
                        try checkSource()
                        changesPlanned = true
                        inFlightBackfills[batch] = Backfill(source: source, energyCleanup: Backfill.energyWindows(obsolete),
                                                          energySaves: Backfill.energyWindows(saves),
                                                          energyInputs: [activeKey: checks?.activity.changes ?? .init(),
                                                                         restKey: checks?.strapRest.changes ?? .init()],
                                                          retiringActivity: Set(obsolete.filter { $0.quantityType == EnergyExport.active }.map(\.uuid)))
                        if let error = saveRetries() { throw error }
                    },
                    save: { samples in
                        try checkSource()
                        try await healthStore.save(samples)
                        inFlightBackfills[batch]?.energySaves.removeAll()
                        inFlightBackfills[batch]?.energyInputs[restKey] = nil
                        inFlightBackfills[batch]?.energyInputs[activeKey]?.required = checks?.activity.changes.required.filter {
                            $0.key.signal == .exclusion
                        } ?? [:]
                        written += samples.count
                        // A subsequent delete can still fail. Retire only the inputs actually saved.
                        var saved = EnergyExport.Reconciliation()
                        saved.confirmedIDs = Set(samples.map(\.uuid))
                        saved.activity.changes.required = checks?.activity.changes.required.filter {
                            $0.value.saveID.map(saved.confirmedIDs.contains) == true
                        } ?? [:]
                        saved.activity.observed = saved.activity.changes
                        saved.strapRest.observed = checks?.strapRest.changes ?? .init()
                        updateRetries(for: source, checkpointChanged: true) { retry in
                            for key in [activeKey, restKey] {
                                guard var missed = retry.energy[key] else { continue }
                                missed.confirm(saved, active: key == activeKey, onSource: true, allDay: false)
                                retry.energy[key] = missed.isEmpty ? nil : missed
                            }
                        }
                    },
                    remove: { samples in
                        try checkSource()
                        try await healthStore.delete(samples)
                        confirmDeletion(Backfill.energyWindows(samples), batch: batch)
                    }
                )
                try checkSource()
                completed = true
                remaining.remove(integersIn: range)
                let checkpointed = inFlightBackfills.removeValue(forKey: batch) != nil
                confirmEnergy(checks ?? .init(), for: source, range: range, types: types, checkpointChanged: checkpointed)
            }
            if !inputs.isEmpty, pending.energy.isEmpty { failures[.energy] = nil }
        } catch {
            // A strap change invalidates the write, not the work already discovered
            // on the recording strap. Do not transfer its error to the new strap.
            let interrupted = Task.isCancelled || deviceId != source
            guard energySetup == setup, !interrupted || current != nil else { return written }
            updateRetries(for: source) { retry in
                for type in types where !remaining.isEmpty {
                    let key = type.identifier
                    var missed = retry.energy[key] ?? PendingEnergy()
                    var unprocessed = remaining
                    let consent = type == EnergyExport.resting ? setup.allDayStart
                        : [setup.pulseStart, setup.walkingStart].compactMap { $0 }.min()
                    if let consent { unprocessed.remove(integersIn: 0..<consent) }
                    if let current, changesPlanned {
                        // The checkpoint owns only outstanding mutations. Do not retry a
                        // whole query, or another metric, because one mutation failed.
                        if type == EnergyExport.resting, setup.allDayStart == nil,
                           missed.cleanup?.intersects(integersIn: current) == true, let checks {
                            retry.restingChecked?.subtract(checks.resting)
                        }
                        unprocessed.remove(integersIn: current)
                    } else if let current, let checks {
                        unprocessed.remove(integersIn: current)
                        if type == EnergyExport.active {
                            let cached = checks.cachedActivity.subtracting(checks.active)
                            if !cached.isEmpty { missed.overlapChecks = (missed.overlapChecks ?? []).union(cached) }
                            missed.require(checks.activity.observed)
                            if queriedActivity {
                                missed.queries.formUnion(checks.active)
                            } else if !checks.active.isEmpty {
                                missed.awaitingRead = (missed.awaitingRead ?? []).union(checks.active)
                            }
                        } else {
                            missed.require(checks.strapRest.observed)
                            var windows = checks.resting
                            if let consent {
                                let earlier = windows.intersection(IndexSet(integersIn: 0..<consent))
                                if !earlier.isEmpty { missed.cleanup = (missed.cleanup ?? []).union(earlier) }
                                windows.subtract(earlier)
                            }
                            missed.queries.formUnion(windows)
                        }
                    }
                    missed.unprocessed.formUnion(unprocessed)
                    retry.energy[key] = missed.isEmpty ? nil : missed
                }
            }
            if !interrupted { recordFailure(error, for: .energy) }
        }
        if written > 0 {
            if live {
                liveSamplesWrittenToday += written
                lastLiveWriteAt = Date()
            } else {
                lastFullWriteAt = Date()
            }
        }
        return written
    }

    func writeLiveEnergy(store: WhoopStore, computedDeviceId: String) async -> Int {
        await writeEnergy(store: store, live: true) { setup in
            try await Self.liveEnergyDays(store: store, deviceId: deviceId, computedDeviceId: computedDeviceId,
                                          before: Int(Date().timeIntervalSince1970), setup: setup)
        }
    }

    // MARK: - Live Incremental Sync (runs every 1–5 min while connected)

    /// Flush recent 1-min Heart Rate buckets, beat-to-beat `HKHeartbeatSeriesSample`,
    /// 5-min HRV and incremental steps to Apple Health.
    func writeLiveIncrement(store: WhoopStore) async -> Int {
        refreshAuthStatus()
        guard authState == .authorized else { return 0 }

        let source = deviceId
        let nowTs = Int(Date().timeIntervalSince1970)
        var writtenCount = 0

        do {
            writtenCount += try await writeRecentHeartRate(store: store, nowTs: nowTs)
            guard source == deviceId else { return writtenCount }
            writtenCount += try await writeHeartbeatSeriesAndHRV(store: store, nowTs: nowTs, filterRevision: hrvFilterRevision)
            guard source == deviceId else { return writtenCount }
            failures[.live] = nil
            if writtenCount > 0 {
                liveSamplesWrittenToday += writtenCount
                lastLiveWriteAt = Date()
            }
        } catch {
            if source == deviceId { recordFailure(error, for: .live) }
        }
        guard source == deviceId else { return writtenCount }
        return writtenCount + (await writeLiveSteps(store: store))
    }

    // MARK: - Full Offload / Daily Sync (sleep stages, overnight vitals, workouts, 14-day HR)

    func writeFullBackfill(
        store: WhoopStore,
        computedDeviceId: String,
        rescoredDays: [DailyMetric] = [],
        days: Int = 14,
        includeSpo2: Bool = true,
        includeWorkouts: Bool = false,
        includeSleep: Bool = true,
        deepSleepHrvOnly: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .current
    ) async -> Int {
        refreshAuthStatus()
        guard authState == .authorized, retryFileLoaded else { return 0 }

        guard let requested = calendar.date(byAdding: .day, value: -days, to: now) else {
            recordFailure(HKError(.errorInvalidArgument), for: .backfill)
            return 0
        }
        let fromDate = min(requested, failures[.backfill]?.from ?? requested)
        let fromTs = Int(fromDate.timeIntervalSince1970)
        let nowTs = Int(now.timeIntervalSince1970)
        let source = deviceId
        let filterRevision = hrvFilterRevision
        var written = 0

        do {
            let computedSleeps = try await store.sleepSessions(deviceId: computedDeviceId, from: fromTs, to: nowTs, limit: 200)
            guard deviceId == source else { return written }
            let allSessions = computedSleeps.sorted { $0.startTs < $1.startTs }
            let vitals = try await overnightVitals(
                store: store,
                source: source,
                computedDeviceId: computedDeviceId,
                rescoredDays: rescoredDays,
                fromDate: fromDate,
                now: now,
                sessions: allSessions,
                includeSpo2: includeSpo2
            )
            guard deviceId == source else { return written }
            let batch = UUID()
            inFlightBackfills[batch] = Backfill(source: source, vitals: Set(vitals.keys))
            defer {
                if let remaining = inFlightBackfills.removeValue(forKey: batch), !remaining.isEmpty {
                    updateRetries(for: source) { $0.include(remaining) }
                }
            }

            written += try await writeRecentHeartRate(store: store, nowTs: nowTs, backfill: (batch, fromTs))
            guard deviceId == source, retryError == nil else { return written }
            if includeSleep {
                written += try await writeSleepSessions(allSessions)
            }
            for (type, group) in Dictionary(grouping: vitals, by: { $0.value.quantityType }) {
                guard deviceId == source else { return written }
                guard canWriteVital(type) else { continue }
                let ids = group.map(\.key)
                try await healthStore.save(group.map(\.value))
                written += group.count
                // Sync IDs replace our newer samples. Only retire legacy external IDs after a successful save.
                guard deviceId == source else { return written }
                guard canWriteVital(type) else { continue }
                let bySource = HKQuery.predicateForObjects(from: HKSource.default())
                let byKey = HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: ids.map(\.key))
                let legacy = NSCompoundPredicate(andPredicateWithSubpredicates: [bySource, byKey])
                _ = try await healthStore.deleteObjects(of: type, predicate: legacy)
                inFlightBackfills[batch]?.vitals.subtract(ids)
                updateRetries(for: source, checkpointChanged: true) { $0.vitals?.subtract(ids) }
            }
            guard deviceId == source else { return written }
            written += try await writeHeartbeatSeriesAndHRV(
                store: store,
                nowTs: nowTs,
                filterRevision: filterRevision,
                backfillFromTs: fromTs,
                calendar: calendar,
                sessions: allSessions,
                deepSleepHrvOnly: deepSleepHrvOnly
            )
            if includeWorkouts, deviceId == source {
                written += try await writeDetectedWorkouts(store: store, computedDeviceId: computedDeviceId, fromTs: fromTs, toTs: nowTs)
            }

            guard source == deviceId else { return written }
            if pending.heartMinutes.isEmpty, fromDate <= (failures[.backfill]?.from ?? fromDate) {
                failures[.backfill] = nil
            }
            if written > 0 { lastFullWriteAt = Date() }
            return written
        } catch {
            if source == deviceId { recordFailure(error, for: .backfill, from: fromDate) }
            return written
        }
    }

    // MARK: - 1-Minute Continuous Heart Rate

    private var writingHeartRate = false
    private var waitingForHeartRate: [CheckedContinuation<Void, Never>] = []

    private func writeRecentHeartRate(store: WhoopStore, nowTs: Int, backfill: (id: UUID, from: Int)? = nil) async throws -> Int {
        let source = deviceId
        // Keep each delete/save pair together if a live tick overlaps a full retry.
        if writingHeartRate {
            await withCheckedContinuation { waitingForHeartRate.append($0) }
        } else {
            writingHeartRate = true
        }
        defer {
            if waitingForHeartRate.isEmpty { writingHeartRate = false }
            else { waitingForHeartRate.removeFirst().resume() }
        }
        guard deviceId == source, retryFileLoaded else { return 0 }

        let type = HKQuantityType(.heartRate)
        let cursorKey = hrCursorKey
        var cursor = UserDefaults.standard.integer(forKey: cursorKey)
        var minutes = IndexSet()
        if healthStore.authorizationStatus(for: type) == .sharingAuthorized {
            let floorTs = backfill?.from ?? nowTs - 2 * 86_400
            let overlap = backfill == nil ? 15 * 60 : 48 * 3600
            let start = max(floorTs, min(cursor, nowTs) - overlap)
            minutes.insert(integersIn: start / 60..<(nowTs / 60 + 1))
            if backfill != nil { minutes.formUnion(pending.heartMinutes) }
        }

        // Plan every range before the first delete. A live sync can advance the cursor
        // after an interruption, and only minutes with real readings need replay.
        var windows: [(from: Int, end: Int, buckets: [HRBucket])] = []
        for range in minutes.rangeView {
            let from = range.lowerBound * 60
            let end = min(range.upperBound * 60, nowTs + 1)
            guard from < end else { continue }
            let buckets = try await store.hrBuckets(deviceId: source, from: from, to: end - 1, bucketSeconds: 60)
            guard deviceId == source else { return 0 }
            guard !buckets.isEmpty else { continue }
            windows.append((from, end, buckets))
            if let backfill {
                inFlightBackfills[backfill.id]?.heartMinutes.formUnion(IndexSet(buckets.map { $0.ts / 60 }))
            }
        }
        // Include overnight readings even when heart rate sharing is off.
        if let backfill, inFlightBackfills[backfill.id]?.isEmpty == false {
            saveRetries()
            guard retryError == nil else { return 0 }
        }

        let unit = HKUnit.count().unitDivided(by: .minute())
        var written = 0
        for (from, end, buckets) in windows {
            guard deviceId == source, healthStore.authorizationStatus(for: type) == .sharingAuthorized else { return written }
            let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
                HKQuery.predicateForObjects(from: HKSource.default()),
                HKQuery.predicateForSamples(withStart: Date(timeIntervalSince1970: TimeInterval(from)),
                                            end: Date(timeIntervalSince1970: TimeInterval(end)),
                                            options: .strictStartDate),
            ])
            var next = 0
            do {
                try Task.checkCancellation()
                _ = try await healthStore.deleteObjects(of: type, predicate: pred)
                while next < buckets.count {
                    guard deviceId == source else { throw CancellationError() }
                    let batch = buckets[next...].prefix(5_000)
                    let samples = batch.map { bucket in
                        HKQuantitySample(
                            type: type, quantity: HKQuantity(unit: unit, doubleValue: bucket.bpm),
                            start: Date(timeIntervalSince1970: TimeInterval(bucket.ts)),
                            end: Date(timeIntervalSince1970: TimeInterval(min(bucket.ts + 60, nowTs)))
                        )
                    }
                    try await healthStore.save(samples)
                    next = batch.endIndex
                    written += batch.count
                    cursor = max(cursor, buckets[next - 1].ts)
                    UserDefaults.standard.set(cursor, forKey: cursorKey)
                    if backfill != nil || retries[source] != nil {
                        let saved = IndexSet(batch.map { $0.ts / 60 })
                        if let backfill { inFlightBackfills[backfill.id]?.heartMinutes.subtract(saved) }
                        updateRetries(for: source, checkpointChanged: backfill != nil) { $0.heartMinutes.subtract(saved) }
                    }
                }
            } catch {
                if backfill == nil {
                    updateRetries(for: source) { $0.heartMinutes.formUnion(IndexSet(buckets[next...].map { $0.ts / 60 })) }
                }
                throw error
            }
        }
        return written
    }

    // MARK: - Beat-to-beat samples and 5-minute HRV

    private struct RecoveryProgress: Codable {
        let fingerprint: Data
        let version: Int
    }

    private struct HRVBatch {
        let metric: String
        let deviceId: String
        var saved = Set<Int>()
        var replaced = Set<Int>()
        var dropped = Set<Int>()

        private func key(_ start: Int) -> String { "wbs:\(metric):v12:\(deviceId):\(start)" }

        func metadata(start: Int, version: Int) -> [String: Any] {
            let id = key(start)
            return [HKMetadataKeyExternalUUID: id, HKMetadataKeySyncIdentifier: id, HKMetadataKeySyncVersion: version]
        }

        @MainActor
        mutating func save(_ milliseconds: Double, type: HKQuantityType, start: Int, version: Int, to store: HKHealthStore) async throws {
            let date = Date(timeIntervalSince1970: TimeInterval(start))
            let sample = HKQuantitySample(
                type: type,
                quantity: HKQuantity(unit: .secondUnit(with: .milli), doubleValue: milliseconds),
                start: date, end: date.addingTimeInterval(TimeInterval(HRVExportPlanner.windowSeconds)),
                metadata: metadata(start: start, version: version)
            )
            try await store.save(sample)
            saved.insert(start)
        }

        @MainActor
        func removeSuperseded(from store: HKHealthStore, type: HKSampleType, isCurrent: () -> Bool) async throws -> Int {
            // v11 had external IDs only. New samples replace each other by sync ID, including on retry.
            let legacy = replaced.union(dropped).map { "wbs:\(metric):v11:\($0)" }
            let keys = legacy + dropped.map(key)
            var deleted = 0
            for start in stride(from: 0, to: keys.count, by: 500) {
                guard isCurrent() else { break }
                let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                    HKQuery.predicateForObjects(from: HKSource.default()),
                    HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID,
                                                allowedValues: Array(keys[start...].prefix(500)))
                ])
                deleted += try await store.deleteObjects(of: type, predicate: predicate)
            }
            return deleted
        }
    }

    private func writeHeartbeatSeriesAndHRV(
        store: WhoopStore,
        nowTs: Int,
        filterRevision: Int,
        backfillFromTs: Int? = nil,
        calendar: Calendar = .current,
        sessions: [CachedSleepSession] = [],
        deepSleepHrvOnly: Bool = false
    ) async throws -> Int {
        guard !isWritingHRV, filterRevision == hrvFilterRevision else { return 0 }
        isWritingHRV = true
        defer { isWritingHRV = false }

        let seriesType = HKSeriesType.heartbeat()
        let sdnnType = HKQuantityType(.heartRateVariabilitySDNN)
        let canWriteSeries = healthStore.authorizationStatus(for: seriesType) == .sharingAuthorized
        let canWriteSDNN = healthStore.authorizationStatus(for: sdnnType) == .sharingAuthorized
        let recoveryType = Self.recoveryHRVType.flatMap { type in
            !sessions.isEmpty && healthStore.authorizationStatus(for: type) == .sharingAuthorized ? type : nil
        }
        let canWriteFiltered = canWriteSeries || canWriteSDNN
        guard canWriteFiltered || recoveryType != nil else { return 0 }

        let source = deviceId
        // A mode change can run on the main actor during any HealthKit await.
        func isCurrent() -> Bool { deviceId == source && hrvFilterRevision == filterRevision }
        let windowSec = HRVExportPlanner.windowSeconds
        let completedCutoff = (nowTs / windowSec) * windowSec
        // Sleep and its beats share a calendar cutoff even when a day is not 24 hours.
        let fromTs = backfillFromTs ?? nowTs - 2 * 3600
        let filteredFromTs = backfillFromTs == nil ? fromTs : min(fromTs, nowTs - 48 * 3600)
        guard completedCutoff > filteredFromTs else { return 0 }

        // Deep-sleep filtering limits the influence of movement and REM on overnight HRV.
        var sleepSpans: [HRVExportPlanner.SleepSpan] = []
        var deepSpans: [HRVExportPlanner.SleepSpan] = []
        if canWriteFiltered && !sessions.isEmpty {
            for entry in Self.sleepPlan(sessions) {
                sleepSpans.append(HRVExportPlanner.SleepSpan(start: entry.spanStart, end: entry.spanEnd))
                for seg in entry.intervals where seg.kind == .deep {
                    deepSpans.append(HRVExportPlanner.SleepSpan(start: seg.start, end: seg.end))
                }
            }
        }

        // Keep the first, possibly partial, window of a 14-calendar-day re-sync.
        let now = Date(timeIntervalSince1970: TimeInterval(nowTs))
        guard let oldest = calendar.date(byAdding: .day, value: -14, to: now) else {
            throw HKError(.errorInvalidArgument)
        }
        let pruneFloor = min(filteredFromTs, Int(oldest.timeIntervalSince1970)) / windowSec * windowSec
        var writtenBuckets = Set(
            (UserDefaults.standard.array(forKey: writtenRRBucketsKey) as? [Int] ?? [])
                .filter { $0 >= pruneFloor }
        )

        let previous = UserDefaults.standard.dictionary(forKey: prunedSleepNightsKey) as? [String: String] ?? [:]
        var prunedNights = previous.filter { key, _ in
            let bounds = key.split(separator: "-")
            guard bounds.count == 2, let start = Int(bounds[0]), let end = Int(bounds[1]),
                  start >= pruneFloor, start < end else { return false }
            return writtenBuckets.contains { (start..<end).contains($0 + windowSec / 2) }
        }
        let pending = HRVExportPlanner.nightsNeedingPrune(
            sleepSpans: sleepSpans,
            quietSleepStages: deepSleepHrvOnly ? deepSpans : nil,
            alreadyPruned: prunedNights
        )
        var alreadyProcessed = writtenBuckets
        for (span, _, _) in pending {
            alreadyProcessed = alreadyProcessed.filter { !(span.start..<span.end).contains($0 + windowSec / 2) }
        }

        // A previous SDNN sync or a Quiet sleep exclusion says nothing about Recovery HRV.
        var firstWriteError: Error?
        var recovery = HRVBatch(metric: "rmssd5m", deviceId: source)
        var recoveryProgress: [Int: RecoveryProgress] = [:]
        if let recoveryType {
            let progressKey = recoveryProgressKey
            if let data = UserDefaults.standard.data(forKey: progressKey) {
                let saved = try JSONDecoder().decode([Int: RecoveryProgress].self, from: data)
                recoveryProgress = saved.filter { $0.key >= pruneFloor }
            }
            let readings = try await HRVExportPlanner.recoveryReadings(
                store: store, deviceId: source, sessions: sessions, from: fromTs, nowTs: nowTs
            )
            for (start, rmssd) in readings.sorted(by: { $0.key < $1.key }) {
                guard isCurrent() else { break }
                // Detect corrections even at equal beat counts without storing the reading in preferences.
                let fingerprint = Data(SHA256.hash(data: Data("\(start):\(rmssd.bitPattern)".utf8)))
                let prior = recoveryProgress[start]
                guard prior?.fingerprint != fingerprint else { continue }
                let version = prior.map { $0.version + 1 } ?? nowTs
                do {
                    try await recovery.save(rmssd, type: recoveryType, start: start, version: version, to: healthStore)
                    recoveryProgress[start] = RecoveryProgress(fingerprint: fingerprint, version: version)
                } catch {
                    firstWriteError = firstWriteError ?? error
                }
            }
            if !recovery.saved.isEmpty {
                UserDefaults.standard.set(try JSONEncoder().encode(recoveryProgress), forKey: progressKey)
            }
        }

        // Group R-R intervals into 5-minute buckets.
        var rawBuckets: [Int: [RRInterval]] = [:]
        if canWriteFiltered && isCurrent() {
            let rrRows = try await store.rrIntervals(deviceId: source, from: filteredFromTs, to: completedCutoff - 1, limit: .max)
            guard deviceId == source else { throw CancellationError() }
            for row in rrRows where (300...2000).contains(row.rrMs) {
                let bStart = (row.ts / windowSec) * windowSec
                guard !alreadyProcessed.contains(bStart) else { continue }
                rawBuckets[bStart, default: []].append(row)
            }
        }

        let filtered = HRVExportPlanner.filterSleepBuckets(
            buckets: rawBuckets,
            sleepSpans: sleepSpans,
            deepSpans: deepSpans,
            windowSec: windowSec,
            deepSleepHrvOnly: deepSleepHrvOnly
        )
        let buckets = filtered.kept
        var series = HRVBatch(metric: "hbseries", deviceId: source)
        var sdnn = HRVBatch(metric: "sdnn5m", deviceId: source)
        for bStart in buckets.keys.sorted() {
            guard isCurrent() else { break }
            guard let rawRows = buckets[bStart], rawRows.count >= HRVAnalyzer.minBeats else { continue }
            let rows = rawRows.sorted { $0.ts < $1.ts }
            guard let analysis = HRVExportPlanner.exportAnalysis(rows: rows) else {
                writtenBuckets.insert(bStart)
                continue
            }

            if canWriteSeries {
                do {
                    let events = HRVExportPlanner.buildCleanBeatSeries(rows: rows, windowSec: windowSec)
                    let seriesRejected = Double(rows.count - events.count) / Double(max(1, rows.count))
                    if events.count >= HRVAnalyzer.minBeats,
                       seriesRejected <= 0.20,
                       let lastElapsed = events.last?.elapsedSec,
                       lastElapsed > 10 {
                        let startDate = Date(timeIntervalSince1970: TimeInterval(bStart))
                        let builder = HKHeartbeatSeriesBuilder(healthStore: healthStore, device: .local(), start: startDate)
                        for ev in events {
                            try await builder.addHeartbeat(at: ev.elapsedSec, precededByGap: ev.precededByGap)
                        }
                        try await builder.addMetadata(series.metadata(start: bStart, version: nowTs))
                        _ = try await builder.finishSeries()
                        series.saved.insert(bStart)
                    }
                } catch {
                    firstWriteError = firstWriteError ?? error
                }
            }

            if canWriteSDNN && isCurrent() {
                let finalHRV = HRVExportPlanner.compute60sMedianSDNN(rows: rows, bucketStart: bStart, fallback: analysis.sdnn)
                if let hrvVal = finalHRV, hrvVal > 1, hrvVal < 400 {
                    do {
                        try await sdnn.save(hrvVal, type: sdnnType, start: bStart, version: nowTs, to: healthStore)
                    } catch {
                        firstWriteError = firstWriteError ?? error
                    }
                }
            }
        }
        if let firstWriteError { throw firstWriteError }
        guard deviceId == source else { throw CancellationError() }
        guard filterRevision == hrvFilterRevision else { return 0 }

        // A successful daytime write, or a heartbeat series alone, cannot justify removing a night's SDNN.
        for (span, key, filter) in pending {
            func inNight(_ start: Int) -> Bool { (span.start..<span.end).contains(start + windowSec / 2) }
            let nightSeries = series.saved.filter(inNight)
            let nightSDNN = sdnn.saved.filter(inNight)
            guard !nightSeries.isEmpty || !nightSDNN.isEmpty else { continue }
            let dropped = filtered.droppedKeys.filter(inNight)
            if !nightSeries.isEmpty {
                series.replaced.formUnion(nightSeries)
                series.dropped.formUnion(dropped)
            }
            if !nightSDNN.isEmpty {
                sdnn.replaced.formUnion(nightSDNN)
                sdnn.dropped.formUnion(dropped)
            }
            prunedNights[key] = filter
        }
        let deletedSeries = try await series.removeSuperseded(from: healthStore, type: seriesType, isCurrent: isCurrent)
        let deletedSDNN = try await sdnn.removeSuperseded(from: healthStore, type: sdnnType, isCurrent: isCurrent)
        guard deviceId == source else { throw CancellationError() }
        guard filterRevision == hrvFilterRevision else { return 0 }
        writtenBuckets.formUnion(series.saved)
        writtenBuckets.formUnion(sdnn.saved)
        writtenBuckets.formUnion(filtered.droppedKeys)
        let written = series.saved.count + sdnn.saved.count
        writtenHRVBucketCount = writtenBuckets.union(recoveryProgress.keys).count
        lastHRVFilterSummary = "del=\(deletedSeries)s/\(deletedSDNN)q spans=\(sleepSpans.count) deep=\(deepSpans.count) kept=\(filtered.keptSleepCount) drop=\(filtered.droppedSleepCount) rmssd=\(recovery.saved.count)"
        if written > 0 || !filtered.droppedKeys.isEmpty {
            UserDefaults.standard.set(Array(writtenBuckets), forKey: writtenRRBucketsKey)
            UserDefaults.standard.set(prunedNights, forKey: prunedSleepNightsKey)
        }
        return written + recovery.saved.count
    }

    // MARK: - One-minute WHOOP 5.0 / MG steps

    func writeLiveSteps(store: WhoopStore) async -> Int {
        let type = HKQuantityType(.stepCount)
        guard Self.installedSyncRoute == .direct, !isWritingSteps, deviceId == StrapProtocolAdapter.storeDeviceId(for: .whoop5),
              healthStore.authorizationStatus(for: type) == .sharingAuthorized else { return 0 }
        isWritingSteps = true
        defer { isWritingSteps = false }
        let source = deviceId
        do {
            let count = try await Self.writeStepMinutes(
                store: store, deviceId: source, nowTs: Int(Date().timeIntervalSince1970), defaults: .standard,
                latestStep: {
                    let own = HKQuery.predicateForObjects(from: HKSource.default())
                    let query = HKSampleQueryDescriptor<HKQuantitySample>(
                        predicates: [.quantitySample(type: type, predicate: own)],
                        sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)], limit: 1
                    )
                    return try await query.result(for: self.healthStore).first
                },
                save: {
                    guard self.deviceId == source else { throw CancellationError() }
                    try await self.healthStore.save($0)
                }
            )
            guard deviceId == source else { return count }
            failures[.steps] = nil
            if count > 0 {
                liveSamplesWrittenToday += count
                lastLiveWriteAt = Date()
            }
            return count
        } catch {
            if source == deviceId { recordFailure(error, for: .steps) }
            return 0
        }
    }

    static func writeStepMinutes(
        store: WhoopStore,
        deviceId: String,
        nowTs: Int,
        defaults: UserDefaults,
        latestStep: () async throws -> HKQuantitySample?,
        save: ([HKQuantitySample]) async throws -> Void
    ) async throws -> Int {
        let key = "wbs.stepCursor.v3.\(deviceId)"
        var cursor = defaults.integer(forKey: key)
        if cursor == 0 {
            // A legacy build could write steps after a previous minute-based build.
            cursor = defaults.integer(forKey: "wbs.stepCursor.v2.\(deviceId)")
            if let previous = try await latestStep() {
                // Only the legacy writer included the counter at endDate.
                let legacy = previous.metadata?[HKMetadataKeySyncIdentifier] == nil
                cursor = max(cursor, Int(previous.endDate.timeIntervalSince1970) + (legacy ? 1 : 0))
            }
        }
        let start = max(cursor, nowTs / 60 * 60 - 7 * 86_400)
        let plan = try await StepExportPlan.read(source: store, deviceId: deviceId, from: start, nowTs: nowTs)
        guard let next = plan.nextStart else { return 0 }

        let type = HKQuantityType(.stepCount)
        for index in stride(from: 0, to: plan.minutes.count, by: 5_000) {
            let batch = plan.minutes[index...].prefix(5_000)
            let samples = batch.map { minute in
                let date = Date(timeIntervalSince1970: TimeInterval(minute.start))
                return HKQuantitySample(
                    type: type,
                    quantity: HKQuantity(unit: .count(), doubleValue: Double(minute.count)),
                    start: date, end: date.addingTimeInterval(60),
                    metadata: [
                        HKMetadataKeySyncIdentifier: "wbs:steps:\(deviceId):\(minute.start)",
                        HKMetadataKeySyncVersion: 1,
                    ]
                )
            }
            try await save(samples)
            if batch.endIndex < plan.minutes.endIndex {
                defaults.set(plan.minutes[batch.endIndex].start, forKey: key)
            }
        }
        defaults.set(next, forKey: key)
        return plan.minutes.count
    }

    // MARK: - Staged Sleep Sessions (lifted from NOOP's HealthKitBridge)

    private static func sleepPlan(_ sessions: [CachedSleepSession]) -> [HealthWriteback.MergedSleepEntry] {
        let blocks = sessions.map { SleepStageTotals.NightBlock(start: $0.effectiveStartTs, end: $0.endTs) }
        let groups = SleepStageTotals.bridgedNightGroups(blocks, offsetSec: TimeZone.current.secondsFromGMT())
            .map { g in
                g.indices.map { i -> HealthWriteback.SleepFragment in
                    let s = sessions[i]
                    return .init(
                        startTs: s.startTs,
                        effectiveStartTs: s.effectiveStartTs,
                        endTs: s.endTs,
                        stagesJSON: s.stagesJSON
                    )
                }
            }

        return HealthWriteback.mergedSleepPlan(groups: groups)
    }

    private func writeSleepSessions(_ sessions: [CachedSleepSession]) async throws -> Int {
        guard let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis),
              healthStore.authorizationStatus(for: type) == .sharingAuthorized else { return 0 }

        var samples: [HKCategorySample] = []
        var keys: [String] = []
        for entry in Self.sleepPlan(sessions) {
            let key = HealthWriteback.appleHealthSleepKey(startTs: entry.keyStartTs)
            let meta = [HKMetadataKeyExternalUUID: key]
            keys.append(contentsOf: entry.allKeyStartTs.map { HealthWriteback.appleHealthSleepKey(startTs: $0) })
            samples.append(HKCategorySample(
                type: type,
                value: HKCategoryValueSleepAnalysis.inBed.rawValue,
                start: Date(timeIntervalSince1970: TimeInterval(entry.spanStart)),
                end: Date(timeIntervalSince1970: TimeInterval(entry.spanEnd)),
                metadata: meta
            ))
            for seg in entry.intervals {
                let value: HKCategoryValueSleepAnalysis
                switch seg.kind {
                case .awake:       value = .awake
                case .light:       value = .asleepCore
                case .deep:        value = .asleepDeep
                case .rem:         value = .asleepREM
                case .unspecified: value = .asleepUnspecified
                }
                samples.append(HKCategorySample(
                    type: type,
                    value: value.rawValue,
                    start: Date(timeIntervalSince1970: TimeInterval(seg.start)),
                    end: Date(timeIntervalSince1970: TimeInterval(seg.end)),
                    metadata: meta
                ))
            }
        }
        guard !samples.isEmpty else { return 0 }
        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: keys),
        ])
        _ = try await healthStore.deleteObjects(of: type, predicate: pred)
        try await healthStore.save(samples)
        return samples.count
    }

    // MARK: - Overnight Vitals

    private func overnightVitals(
        store: WhoopStore,
        source: String,
        computedDeviceId: String,
        rescoredDays: [DailyMetric],
        fromDate: Date,
        now: Date,
        sessions: [CachedSleepSession],
        includeSpo2: Bool = true
    ) async throws -> [VitalID: HKQuantitySample] {
        let cal = Calendar.current
        let nowTs = Int(now.timeIntervalSince1970)
        let to = Self.dayString(now)
        let from = Self.dayString(fromDate)
        let missed = pendingVitals
        var rows = try await store.dailyMetrics(deviceId: computedDeviceId, from: from, to: to)
        var nights = sessions
        // A session can start the evening before its wake date, outside the normal backfill.
        for key in Set(missed.map(\.day)) where key <= to {
            if key < from {
                rows += try await store.dailyMetrics(deviceId: computedDeviceId, from: key, to: key)
            }
            guard let date = Self.date(from: key), let day = cal.dateInterval(of: .day, for: date) else { continue }
            let start = Int(day.start.timeIntervalSince1970) - 18 * 3600
            let end = Int(min(day.end, fromDate).timeIntervalSince1970)
            guard start < end else { continue }
            let earlier = try await store.sleepSessions(deviceId: computedDeviceId, from: start, to: end - 1, limit: 200)
            nights += earlier.filter { Self.dayString(Date(timeIntervalSince1970: TimeInterval($0.endTs))) == key }
        }

        let newestHrTs: Int?
        if nights.contains(where: { nowTs - $0.endTs < Spo2Scoring.openNightMaxHoldSeconds }) {
            newestHrTs = try await store.hrBuckets(
                deviceId: source,
                from: max(0, nowTs - 86_400),
                to: nowTs,
                bucketSeconds: 60
            ).last?.ts
        } else {
            newestHrTs = nil
        }

        // Group sleep sessions by wake day and stamp vitals strictly inside the primary sleep cycle.
        var sessionsByDay: [String: [CachedSleepSession]] = [:]
        for s in nights where s.endTs > s.effectiveStartTs {
            let wakeDate = Date(timeIntervalSince1970: TimeInterval(s.endTs))
            sessionsByDay[Self.dayString(wakeDate), default: []].append(s)
        }

        var sleepStampByDay: [String: Date] = [:]
        for (day, daySessions) in sessionsByDay {
            if let primary = daySessions.max(by: { ($0.endTs - $0.effectiveStartTs) < ($1.endTs - $1.effectiveStartTs) }),
               let sampleTs = Spo2Scoring.sleepCycleSampleTimestamp(
                   sessionStartTs: primary.effectiveStartTs,
                   sessionEndTs: primary.endTs
               ) {
                sleepStampByDay[day] = Date(timeIntervalSince1970: TimeInterval(sampleTs))
            }
        }

        var candidates: [VitalID: HKQuantitySample] = [:]

        func add(_ id: HKQuantityTypeIdentifier, _ unit: HKUnit, _ value: Double, _ day: String, _ at: Date) {
            let vital = VitalID(metric: id.rawValue, day: day)
            guard day >= from || missed.contains(vital),
                  let type = HKQuantityType.quantityType(forIdentifier: id), canWriteVital(type) else { return }
            var metadata: [String: Any] = [
                HKMetadataKeySyncIdentifier: vital.key,
                HKMetadataKeySyncVersion: Int(now.timeIntervalSince1970 * 1000),
            ]
            if id == .bodyTemperature {
                // HealthKit has no wrist location for Body Temperature.
                metadata[HKMetadataKeyBodyTemperatureSensorLocation] = HKBodyTemperatureSensorLocation.other.rawValue
            }
            candidates[vital] = HKQuantitySample(
                type: type,
                quantity: HKQuantity(unit: unit, doubleValue: value),
                start: at,
                end: at,
                metadata: metadata
            )
        }

        for row in rows {
            guard let date = Self.date(from: row.day) else { continue }
            let fallback = cal.date(bySettingHour: 6, minute: 0, second: 0, of: date) ?? date
            let at = sleepStampByDay[row.day] ?? fallback

            if let rhr = row.restingHr, rhr >= 25, rhr <= 140 {
                add(.restingHeartRate, HKUnit.count().unitDivided(by: .minute()), Double(rhr), row.day, at)
            }
            // All HRV samples belong to the serialized five-minute writer, never an extra nightly sample.
            if let inSleepAt = sleepStampByDay[row.day],
               let latestEnd = sessionsByDay[row.day]?.map(\.endTs).max(),
               Spo2Scoring.isSleepEnded(endTs: latestEnd, newestHeartRateTs: newestHrTs, nowTs: nowTs) {
                if includeSpo2, let spo2 = row.spo2Pct, spo2 >= 70, spo2 <= 100 {
                    add(.oxygenSaturation, .percent(), spo2 / 100.0, row.day, inSleepAt)
                }
                // Older builds could file a 4.0 estimate under 5.0. Never export from that cache alone.
                if source == deviceId, bodyTemperatureAccess == .sharingAuthorized,
                   computedDeviceId == StrapProtocolAdapter.computedDeviceId(for: .whoop5),
                   newestHrTs != nil || nowTs - latestEnd >= Spo2Scoring.openNightMaxHoldSeconds,
                   let celsius = row.skinTempC, (28...42).contains(celsius),
                   rescoredDays.contains(where: { $0.day == row.day && $0.skinTempC == celsius }),
                   try await Spo2Scoring.incompleteNight(days: [row], today: to, store: store, deviceId: source) == nil {
                    add(.bodyTemperature, .degreeCelsius(), celsius, row.day, inSleepAt)
                }
            }
            if let rr = row.respRateBpm, rr >= 5, rr <= 45 {
                add(.respiratoryRate, HKUnit.count().unitDivided(by: .minute()), rr, row.day, at)
            }
        }

        return candidates
    }

    // MARK: - Detected Workouts

    private func writeDetectedWorkouts(store: WhoopStore, computedDeviceId: String, fromTs: Int, toTs: Int) async throws -> Int {
        guard healthStore.authorizationStatus(for: .workoutType()) == .sharingAuthorized else { return 0 }
        let rows = try await store.workouts(deviceId: computedDeviceId, from: fromTs, to: toTs, limit: 200)
        guard !rows.isEmpty else { return 0 }

        let workoutOnly = energySetup == nil && energyNotice == nil && writableEnergy.contains(EnergyExport.active)
        var prior = EnergyExport.History()
        if workoutOnly {
            prior = try await energyHistory(
                from: Date(timeIntervalSince1970: TimeInterval(fromTs)),
                to: Date(timeIntervalSince1970: TimeInterval(toTs)),
                types: [EnergyExport.active]
            )
        }
        let keys = rows.map { HealthWriteback.appleHealthWorkoutKey(startTs: $0.startTs) }
        let pred = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: HKSource.default()),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyExternalUUID, allowedValues: keys),
        ])
        _ = try await healthStore.deleteObjects(of: .workoutType(), predicate: pred)

        var written = 0
        for row in rows {
            let start = Date(timeIntervalSince1970: TimeInterval(row.startTs))
            let end = Date(timeIntervalSince1970: TimeInterval(row.endTs))
            guard end > start else { continue }
            let config = HKWorkoutConfiguration()
            config.activityType = Self.activityType(forSport: row.sport)
            let builder = HKWorkoutBuilder(healthStore: healthStore, configuration: config, device: .local())
            do {
                try await builder.beginCollection(at: start)
                try await builder.addMetadata([HKMetadataKeyExternalUUID: HealthWriteback.appleHealthWorkoutKey(startTs: row.startTs)])
                if workoutOnly, let sample = EnergyExport.workoutSample(
                    kcal: row.energyKcal, start: start, end: end, setup: energySetup, existing: prior
                ) {
                    try await builder.addSamples([sample])
                    prior.record(sample, fromThisApp: true)
                }
                try await builder.endCollection(at: end)
                if try await builder.finishWorkout() != nil { written += 1 }
            } catch {
                builder.discardWorkout()
                throw error
            }
        }
        return written
    }

    // MARK: - Formatting helpers

    private static func activityType(forSport sport: String) -> HKWorkoutActivityType {
        switch sport.lowercased() {
        case "running": return .running
        case "walking": return .walking
        case "hiking": return .hiking
        case "cycling": return .cycling
        case "hiit": return .highIntensityIntervalTraining
        case "yoga": return .yoga
        case "swimming": return .swimming
        case "strength", "weightlifting": return .traditionalStrengthTraining
        default: return .other
        }
    }

    private static let dayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    static func dayString(_ date: Date) -> String {
        dayFormatter.string(from: date)
    }

    static func date(from day: String) -> Date? {
        dayFormatter.date(from: day)
    }

    #if DEBUG && targetEnvironment(simulator)
    func applyPreviewMock() {
        authState = .authorized
        canRequestHealthAccess = false
        energyPermissionNotice = nil
        lastLiveWriteAt = Date().addingTimeInterval(-42)
        lastFullWriteAt = Date().addingTimeInterval(-840)
        liveSamplesWrittenToday = 35_377
        failures.removeAll()
    }
    #endif
}
