import HealthKit
import StrandAnalytics
import StrandImport
import WhoopProtocol

struct EnergyExport {
    static let resting = HKQuantityType(.basalEnergyBurned)
    static let active = HKQuantityType(.activeEnergyBurned)
    static let batchSeconds = 5 * 60

    struct Day {
        let range: Range<Int>
        var readings: [HRSample] = []
        var restingHR: Int?
        var primaryNight: Range<Int>?
        var steps: [StepSample] = []
        var nextDayPulse: Int?
        var context = EnergyProfile.ActivityContext()
        var isRetryOnly = false

        func completeWindow(since consent: Int = 0, before cutoff: Int = .max) -> Range<Date>? {
            let start = (max(range.lowerBound, consent) + 59) / 60 * 60
            let end = min(range.upperBound, cutoff) / 60 * 60
            guard start < end else { return nil }
            return EnergyExport.interval(start, end)
        }
    }

    struct History {
        private(set) var estimates: [String: HKQuantitySample] = [:]
        private var legacyCoverage: [HKQuantityType: [Range<Date>]]

        init(owned: [HKQuantitySample] = [], ownedWorkouts: [Range<Date>] = []) {
            legacyCoverage = [EnergyExport.active: ownedWorkouts]
            for sample in owned { record(sample, fromThisApp: true) }
        }

        mutating func record(_ sample: HKQuantitySample, fromThisApp: Bool) {
            guard fromThisApp else { return }
            if let key = sample.metadata?[HKMetadataKeySyncIdentifier] as? String,
               key.hasPrefix("wbs:energy:\(sample.quantityType.identifier):") {
                estimates[key] = sample
            } else if sample.quantityType == EnergyExport.resting || sample.quantity.doubleValue(for: .kilocalorie()) > 0 {
                // Older RelaySync samples lack sync IDs. Avoid duplicating them, but never delete them.
                legacyCoverage[sample.quantityType, default: []].append(sample.startDate..<sample.endDate)
            }
        }

        mutating func recordWorkout(_ interval: Range<Date>, fromThisApp: Bool, activeKcal: Double?) {
            guard fromThisApp, let activeKcal, activeKcal > 0 else { return }
            legacyCoverage[EnergyExport.active, default: []].append(interval)
        }

        mutating func includeActivity(from history: History) {
            legacyCoverage[EnergyExport.active] = history.legacyCoverage[EnergyExport.active]
            estimates = estimates.filter { $0.value.quantityType != EnergyExport.active }
            for (key, sample) in history.estimates where sample.quantityType == EnergyExport.active {
                estimates[key] = sample
            }
        }

        func covers(_ interval: Range<Date>, type: HKQuantityType = EnergyExport.active) -> Bool {
            legacyCoverage[type, default: []].contains {
                $0.isEmpty ? interval.contains($0.lowerBound) : $0.overlaps(interval)
            }
        }
    }

    struct StepPreview {
        let hasReadings: Bool
        var steps = 0
        var activeKcal = 0.0
    }

    private static func interval(_ start: Int, _ end: Int) -> Range<Date> {
        Date(timeIntervalSince1970: TimeInterval(start))..<Date(timeIntervalSince1970: TimeInterval(end))
    }

    private static func spanning(_ window: Range<Date>?, _ other: Range<Date>) -> Range<Date> {
        guard let window else { return other }
        return min(window.lowerBound, other.lowerBound)..<max(window.upperBound, other.upperBound)
    }

    private static func activityMinutes(_ minutes: [EnergyProfile.Minute], from consent: Int, unworn: Set<Int>) -> IndexSet {
        var observed = IndexSet()
        for minute in minutes where minute.start >= consent && minute.activity != nil {
            observed.insert(integersIn: minute.start..<(minute.start + 60))
        }
        for start in unworn { observed.insert(integersIn: start..<(start + 60)) }
        return observed
    }

    // Query across gaps, but never use the surrounding readings to confirm a missed minute.
    private static func span(_ seconds: IndexSet) -> Range<Date>? {
        guard let first = seconds.first, let last = seconds.last else { return nil }
        return interval(first, last + 1)
    }

    struct Inputs: Codable, Equatable {
        struct Key: Codable, Hashable {
            let start: Int
            let signal: EnergyProfile.Signal
        }

        struct Requirement: Codable, Equatable {
            let count: Int
            let saveID: UUID?
            var matchingCredits: Set<UUID>?

            var needsChange: Bool { saveID != nil || matchingCredits != nil }

            func confirmed(in ids: Set<UUID>) -> Bool {
                if let saveID { return ids.contains(saveID) }
                return matchingCredits?.isDisjoint(with: ids) == false
            }
        }

        var required: [Key: Requirement] = [:]

        mutating func record(_ signal: EnergyProfile.Signal, at start: Int, count: Int = 1, saveID: UUID? = nil) {
            required[Key(start: start, signal: signal)] = Requirement(count: count, saveID: saveID)
        }

        mutating func record(_ minute: EnergyProfile.ActiveMinute, prior: EnergyProfile.ActiveMinute? = nil,
                             saveID: UUID? = nil) {
            for (signal, count) in minute.inputCounts(changedFrom: prior) {
                record(signal, at: minute.start, count: count, saveID: saveID)
            }
        }

        mutating func include(_ other: Self) {
            required.merge(other.required) { old, new in
                if old.count > new.count || (old.count == new.count && old.needsChange && new.saveID == nil) { return old }
                return new
            }
        }

        // The page can hold several revisions, including saves Health never accepted.
        // A failed read must wait for a matching revision or a genuine correction.
        mutating func identifyCredits(_ previous: Credits, for minutes: [EnergyProfile.Minute], deviceId: String?,
                                      unworn: Set<Int>, since consent: Int) {
            var fresh = [Int: EnergyProfile.ActiveMinute]()
            for minute in minutes where minute.start >= consent {
                fresh[minute.start] = minute.activity
            }
            for (id, batch) in previous.active {
                for prior in batch where prior.start >= consent && prior.recordingDeviceId == deviceId {
                    if unworn.contains(prior.start) {
                        record(.exclusion, at: prior.start)
                        continue
                    }
                    guard var minute = fresh[prior.start] else { continue }
                    minute.recordingDeviceId = deviceId
                    let changes = minute.fillingGaps(from: prior).inputCounts(changedFrom: prior)
                    for signal in minute.inputCounts().keys {
                        let key = Key(start: prior.start, signal: signal)
                        var matches = required[key]?.matchingCredits ?? []
                        if changes[signal] == nil { matches.insert(id) }
                        required[key]?.matchingCredits = matches
                    }
                }
            }
        }

        func incomplete(comparedWith observed: Self, confirmedIDs: Set<UUID>) -> Set<Int> {
            Set(required.compactMap { key, needed in
                guard key.signal != .exclusion, !needed.confirmed(in: confirmedIDs) else { return nil }
                return (observed.required[key]?.count ?? 0) < needed.count ? key.start : nil
            })
        }
    }

    struct Evidence {
        var observed = Inputs()
        var changes = Inputs()
        var covered = IndexSet()
    }

    struct Reconciliation {
        var resting = IndexSet()
        var active = IndexSet()
        var strapRest = Evidence()
        var activity = Evidence()
        var confirmedIDs = Set<UUID>()
        var excluded = IndexSet()
        var absent = IndexSet()
        // A cached group expands the duplicate check, never the set of fresh readings.
        var cachedActivity = IndexSet()
        var activeCleanup = IndexSet()
    }

    static func preview(_ day: Day, profile: EnergyProfile) -> StepPreview {
        let motion = EnergyProfile.movement(day.steps, before: day.range.upperBound, context: day.context)
        let minutes = motion.filter { start, minute in
            start >= day.range.lowerBound && minute.steps > 0 && !day.context.asleep.intersects(integersIn: start..<(start + 60))
        }
        var result = StepPreview(hasReadings: day.steps.contains { day.range.contains($0.ts) })
        for minute in minutes.values {
            result.steps += minute.steps
            result.activeKcal += profile.stepKcal(minute.steps)
        }
        return result
    }

    struct ActiveTotals: Codable {
        var passiveMinutes = 0
        var workoutMinutes = 0
        var estimatedKcal = 0.0
        var coveredKcal = 0.0
        var writtenMinutes = 0
        var writtenKcal = 0.0
    }

    private var activeTotals = ActiveTotals()
    private(set) var samples: [HKQuantitySample] = []
    private(set) var obsolete: [HKQuantitySample] = []
    struct Credits {
        var resting: [UUID: EnergyProfile.RestingTime] = [:]
        var active: [UUID: [EnergyProfile.ActiveMinute]] = [:]
        var isEmpty: Bool { resting.isEmpty && active.isEmpty }
    }

    private var credits = Credits()
    private var activeChanges = Inputs()
    private var restingChanges = Inputs()

    private actor SyncWriter {
        static let shared = SyncWriter()
        private var writing = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        // Actors can reenter at every HealthKit await. Hand off the whole sync, not
        // individual file accesses, so live and full syncs never plan from stale data.
        func withExclusiveAccess(_ operation: (isolated SyncWriter) async throws -> Int) async throws -> Int {
            if writing {
                try Task.checkCancellation()
                await withCheckedContinuation { waiting.append($0) }
            } else {
                writing = true
            }
            defer {
                if waiting.isEmpty {
                    writing = false
                } else {
                    waiting.removeFirst().resume()
                }
            }
            try Task.checkCancellation()
            return try await operation(self)
        }

        // Other apps can read energy metadata without Sleep permission. Keep credit details
        // on this device, keyed only to the exact sample Health returns on the next sync.
        private struct Page: Codable {
            var day: Int
            var credits: [UUID: EnergyProfile.RestingTime] = [:]
            var active: [UUID: [EnergyProfile.ActiveMinute]]?

            // Cover the 14-day resync window plus partial UTC days on either end.
            var name: String { "resting-\(day % 16).json" }

            mutating func prepare(for incoming: Int, retaining pending: IndexSet) {
                // A retry can outlive the slot, or write back after a newer day has used it.
                let newest = max(day, incoming)
                func keep(_ start: Int) -> Bool {
                    let date = start / 86_400
                    return date == newest || date == incoming || pending.intersects(integersIn: start..<(start + 60))
                }
                day = newest
                credits = credits.filter { keep($0.value.start) }
                active = active?.filter { _, minutes in minutes.contains { keep($0.start) } }
            }
        }

        private func page(_ day: Int, in directory: URL) throws -> Page {
            let empty = Page(day: day)
            do {
                let data = try Data(contentsOf: directory.appending(path: empty.name))
                return try JSONDecoder().decode(Page.self, from: data)
            } catch CocoaError.fileReadNoSuchFile {
                return empty
            }
        }

        func read(_ range: Range<Date>, in directory: URL) throws -> Credits {
            var result = Credits()
            let first = Int(range.lowerBound.timeIntervalSince1970) / 86_400
            let last = (Int(range.upperBound.timeIntervalSince1970) - 1) / 86_400
            for day in first...last {
                let saved = try page(day, in: directory)
                for (id, time) in saved.credits where time.start / 86_400 == day {
                    result.resting[id] = time
                }
                for (id, minutes) in saved.active ?? [:] {
                    guard let first = minutes.first, first.start / 86_400 == day else { continue }
                    result.active[id] = minutes
                }
            }
            return result
        }

        func record(_ updates: Credits, retaining pending: IndexSet, in directory: URL) throws {
            var days = [Int: Credits]()
            for (id, time) in updates.resting {
                days[time.start / 86_400, default: Credits()].resting[id] = time
            }
            for (id, minutes) in updates.active {
                guard let first = minutes.first else { continue }
                days[first.start / 86_400, default: Credits()].active[id] = minutes
            }
            for (day, entries) in days {
                try Task.checkCancellation()
                var batch = try page(day, in: directory)
                batch.prepare(for: day, retaining: pending)
                batch.credits.merge(entries.resting) { _, new in new }
                batch.active = (batch.active ?? [:]).merging(entries.active) { _, new in new }
                try EnergySetup.saveProtected(batch, named: batch.name, in: directory)
            }
        }
    }

    private static func recordedSleep(in window: Range<Date>, day: Day, now: Date,
                                      readSleep: (Range<Date>) async throws -> [HKCategorySample]) async throws
        -> (asleep: IndexSet, awake: IndexSet, activeExclusion: IndexSet) {
        // Midnight splits energy by day, not sleep. Later stages only inform the hold.
        let end = window.upperBound
        let contextEnd = Calendar.current.isDate(end, inSameDayAs: now) ? now : end
        let samples: [HKCategorySample]
        do {
            samples = try await readSleep(window.lowerBound..<contextEnd)
        } catch let error as HKError where error.isMissingOrPrivateRead {
            // Unshared sleep is indistinguishable from missing sleep. Neither invalidates strap readings.
            return ([], [], [])
        }
        guard !samples.isEmpty else { return ([], [], []) }
        let nowTs = Int(now.timeIntervalSince1970)
        let lastPulse = day.nextDayPulse.flatMap { $0 <= nowTs ? $0 : nil }
            ?? day.readings.lazy.filter { $0.ts <= nowTs && EnergyProfile.validPulse.contains($0.bpm) }.map(\.ts).max()
        let stages = HKCategoryValueSleepAnalysis.allAsleepValues
        let bridge = TimeInterval(SleepStageTotals.gapBridgeMaxMin * 60)
        var openStart: Date?
        var asleep = IndexSet()
        var awake = IndexSet()
        var excluded = IndexSet()
        // Health supplies stages, not a finished-session flag. Walk backward so an open
        // stage or in-bed span holds back the rest of that sleep, even across short wakes.
        for sample in samples.sorted(by: { $0.endDate > $1.endDate }) {
            guard sample.startDate <= now, sample.startDate < sample.endDate,
                  let stage = HKCategoryValueSleepAnalysis(rawValue: sample.value) else { continue }
            let start = max(sample.startDate, window.lowerBound).timeIntervalSince1970
            let end = min(sample.endDate, window.upperBound).timeIntervalSince1970
            // Any sleep overlap rules out active calories. Only filling missing resting
            // seconds waits for a closed night and lets explicit wake records win.
            if start < end, stages.contains(stage) {
                excluded.insert(integersIn: Int(start.rounded(.down))..<Int(end.rounded(.up)))
            }
            let endTs = Int(sample.endDate.timeIntervalSince1970.rounded(.up))
            let open = HealthWriteback.nightIsStillOpen(endTs: endTs, newestHeartRateTs: lastPulse ?? endTs, now: nowTs)
            let connected = openStart.map { $0.timeIntervalSince(sample.endDate) < bridge } ?? false
            if open || connected {
                openStart = min(openStart ?? sample.startDate, sample.startDate)
                continue
            }
            guard start < end else { continue }
            // Count only whole seconds asleep. Explicit wake time wins over conflicting records.
            if stage == .awake {
                awake.insert(integersIn: Int(start.rounded(.down))..<Int(end.rounded(.up)))
            } else if stages.contains(stage), start.rounded(.up) < end.rounded(.down) {
                asleep.insert(integersIn: Int(start.rounded(.up))..<Int(end.rounded(.down)))
            }
        }
        return (asleep, awake, excluded)
    }

    // Preserve workout-only users. A saved profile, including preview-only, owns all energy choices.
    static func workoutSample(kcal: Double?, start: Date, end: Date, setup: EnergySetup?,
                              existing: History) -> HKQuantitySample? {
        guard setup == nil, let kcal, kcal.isFinite, kcal > 0, end > start,
              !existing.covers(start..<end),
              !existing.estimates.values.contains(where: { $0.quantityType == active && $0.startDate < end && $0.endDate > start })
        else { return nil }
        return HKQuantitySample(type: active, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: kcal),
                                start: start, end: end)
    }

    static func sync(
        _ day: Day, setup: EnergySetup?, allowed: Set<HKQuantityType>, now: Date = Date(),
        deviceId: String? = nil, creditDirectory: URL = EnergySetup.directory,
        restingCleanup: IndexSet = [], activeCleanup: IndexSet = [],
        pendingRest: Inputs = .init(), pendingActivity: Inputs = .init(), retiring: Set<UUID> = [],
        pendingCreditRanges: @MainActor () -> IndexSet = { [] },
        reportActivity: (ActiveTotals) -> Void = { _ in },
        trackReconciliation: (Reconciliation) -> Void = { _ in },
        readSleep: (Range<Date>) async throws -> [HKCategorySample] = { _ in [] },
        existing: (Date, Date, Set<HKQuantityType>) async throws -> History,
        checkpointChanges: ([HKQuantitySample], [HKQuantitySample]) async throws -> Void = { _, _ in },
        save: ([HKQuantitySample]) async throws -> Void,
        remove: ([HKQuantitySample]) async throws -> Void
    ) async throws -> Int {
        guard let setup, let profile = setup.activeProfile else { return 0 }
        let pulseStart = setup.pulseStart ?? day.range.upperBound
        let stepStart = setup.walkingStart ?? day.range.upperBound
        let activeStart = min(pulseStart, stepStart)
        return try await SyncWriter.shared.withExclusiveAccess { writer in
            var types = allowed.intersection(setup.exportTypes)
            if activeStart >= day.range.upperBound { types.remove(active) }
            guard !types.isEmpty, let window = day.completeWindow() else { return 0 }
            var checks = Reconciliation()
            var restingWindow = types.contains(resting) ? window : nil
            var oldWindows: [Range<Date>] = []
            if types.contains(resting), let consent = setup.allDayStart {
                let cutoff = Int(now.timeIntervalSince1970)
                // A previously synced window can have a late overlap. Never refill it.
                for span in restingCleanup.rangeView {
                    let retry = Day(range: span.clamped(to: day.range))
                    guard let old = retry.completeWindow(before: min(consent, cutoff)) else { continue }
                    oldWindows.append(old)
                }
                restingWindow = day.completeWindow(since: consent, before: cutoff)
                if restingWindow == nil { types.remove(resting) }
            }
            guard !types.isEmpty || !oldWindows.isEmpty else { return 0 }
            var asleep = IndexSet()
            var awake = IndexSet()
            var context = types.contains(active) ? day.context : EnergyProfile.ActivityContext()
            context.pulseStart = types.contains(active) ? pulseStart : day.range.upperBound
            context.stepStart = stepStart
            if let consent = setup.sleepStart {
                let start = max(window.lowerBound, Date(timeIntervalSince1970: TimeInterval(consent)))
                let end = min(window.upperBound, now)
                if start < end {
                    let sleep = try await recordedSleep(in: start..<end, day: day, now: now, readSleep: readSleep)
                    try Task.checkCancellation()
                    if types.contains(active) { context.asleep.formUnion(sleep.activeExclusion) }
                    if types.contains(resting) { asleep = sleep.asleep; awake = sleep.awake }
                }
            }
            let from = types.contains(resting) ? day.range.lowerBound : max(activeStart, day.range.lowerBound)
            let needsReadings = types.contains(active) || setup.allDayStart == nil
            let minutes = needsReadings ? profile.minutes(
                day.readings, restingHR: day.restingHR, before: day.range.upperBound,
                asleep: asleep, awake: awake, steps: types.contains(active) ? day.steps : [], context: context
            ).filter { $0.start >= from } : []
            // An explicit full minute off the wrist can correct a live estimate. A gap alone cannot.
            var unworn = Set<Int>()
            for gap in context.offWrist.rangeView {
                let start = (max(gap.lowerBound, day.range.lowerBound, activeStart) + 59) / 60 * 60
                let end = min(gap.upperBound, day.range.upperBound) / 60 * 60
                unworn.formUnion(stride(from: start, to: end, by: 60))
            }
            let previous = needsReadings ? try writer.read(window, in: creditDirectory) : Credits()
            if types.contains(resting), setup.allDayStart == nil {
                for minute in minutes where minute.restingSeconds > 0 {
                    checks.strapRest.observed.record(.resting, at: minute.start, count: minute.restingSeconds)
                }
            }
            if types.contains(active) {
                checks.active = activityMinutes(minutes, from: activeStart, unworn: unworn)
                for minute in minutes where minute.start >= activeStart {
                    if let activity = minute.activity { checks.activity.observed.record(activity) }
                }
                let start = max(activeStart, Int(window.lowerBound.timeIntervalSince1970))
                let end = Int(window.upperBound.timeIntervalSince1970)
                if start < end {
                    checks.activeCleanup = activeCleanup.intersection(IndexSet(integersIn: start..<end))
                }
                for batch in previous.active.values {
                    guard let first = batch.first, let last = batch.last,
                          first.start >= max(activeStart, day.range.lowerBound),
                          last.start + 60 <= day.range.upperBound else { continue }
                    checks.cachedActivity.insert(integersIn: first.start..<(last.start + 60))
                }
            }
            let observed = checks.active.union(checks.activeCleanup)
            var checkedActivity = span(observed)
            let activity = span(observed.union(checks.cachedActivity))
            if activity == nil, types.remove(active) != nil { reportActivity(ActiveTotals()) }
            // Know both scopes before a resting read can fail, including a pre-All day overlap.
            for range in oldWindows + [restingWindow].compactMap({ $0 }) {
                checks.resting.insert(integersIn: Int(range.lowerBound.timeIntervalSince1970)..<Int(range.upperBound.timeIntervalSince1970))
            }
            var planned = false
            defer {
                if !planned {
                    if types.contains(active) {
                        checks.activity.observed.identifyCredits(previous, for: minutes, deviceId: deviceId,
                                                                unworn: unworn, since: activeStart)
                    }
                    trackReconciliation(checks)
                }
            }
            var oldOverlaps: [HKQuantitySample] = []
            for old in oldWindows {
                let history = try await existing(old.lowerBound, old.upperBound, [resting])
                try Task.checkCancellation()
                let cleanup = EnergyExport([], allowed: [resting], existing: history, restingWindow: old)
                oldOverlaps.append(contentsOf: cleanup.obsolete)
            }
            guard !types.isEmpty || !oldOverlaps.isEmpty else { return 0 }
            var prior = History()
            if let restingWindow, let activity, activity != restingWindow {
                // Activity and resting consent can start at different times.
                prior = try await existing(restingWindow.lowerBound, restingWindow.upperBound, [resting])
                try Task.checkCancellation()
                let effort = try await existing(activity.lowerBound, activity.upperBound, [active])
                prior.includeActivity(from: effort)
            } else if let range = restingWindow ?? activity {
                prior = try await existing(range.lowerBound, range.upperBound, types)
            }
            try Task.checkCancellation()
            if let restingWindow, setup.allDayStart == nil {
                for key in pendingRest.required.keys {
                    let minute = interval(key.start, key.start + 60)
                    if restingWindow.overlaps(minute), prior.covers(minute, type: resting) {
                        checks.strapRest.covered.insert(integersIn: key.start..<(key.start + 60))
                    }
                }
            }
            if types.contains(active), let activity {
                // A single fresh minute can reopen a whole saved batch. Check legacy records
                // and any unfinished migration across that batch before rewriting it.
                for sample in prior.estimates.values where sample.quantityType == active {
                    let saved = sample.startDate..<sample.endDate
                    guard previous.active[sample.uuid] != nil, Int(sample.startDate.timeIntervalSince1970) >= activeStart,
                          activity.overlaps(saved) else { continue }
                    checkedActivity = spanning(checkedActivity, saved)
                }
                if let checkedActivity,
                   checkedActivity.lowerBound < activity.lowerBound || checkedActivity.upperBound > activity.upperBound {
                    let full = try await existing(checkedActivity.lowerBound, checkedActivity.upperBound, [active])
                    try Task.checkCancellation()
                    prior.includeActivity(from: full)
                }
                checks.absent = checks.cachedActivity.union(observed)
                for sample in prior.estimates.values where sample.quantityType == active {
                    let times = Int(sample.startDate.timeIntervalSince1970)..<Int(sample.endDate.timeIntervalSince1970)
                    checks.absent.remove(integersIn: times)
                    guard previous.active[sample.uuid] != nil, Int(sample.startDate.timeIntervalSince1970) >= activeStart,
                          let checkedActivity, checkedActivity.overlaps(sample.startDate..<sample.endDate) else { continue }
                    checks.activeCleanup.insert(integersIn: times)
                }
                for span in checks.activeCleanup.union(checks.active).union(checks.cachedActivity).rangeView {
                    for start in stride(from: span.lowerBound, to: span.upperBound, by: 60) {
                        if prior.covers(interval(start, start + 60)) {
                            checks.activity.covered.insert(integersIn: start..<(start + 60))
                        }
                    }
                }
            }
            checks.confirmedIDs = Set(prior.estimates.values.map(\.uuid))
            let incompleteRest = pendingRest.incomplete(comparedWith: checks.strapRest.observed, confirmedIDs: checks.confirmedIDs)
            let incompleteActivity = pendingActivity.incomplete(comparedWith: checks.activity.observed, confirmedIDs: checks.confirmedIDs)
            if !incompleteActivity.isEmpty {
                checks.activity.observed.required = checks.activity.observed.required.filter { !incompleteActivity.contains($0.key.start) }
            }
            let plan = EnergyExport(minutes, allowed: types, existing: prior, restingWindow: restingWindow,
                                    allDayRate: setup.allDayStart == nil ? nil : profile.restingKcalPerMinute,
                                    pastAllDay: setup.pastAllDay ?? [],
                                    sleepStart: setup.sleepStart, previous: previous, activeStart: activeStart,
                                    deviceId: deviceId, unworn: unworn, checkedActivity: checkedActivity,
                                    incompleteRest: incompleteRest, incompleteActivity: incompleteActivity, retiring: retiring)
            checks.activity.changes = plan.activeChanges
            checks.strapRest.changes = plan.restingChanges
            checks.excluded = plan.excludedActivity
            planned = true
            trackReconciliation(checks)
            var totals = plan.activeTotals
            defer { if types.contains(active) { reportActivity(totals) } }
            // A saved activity batch can need a split or deletion even with no new pulse.
            // Plan both metrics before the first mutation, including changes that only save.
            if !oldOverlaps.isEmpty || !plan.obsolete.isEmpty || !plan.samples.isEmpty {
                try await checkpointChanges(oldOverlaps + plan.obsolete, plan.samples)
            }
            // Stage by UUID before saving. A failed save leaves the prior sample's credit intact.
            if !plan.credits.isEmpty {
                let pending = await pendingCreditRanges()
                try writer.record(plan.credits, retaining: pending, in: creditDirectory)
            }
            try Task.checkCancellation()
            if !oldOverlaps.isEmpty {
                try await remove(oldOverlaps)
                try Task.checkCancellation()
            }
            if !plan.samples.isEmpty {
                // Health saves the batch atomically. Removing superseded samples can still fail separately.
                try await save(plan.samples)
                for sample in plan.samples where sample.quantityType == active {
                    totals.writtenMinutes += Int(sample.endDate.timeIntervalSince(sample.startDate)) / 60
                    totals.writtenKcal += sample.quantity.doubleValue(for: .kilocalorie())
                }
            }
            if !plan.obsolete.isEmpty {
                try Task.checkCancellation()
                try await remove(plan.obsolete)
            }
            return plan.samples.count
        }
    }

    init(_ minutes: [EnergyProfile.Minute], allowed: Set<HKQuantityType>, existing: History,
         restingWindow: Range<Date>? = nil, allDayRate: Double? = nil, pastAllDay: IndexSet = [],
         sleepStart: Int? = nil, previous: Credits = .init(),
         activeStart: Int = 0, deviceId: String? = nil, unworn: Set<Int> = [], checkedActivity: Range<Date>? = nil,
         incompleteRest: Set<Int> = [], incompleteActivity: Set<Int> = [], retiring: Set<UUID> = []) {
        let activity = checkedActivity ?? Self.span(Self.activityMinutes(minutes, from: activeStart, unworn: unworn))
        if allowed.contains(Self.resting) {
            if let allDayRate, let restingWindow {
                planAllDay(in: restingWindow, kcalPerMinute: allDayRate, existing: existing)
            } else {
                planResting(minutes.filter { !incompleteRest.contains($0.start) }, existing: existing, window: restingWindow ?? activity,
                            pastAllDay: pastAllDay, sleepStart: sleepStart, previous: previous.resting)
            }
        }
        if allowed.contains(Self.active), let activity {
            let complete = minutes.filter { !incompleteActivity.contains($0.start) || $0.activity?.state == .asleep }
            planActive(complete, existing: existing, window: activity, consent: activeStart,
                       deviceId: deviceId, unworn: unworn, previous: previous.active, retiring: retiring)
        }
    }

    private static func key(_ type: HKQuantityType, _ start: Int) -> String {
        "wbs:energy:\(type.identifier):\(start)"
    }

    private mutating func stage(_ type: HKQuantityType, start: Int, end: Int, kcal: Double,
                                replacing old: HKQuantitySample?) -> UUID {
        let range = Self.interval(start, end)
        if let old, old.startDate == range.lowerBound, old.endDate == range.upperBound,
           abs(old.quantity.doubleValue(for: .kilocalorie()) - kcal) < 1e-7 { return old.uuid }
        let version = old?.metadata?[HKMetadataKeySyncVersion] as? Int ?? 0
        let sample = HKQuantitySample(
            type: type, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: kcal),
            start: range.lowerBound, end: range.upperBound,
            metadata: [HKMetadataKeySyncIdentifier: Self.key(type, start), HKMetadataKeySyncVersion: version + 1]
        )
        samples.append(sample)
        return sample.uuid
    }

    // Elapsed time is neither a pulse reading nor sleep. Never feed it into activity or sleep credits.
    private mutating func planAllDay(in window: Range<Date>, kcalPerMinute: Double, existing: History) {
        let first = Int(window.lowerBound.timeIntervalSince1970)
        let end = Int(window.upperBound.timeIntervalSince1970)
        for start in stride(from: first, to: end, by: 60) {
            let old = existing.estimates[Self.key(Self.resting, start)]
            if existing.covers(Self.interval(start, start + 60), type: Self.resting) {
                if let old { obsolete.append(old) }
            } else {
                _ = stage(Self.resting, start: start, end: start + 60, kcal: kcalPerMinute, replacing: old)
            }
        }
    }

    private mutating func planResting(_ minutes: [EnergyProfile.Minute], existing: History, window: Range<Date>?,
                                      pastAllDay: IndexSet, sleepStart: Int?, previous: [UUID: EnergyProfile.RestingTime]) {
        var unmatched = existing.estimates.filter { $0.value.quantityType == Self.resting }
        for minute in minutes {
            let start = minute.start
            let old = unmatched.removeValue(forKey: Self.key(Self.resting, start))
            let prior = old.flatMap { previous[$0.uuid] }
            let tracksSleep = prior != nil || sleepStart.map { start >= $0 } == true
            // A lower strap-only rate is a correction, not evidence of missing readings.
            let protect = tracksSleep || pastAllDay.contains(start)
            let update = minute.restingEstimate(after: prior,
                previousKcal: protect ? old?.quantity.doubleValue(for: .kilocalorie()) : nil)
            let covered = existing.covers(Self.interval(start, start + 60), type: Self.resting)
            guard let update, update.kcal > 0, !covered else {
                if let old, covered || update != nil { obsolete.append(old) }
                continue
            }
            let id = stage(Self.resting, start: start, end: start + 60, kcal: update.kcal, replacing: old)
            if id != old?.uuid {
                restingChanges.record(.resting, at: start, count: minute.restingSeconds, saveID: id)
            }
            if tracksSleep, update.time != previous[id] {
                credits.resting[id] = update.time
            }
        }
        if let window {
            obsolete += unmatched.values.filter {
                window.contains($0.startDate) && $0.endDate <= window.upperBound
                    && existing.covers($0.startDate..<$0.endDate, type: Self.resting)
            }
        }
    }

    private var excludedActivity = IndexSet()

    private mutating func planActive(_ minutes: [EnergyProfile.Minute], existing: History, window: Range<Date>,
                                     consent: Int, deviceId: String?, unworn: Set<Int>,
                                     previous: [UUID: [EnergyProfile.ActiveMinute]], retiring: Set<UUID>) {
        var byStart = [Int: EnergyProfile.ActiveMinute]()
        var savedByStart = [Int: EnergyProfile.ActiveMinute]()
        for minute in minutes where minute.start >= consent {
            guard var activity = minute.activity else { continue }
            activity.recordingDeviceId = deviceId
            byStart[minute.start] = activity
        }
        var unmatched = existing.estimates.filter {
            $0.value.quantityType == Self.active && window.overlaps($0.value.startDate..<$0.value.endDate)
        }
        // Restore the exact shares before checking legacy singles. After a failed
        // deletion Health can return both, in either order.
        for sample in unmatched.values {
            guard let saved = previous[sample.uuid], Int(sample.startDate.timeIntervalSince1970) >= consent else { continue }
            for prior in saved where savedByStart[prior.start] == nil || !retiring.contains(sample.uuid) {
                savedByStart[prior.start] = prior
            }
        }
        for prior in savedByStart.values {
            if let deviceId, !deviceId.isEmpty, prior.recordingDeviceId == deviceId, unworn.contains(prior.start) {
                continue
            }
            byStart[prior.start] = byStart[prior.start]?.fillingGaps(from: prior) ?? prior
        }
        for (key, sample) in unmatched {
            let start = Int(sample.startDate.timeIntervalSince1970)
            if previous[sample.uuid] != nil, start >= consent { continue }
            let end = Int(sample.endDate.timeIntervalSince1970)
            let times = stride(from: start, to: end, by: 60)
            let wasWalk = sample.metadata?["com.relaysync.energy.walking"] as? Bool == true
            if start < consent || times.contains(where: { time in
                guard !existing.covers(Self.interval(time, time + 60)) else { return false }
                guard let minute = byStart[time] else { return true }
                return wasWalk && minute.state != .asleep && !minute.hasCompleteSteps
            }) {
                // Without a local breakdown, no strap can claim this record as off-wrist.
                for time in times { byStart[time] = nil }
                unmatched[key] = nil
            }
        }

        for start in unworn where byStart[start] == nil {
            excludedActivity.insert(integersIn: start..<(start + 60))
        }
        var batches: [[EnergyProfile.ActiveMinute]] = []
        for minute in byStart.values.sorted(by: { $0.start < $1.start }) {
            if minute.kcal == 0 { excludedActivity.insert(integersIn: minute.start..<(minute.start + 60)) }
            guard minute.state != .asleep else { continue }
            if minute.state == .activeWorkout { activeTotals.workoutMinutes += 1 }
            else { activeTotals.passiveMinutes += 1 }
            let kcal = minute.kcal
            guard kcal > 0 else { continue }
            activeTotals.estimatedKcal += kcal
            if existing.covers(Self.interval(minute.start, minute.start + 60)) {
                activeTotals.coveredKcal += kcal
                continue
            }
            if minute.state == .awakePassive, kcal < 0.5, let last = batches.last?.last,
               last.state == .awakePassive, last.kcal < 0.5, last.start + 60 == minute.start,
               last.start / Self.batchSeconds == minute.start / Self.batchSeconds {
                batches[batches.count - 1].append(minute)
            } else {
                batches.append([minute])
            }
        }
        for start in savedByStart.keys where excludedActivity.contains(start) && !existing.covers(Self.interval(start, start + 60)) {
            activeChanges.record(.exclusion, at: start)
        }
        for var batch in batches {
            guard let first = batch.first, let last = batch.last else { continue }
            let old = unmatched.removeValue(forKey: Self.key(Self.active, first.start))
            let id = stage(Self.active, start: first.start, end: last.start + 60,
                           kcal: batch.reduce(0) { $0 + $1.kcal }, replacing: old)
            if previous[id] != batch {
                for minute in batch where minute.recordingDeviceId == deviceId {
                    activeChanges.record(minute, prior: savedByStart[minute.start], saveID: id)
                }
            }
            if id == old?.uuid, previous[id] == nil {
                // An equal total can help recheck legacy coverage, not identify the original strap.
                for i in batch.indices { batch[i].recordingDeviceId = nil }
            }
            if previous[id] != batch { credits.active[id] = batch }
        }
        obsolete += unmatched.values.sorted { $0.startDate < $1.startDate }
    }
}
