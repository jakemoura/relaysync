import Foundation
import WhoopProtocol

/// Estimate steps from changes in the WHOOP 5/MG cumulative counter, not its absolute value.
/// Daily scoring and minute exports attribute each change to the later reading.
public enum StepsCounter {
    private static let locomotionActivityClasses: Set<Int> = [1, 2]
    // Classed 1 Hz captures show a distinct cluster of 12-15 tick jumps. Treat these
    // as delayed batches, not as evidence that someone took 15 steps in a second.
    private static let delayedBatch = 12...15

    static func hasActivityClasses(_ samples: [StepSample]) -> Bool {
        samples.contains { $0.activityClass != nil }
    }

    private static func isClassed(_ sample: StepSample) -> Bool {
        guard let value = sample.activityClass else { return false }
        return (0...2).contains(value)
    }

    /// Kotlin twin: `StepsCounter.shouldCountDelta`.
    static func shouldCountDelta(activityClass: Int?, hasActivityClasses: Bool) -> Bool {
        !hasActivityClasses || activityClass.map(locomotionActivityClasses.contains) == true
    }

    /// Absolute reboot/wrap guard, independent from the per-second plausibility gate below.
    public static let maxStepDelta = 512
    public static let maxTicksPerSecond = 4

    /// Kotlin twin: `StepsCounter.isPlausibleDelta`.
    static func isPlausibleDelta(previousTs: Int, currentTs: Int, delta: Int) -> Bool {
        guard delta >= 1, delta < maxStepDelta else { return false }
        let elapsed = currentTs - previousTs
        guard elapsed > 0 else { return false }
        let rateAllowance = elapsed >= maxStepDelta / maxTicksPerSecond
            ? maxStepDelta - 1
            : elapsed * maxTicksPerSecond
        return delta <= rateAllowance
    }

    static func daySamples(_ samples: [StepSample], startingAt start: Int) -> [StepSample] {
        // Only bridge midnight when we have both sides of that exact second.
        let lower = samples.contains { $0.ts == start } ? start - 1 : start
        let window = lower..<(start + 86_400)
        return samples.filter { window.contains($0.ts) }
    }

    struct Tally {
        var ticks = 0
        var kept = 0
        var dropped = 0
        var smallest = Int.max
        var largest = 0
    }

    public struct Decision {
        public enum Reason: String {
            case baseline, unchanged, counted, delayedBatch, acrossGap
            case inactive, unknownClass, rateExceeded, resetOrJump
        }

        public let sample: StepSample
        public let delta: Int
        public let reason: Reason
        public var steps: Int {
            switch reason {
            case .counted, .delayedBatch, .acrossGap: return delta
            default: return 0
            }
        }
    }

    public static func trace(_ samples: [StepSample]) -> [Decision] {
        let sorted = samples.sorted { $0.ts < $1.ts }
        guard let first = sorted.first else { return [] }
        var decisions = [Decision(sample: first, delta: 0, reason: .baseline)]
        _ = tally(sorted: sorted) { decisions.append($0) }
        return decisions
    }

    static func tally(sorted: [StepSample], observe: ((Decision) -> Void)? = nil) -> Tally {
        let hasClasses = hasActivityClasses(sorted)
        var result = Tally()
        var batchCredit = delayedBatch.lowerBound
        for (previous, current) in zip(sorted, sorted.dropFirst()) {
            let delta = (current.counter - previous.counter) & 0xffff
            let reason: Decision.Reason
            if current.ts - previous.ts == 1, delta < maxStepDelta, isClassed(previous), isClassed(current) {
                // The instantaneous label can already be "still" when the counter advances.
                // Allow one batch above the normal rate, with the same budget per export minute.
                if current.ts / 60 != previous.ts / 60 { batchCredit = delayedBatch.lowerBound }
                let available = batchCredit + maxTicksPerSecond
                if delta <= maxTicksPerSecond {
                    reason = .counted
                } else {
                    reason = delayedBatch.contains(delta) && delta <= available ? .delayedBatch : .rateExceeded
                }
                // Rejected spikes aren't idle seconds that can fund another batch.
                batchCredit = min(delayedBatch.lowerBound, max(0, available - delta))
            } else {
                batchCredit = delayedBatch.lowerBound
                if delta >= maxStepDelta {
                    reason = .resetOrJump
                } else if !shouldCountDelta(activityClass: current.activityClass, hasActivityClasses: hasClasses) {
                    reason = current.activityClass == nil ? .unknownClass : .inactive
                } else if !isPlausibleDelta(previousTs: previous.ts, currentTs: current.ts, delta: delta) {
                    reason = .rateExceeded
                } else {
                    reason = current.ts - previous.ts == 1 ? .counted : .acrossGap
                }
            }
            let decision = Decision(sample: current, delta: delta, reason: delta == 0 ? .unchanged : reason)
            observe?(decision)
            guard delta > 0 else { continue }
            guard decision.steps > 0 else {
                result.dropped += 1
                continue
            }
            result.ticks += delta
            result.kept += 1
            result.smallest = min(result.smallest, delta)
            result.largest = max(result.largest, delta)
        }
        return result
    }

    /// Raw ticks before user calibration. No baseline or no movement yields nil.
    public static func stepsInWindow(_ samples: [StepSample]) -> Int? {
        let total = tally(sorted: samples.sorted { $0.ts < $1.ts }).ticks
        return total > 0 ? total : nil
    }
}
