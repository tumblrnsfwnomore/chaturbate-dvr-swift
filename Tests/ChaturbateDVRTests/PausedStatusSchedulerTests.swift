import XCTest
@testable import ChaturbateDVR

private actor ProbeTracker {
    private(set) var started: [Int] = []
    private(set) var finished: [Int] = []
    private(set) var active = 0
    private(set) var peak = 0
    private(set) var firstFinishedBeforeFourthStarted = false
    private(set) var startTimes: [Date] = []

    func start(_ item: Int) {
        started.append(item)
        startTimes.append(Date())
        active += 1
        peak = max(peak, active)
        if item == 3 {
            firstFinishedBeforeFourthStarted = finished.contains(0)
        }
    }

    func finish(_ item: Int) {
        finished.append(item)
        active -= 1
    }
}

final class PausedStatusSchedulerTests: XCTestCase {
    func testRecentlyOnlineChannelsAreCheckedFirst() {
        let candidates: [(username: String, lastOnlineAt: Int64?)] = [
            ("older", 10), ("zeta", nil), ("recent", 30), ("Alpha", nil), ("middle", 20)
        ]
        let sorted = candidates.sorted(by: pausedStatusCheckPrecedes)
        XCTAssertEqual(sorted.map(\.username), ["recent", "middle", "older", "Alpha", "zeta"])
    }

    func testLargeSweepIsBoundedAndDoesNotWaitForSlowestProbe() async {
        let tracker = ProbeTracker()
        await runPacedStatusChecks(Array(0..<600), maxConcurrent: 3, spacingNanoseconds: 0) { item in
            await tracker.start(item)
            if item == 0 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            } else {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            await tracker.finish(item)
        }

        let started = await tracker.started
        let peak = await tracker.peak
        let firstFinishedBeforeFourthStarted = await tracker.firstFinishedBeforeFourthStarted
        XCTAssertEqual(Set(started), Set(0..<600))
        XCTAssertEqual(started.count, 600)
        XCTAssertLessThanOrEqual(peak, 3)
        XCTAssertFalse(firstFinishedBeforeFourthStarted)
    }

    func testCancellationStopsSchedulingFurtherProbes() async throws {
        let tracker = ProbeTracker()
        let task = Task {
            await runPacedStatusChecks(Array(0..<10), maxConcurrent: 2, spacingNanoseconds: 1_000_000_000) { item in
                await tracker.start(item)
                await tracker.finish(item)
            }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        await task.value

        let started = await tracker.started
        XCTAssertEqual(started, [0])
    }

    func testChecksArePacedEvenWhenRequestsCompleteImmediately() async {
        let tracker = ProbeTracker()
        await runPacedStatusChecks(Array(0..<4), maxConcurrent: 3, spacingNanoseconds: 25_000_000) { item in
            await tracker.start(item)
            await tracker.finish(item)
        }

        let times = await tracker.startTimes
        XCTAssertEqual(times.count, 4)
        for (earlier, later) in zip(times, times.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later.timeIntervalSince(earlier), 0.018)
        }
    }
}
