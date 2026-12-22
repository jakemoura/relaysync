import Foundation
import WhoopProtocol

/// On-device estimates for Health export, not the combined daily calorie cache.
public struct EnergyProfile: Sendable {
    public struct RestingTime: Codable, Equatable, Sendable {
        public let start: Int
        fileprivate var measured = IndexSet()
        fileprivate var filled = IndexSet()

        fileprivate var seconds: Int { measured.count + filled.count }
    }

    public struct Minute: Equatable, Sendable {
        fileprivate let time: RestingTime
        public let activity: ActiveMinute?
        fileprivate let restingPerSecond: Double
        fileprivate let awake: IndexSet

        public var start: Int { time.start }
        public var activeKcal: Double { activity?.kcal ?? 0 }
        public var restingSeconds: Int { time.seconds }
        public var restingKcal: Double { restingPerSecond * Double(time.seconds) }

        public func restingEstimate(after prior: RestingTime?, previousKcal: Double?) -> (time: RestingTime, kcal: Double)? {
            guard let prior, prior.start == start else {
                // Never relabel an untracked estimate as sleep just because its total matches.
                guard time.seconds > 0 else { return nil }
                if let previousKcal, time.measured.count < 60,
                   restingPerSecond * Double(time.measured.count) + 1e-7 < previousKcal { return nil }
                return (time, restingKcal)
            }
            // Only explicit wake evidence can withdraw a previously filled second.
            guard time.seconds > 0 || !prior.filled.isDisjoint(with: awake) else { return nil }
            var result = time
            result.measured.formUnion(prior.measured)
            result.filled.formUnion(prior.filled)
            result.filled.subtract(result.measured)
            result.filled.subtract(awake)
            return (result, restingPerSecond * Double(result.seconds))
        }
    }

    public enum State: String, Codable, Sendable {
        case asleep
        case awakePassive = "awake_passive"
        case activeWorkout = "active_workout"
    }

    public struct ActivityContext {
        public var pulseStart = 0
        public var sharedRestingPulse: (start: Int, bpm: Int)?
        public var stepStart = 0
        public var asleep = IndexSet()
        public var offWrist = IndexSet()
        public var workouts = IndexSet()
        public var gravity: [GravitySample] = []

        public init() {}
    }

    public enum Signal: String, Codable, Sendable {
        case resting, estimate, steps, effort, motion, workout, exclusion
    }

    public struct ActiveMinute: Codable, Equatable, Sendable {
        public let start: Int
        public let state: State
        // Local credit pages written before strap attribution have no recording device.
        public var recordingDeviceId: String?
        fileprivate var locomotion: Double?
        fileprivate var effort: Double?
        fileprivate var motion: Double?
        fileprivate let fallback: Double
        fileprivate var workout: Double?
        fileprivate var stepSeconds: Int?
        fileprivate var pairedSeconds: Int?
        fileprivate var effortSamples: Int?
        fileprivate var workoutSamples: Int?

        public var hasCompleteSteps: Bool { stepSeconds == 60 }

        public var kcal: Double {
            guard state != .asleep else { return 0 }
            let passive = (locomotion ?? 0) + (effort ?? 0) + (motion ?? fallback)
            return state == .activeWorkout ? max(passive, workout ?? 0) : passive
        }

        // Keep the amount of evidence needed for a retry, not the measurements.
        public func inputCounts(changedFrom prior: Self? = nil) -> [Signal: Int] {
            if state == .asleep { return [.exclusion: 1] }
            var counts = [Signal: Int]()
            if prior == nil || state != prior?.state || fallback != prior?.fallback { counts[.estimate] = 1 }
            if locomotion != nil, locomotion != prior?.locomotion { counts[.steps] = max(1, stepSeconds ?? 0) }
            if effort != nil, effort != prior?.effort { counts[.effort] = effortSamples ?? 1 }
            if motion != nil, motion != prior?.motion { counts[.motion] = pairedSeconds ?? 1 }
            if workout != nil, workout != prior?.workout { counts[.workout] = workoutSamples ?? 1 }
            return counts
        }

        // A missing stream during a retry isn't a measured zero. Sleep, on the other hand,
        // supersedes all three components, even if it arrived after a live estimate.
        public func fillingGaps(from prior: Self?) -> Self {
            guard let prior, start == prior.start, state != .asleep, prior.state != .asleep else { return self }
            // Replaying an overlapping reading must not transfer a saved minute to another strap.
            guard recordingDeviceId == prior.recordingDeviceId else { return prior }
            var result = self
            // Partial counters establish a lower bound, not a correction to a longer walk.
            if !hasCompleteSteps, let saved = prior.locomotion, saved >= (locomotion ?? 0) {
                result.locomotion = saved
                result.stepSeconds = prior.stepSeconds
            }
            // A shorter pulse snapshot can move the mean either way. Only effort needs
            // a resting pulse, so its saved evidence can differ from the workout's.
            if let saved = prior.effort, effort == nil || (effortSamples ?? 60) < (prior.effortSamples ?? 60) {
                result.effort = saved
                result.effortSamples = prior.effortSamples
            }
            if state == .activeWorkout, let saved = prior.workout,
               workout == nil || (workoutSamples ?? 60) < (prior.workoutSamples ?? 60) {
                result.workout = saved
                result.workoutSamples = prior.workoutSamples
            }
            if motion == nil || (pairedSeconds ?? 0) < (prior.pairedSeconds ?? 0) {
                result.motion = prior.motion
                result.pairedSeconds = prior.pairedSeconds
            }
            return result
        }
    }

    public static let validPulse = 30...230
    public static let validRestingHR = 30...120
    public let user: UserProfile
    private let restingPerSecond: Double
    public var restingKcalPerMinute: Double { restingPerSecond * 60 }

    public init?(age: Int, sex: String, weightKg: Double, heightCm: Double) {
        guard (18...110).contains(age), (25...350).contains(weightKg),
              (100...250).contains(heightCm), sex == "male" || sex == "female" else { return nil }
        user = UserProfile(weightKg: weightKg, heightCm: heightCm, age: Double(age), sex: sex)
        // Simplified Mifflin-St Jeor equation (1990), kcal per 24 hours.
        let adjustment = sex == "male" ? 5.0 : -161.0
        restingPerSecond = (10 * weightKg + 6.25 * heightCm - 5 * Double(age) + adjustment) / 86_400
    }

    public func stepKcal(_ steps: Int) -> Double {
        0.00034 * user.weightKg * Double(max(0, steps))
    }

    public func activeMinute(start: Int, state: State, steps: Int?, meanHR: Double?,
                             restingHR: Int?, imuActivity: Double? = nil) -> ActiveMinute {
        let pulse = meanHR.flatMap { value in
            (Double(Self.validPulse.lowerBound)...Double(Self.validPulse.upperBound)).contains(value) ? value : nil
        }
        let effort: Double?
        if let pulse, let restingHR, Self.validRestingHR.contains(restingHR) {
            effort = 0.0088 * min(50, max(0, pulse - Double(restingHR)))
        } else {
            effort = nil
        }
        let motion = imuActivity.flatMap { score -> Double? in
            guard score.isFinite else { return nil }
            return 0.14 * restingKcalPerMinute * min(1, max(0, score))
        }
        var workout: Double?
        if state == .activeWorkout, let pulse {
            let gross = Calories.activeKcalPerS(Calories.resolveCoeffs(user.sex), hr: pulse,
                                                hrmax: Double(Self.validPulse.upperBound),
                                                weightKg: user.weightKg, age: user.age) * 60
            workout = max(0, gross - restingKcalPerMinute)
        }
        return ActiveMinute(start: start, state: state, locomotion: steps.map(stepKcal),
                            effort: effort, motion: motion, fallback: 0.067 * restingKcalPerMinute,
                            workout: workout)
    }

    public struct Movement {
        public fileprivate(set) var steps = 0
        fileprivate var observed = 0
        fileprivate var paired = 0
        fileprivate var moving = 0

        fileprivate var countedSteps: Int? { steps > 0 || observed == 60 ? steps : nil }
        fileprivate var imuActivity: Double? { paired >= 30 ? Double(moving) / Double(paired) : nil }
    }

    public static func movement(_ samples: [StepSample], before cutoff: Int,
                                context: ActivityContext = .init()) -> [Int: Movement] {
        // Only the immediately preceding counter can start a delta at the consent boundary.
        let earliest = context.stepStart > 0 ? context.stepStart - 1 : 0
        let rows = samples.filter { $0.ts >= earliest && $0.ts < cutoff }.sorted { $0.ts < $1.ts }
        guard let newest = rows.last else { return [:] }
        // As in StepExportPlan, a partial history transfer hasn't finished its last minute.
        let end = (newest.ts + 1) / 60 * 60
        var acceleration = [Int: Double]()
        for row in context.gravity {
            if let g = row.dynAccel, (0...8).contains(g) { acceleration[row.ts] = g }
        }
        var minutes = [Int: Movement]()
        // Match StepExportPlan's one-minute counter scope and one carried baseline.
        // An activity label in a later minute must not discard earlier unlabelled steps.
        var index = 1
        while index < rows.count && rows[index].ts < end {
            let start = rows[index].ts / 60 * 60
            let baseline = index - 1
            while index < rows.count && rows[index].ts < start + 60 { index += 1 }
            guard start >= context.stepStart else { continue }
            var minute = Movement()
            var previous = rows[baseline].ts
            _ = StepsCounter.tally(sorted: Array(rows[baseline..<index])) { decision in
                let ts = decision.sample.ts
                defer { previous = ts }
                guard !context.offWrist.contains(ts),
                      decision.steps > 0 || decision.reason == .unchanged else { return }
                if ts > previous + 1, context.offWrist.intersects(integersIn: previous..<ts) { return }
                minute.steps += decision.steps
                guard ts == previous + 1 else { return }
                minute.observed += 1
                // Fraction of paired seconds moving without a counter advance. Use the
                // strap's gravity-removed magnitude, not changes in wrist orientation.
                if let g = acceleration[ts] {
                    minute.paired += 1
                    if decision.steps == 0 && g > dynAccelStillThresholdG { minute.moving += 1 }
                }
            }
            if minute.observed > 0 || minute.steps > 0 { minutes[start] = minute }
        }
        return minutes
    }

    public func minutes(_ samples: [HRSample], restingHR: Int?, before now: Int,
                        asleep: IndexSet = [], awake: IndexSet = [], steps: [StepSample] = [],
                        context: ActivityContext = .init()) -> [Minute] {
        let cutoff = now / 60 * 60
        let valid = samples.filter {
            Self.validPulse.contains($0.bpm) && $0.ts >= 0 && $0.ts < cutoff && !context.offWrist.contains($0.ts)
        }
        let buckets = Dictionary(grouping: valid, by: { $0.ts / 60 * 60 })
        let movement = Self.movement(steps, before: cutoff, context: context)
        let sleeping = context.asleep.union(asleep)
        var starts = Set(buckets.keys).union(movement.keys)
        for range in sleeping.union(awake).rangeView {
            starts.formUnion(stride(from: range.lowerBound / 60 * 60, to: min(cutoff, range.upperBound), by: 60))
        }
        return starts.sorted().compactMap { start -> Minute? in
            // For tied readings the lower pulse gets the interval, never two copies.
            let ordered = buckets[start, default: []].sorted {
                $0.ts == $1.ts ? $0.bpm > $1.bpm : $0.ts < $1.ts
            }
            let cadence = HRZones.medianInterval(ordered)
            let hasPulse = ordered.first?.ts != ordered.last?.ts && cadence <= 30
            let interval = IndexSet(integersIn: start..<(start + 60))
            let wake = awake.intersection(interval)
            var time = RestingTime(start: start)
            time.filled = asleep.intersection(interval).subtracting(wake)
            var sum = 0, count = 0
            for (i, sample) in ordered.enumerated() {
                let next = i + 1 < ordered.count ? ordered[i + 1].ts : start + 60
                guard next > sample.ts else { continue }
                if hasPulse {
                    let end = min(next, sample.ts + Int(cadence))
                    time.measured.insert(integersIn: sample.ts..<end)
                }
                sum += sample.bpm
                count += 1
            }
            time.filled.subtract(time.measured)
            let mean = count > 0 && start >= context.pulseStart ? Double(sum) / Double(count) : nil
            let motion = movement[start]
            let activity: ActiveMinute?
            if !sleeping.isDisjoint(with: interval) {
                activity = activeMinute(start: start, state: .asleep, steps: nil, meanHR: nil, restingHR: nil)
            } else if mean != nil || motion?.countedSteps != nil || motion?.imuActivity != nil {
                let workout = start >= context.pulseStart && !context.workouts.isDisjoint(with: interval)
                let baseline = context.sharedRestingPulse.flatMap { start >= $0.start ? $0.bpm : nil } ?? restingHR
                var estimate = activeMinute(start: start, state: workout ? .activeWorkout : .awakePassive,
                                            steps: motion?.countedSteps, meanHR: mean, restingHR: baseline,
                                            imuActivity: motion?.imuActivity)
                estimate.stepSeconds = motion?.observed
                estimate.pairedSeconds = motion?.paired
                if estimate.effort != nil { estimate.effortSamples = count }
                if estimate.workout != nil { estimate.workoutSamples = count }
                activity = estimate
            } else {
                activity = nil
            }
            guard activity != nil || time.seconds > 0 || !wake.isEmpty else { return nil }
            return Minute(time: time, activity: activity, restingPerSecond: restingPerSecond, awake: wake)
        }
    }
}
