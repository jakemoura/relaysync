import XCTest
@testable import StrandAnalytics
import WhoopProtocol

/// Unit tests for the shared windowed step kernel `StepsCounter.stepsInWindow` (#398). The same
/// wrap-aware positive-delta math the daily total uses (see StepsDailyTests), but exercised directly and
/// order-independently so a manual-workout window can reuse it. Returns the RAW motion-tick total (before
/// the caller's `stepTicksPerStep` calibration).
final class StepsCounterTests: XCTestCase {

    private func step(_ ts: Int, _ counter: Int, _ activityClass: Int? = nil) -> StepSample {
        StepSample(ts: ts, counter: counter, activityClass: activityClass)
    }

    func testSumsPositiveConsecutiveDeltas() {
        // counters 100 -> 150 -> 220 => deltas 50 + 70 = 120
        XCTAssertEqual(StepsCounter.stepsInWindow([step(0, 100), step(60, 150), step(120, 220)]), 120)
    }

    func testSortsUnorderedInput() {
        // Same three samples shuffled — the kernel sorts by ts, so the result is identical (120).
        XCTAssertEqual(StepsCounter.stepsInWindow([step(120, 220), step(0, 100), step(60, 150)]), 120)
    }

    func testHandlesU16Wraparound() {
        // 65500 -> 20 wraps: (20 - 65500) & 0xFFFF = 56, a small real increment; then 20 -> 80 => 60.
        XCTAssertEqual(StepsCounter.stepsInWindow([step(0, 65_500), step(60, 20), step(120, 80)]), 116)
    }

    func testFewerThanTwoSamplesIsNil() {
        XCTAssertNil(StepsCounter.stepsInWindow([]))
        XCTAssertNil(StepsCounter.stepsInWindow([step(0, 100)]))
    }

    func testNoForwardMovementIsNil() {
        // Flat counter across the window => no positive delta => nil (not 0).
        XCTAssertNil(StepsCounter.stepsInWindow([step(0, 500), step(60, 500), step(120, 500)]))
    }

    func testDropsBigGapDeltaAsBoundary() {
        // A jump >= 512 (sync-gap / reboot boundary) is dropped; the real 40 + 30 survive.
        // 100 -> 140 (=40) -> 5000 (=4860, dropped) -> 5030 (=30) => 70.
        XCTAssertEqual(StepsCounter.stepsInWindow(
            [step(0, 100), step(60, 140), step(120, 5_000), step(180, 5_030)]), 70)
    }

    func testMaxStepDeltaBoundaryIsExclusive() {
        // Exactly maxStepDelta (512) is dropped; 511 counts.
        XCTAssertEqual(StepsCounter.stepsInWindow([step(0, 0), step(128, 512)]), nil)   // absolute guard
        XCTAssertEqual(StepsCounter.stepsInWindow([step(0, 0), step(128, 511)]), 511)
    }

    func testRejectsPhysicallyImpossibleOneSecondSpikeButAllowsSameTicksAcrossTime() {
        XCTAssertNil(StepsCounter.stepsInWindow([step(0, 100), step(1, 107)]))
        XCTAssertEqual(StepsCounter.stepsInWindow([step(0, 100), step(2, 107)]), 7)
        XCTAssertEqual(StepsCounter.stepsInWindow([step(0, 100), step(1, 104)]), 4)
    }

    func testSparseClassedStreamCountsOnlyWalkAndRunDeltas() {
        // Attribute each counter delta to the later sample, matching the strap's per-record class.
        // still: +10 ignored; walk: +20; run: +15; unknown: +25 ignored => 35 locomotion ticks.
        XCTAssertEqual(StepsCounter.stepsInWindow([
            step(0, 100, 0),
            step(10, 110, 0),
            step(20, 130, 1),
            step(30, 145, 2),
            step(40, 170, nil),
        ]), 35)
    }

    func testOneSecondCounterKeepsDelayedStepsAcrossMinutesAndRebaselinesAfterReset() {
        let samples = [
            step(57, 300, 1), step(58, 302, 0), step(59, 303, 0),
            step(60, 315, 0), step(61, 317, 1), step(62, 0, 0), step(63, 1, 1),
        ]
        XCTAssertEqual(StepsCounter.stepsInWindow(samples), 18)
        XCTAssertEqual(StepsCounter.stepsInWindow(Array(samples[...2])), 3)
        XCTAssertEqual(StepsCounter.stepsInWindow(Array(samples[2...])), 15)
    }

    func testDelayedBatchDoesNotAdmitSustainedSpikesOrUnclassifiedJumps() {
        let sustained = (0...8).map { step($0, $0 * 12, 1) }
        XCTAssertEqual(StepsCounter.stepsInWindow(sustained), 12)
        XCTAssertEqual(StepsCounter.stepsInWindow([
            step(0, 0, 1), step(1, 15, 1), step(2, 27, 1), step(3, 29, 2),
            step(4, 34, 1), step(5, 50, 1), step(6, 62, nil), step(7, 74, 1),
        ]), 17)
        XCTAssertNil(StepsCounter.stepsInWindow([step(0, 100), step(1, 112)]))
    }

    func testTraceExplainsEveryChangeWithoutResettingTheBatchBudget() {
        let samples = [
            step(0, 65_532, 0), step(1, 65_532, 1), step(2, 0, 1), step(3, 12, 1),
            step(4, 24, 1), step(9, 28, 0), step(10, 2, 0), step(14, 8, 1)
        ]
        let trace = StepsCounter.trace(samples)
        XCTAssertEqual(trace.map(\.sample), samples)
        XCTAssertEqual(trace.map(\.steps), [0, 0, 4, 12, 0, 0, 0, 6])
        XCTAssertEqual(trace.map(\.reason), [
            .baseline, .unchanged, .counted, .delayedBatch, .rateExceeded, .inactive, .resetOrJump, .acrossGap
        ])
        XCTAssertEqual(trace.map(\.steps).reduce(0, +), StepsCounter.stepsInWindow(samples))
    }

    func testLegacyUnclassedStreamKeepsCounterFallback() {
        // Rows written before activityClass existed must retain their historical estimate.
        XCTAssertEqual(StepsCounter.stepsInWindow([
            step(0, 100), step(10, 140), step(20, 170),
        ]), 70)
    }
}
