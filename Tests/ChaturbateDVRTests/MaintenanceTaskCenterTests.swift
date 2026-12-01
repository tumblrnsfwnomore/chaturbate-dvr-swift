import XCTest
@testable import ChaturbateDVR

@MainActor
final class MaintenanceTaskCenterTests: XCTestCase {
    func testProgressParserReadsMicrosecondsAgainstDuration() {
        XCTAssertEqual(FFmpegProgressParser.fraction(fromLine: "out_time_us=5000000", durationSeconds: 10), 0.5)
        XCTAssertNil(FFmpegProgressParser.fraction(fromLine: "frame=120", durationSeconds: 10))
        XCTAssertNil(FFmpegProgressParser.fraction(fromLine: "out_time_us=N/A", durationSeconds: 10))
    }

    func testTrackedTaskMovesThroughRunningToSucceeded() {
        let center = MaintenanceTaskCenter()
        center.track(path: "/tmp/a.mp4", channel: "alice", kind: .finalize)
        XCTAssertEqual(center.queuedEntries.map(\.id), ["/tmp/a.mp4"])
        XCTAssertEqual(center.pendingCount, 1)

        center.markStarted(path: "/tmp/a.mp4", attempt: 1)
        center.setStage(path: "/tmp/a.mp4", "Exporting (stream copy)")
        center.setProgress(path: "/tmp/a.mp4", fraction: 1.5)
        XCTAssertEqual(center.activeEntries.first?.progress, 1)
        XCTAssertEqual(center.activeEntries.first?.stage, "Exporting (stream copy)")
        XCTAssertEqual(center.pendingCount, 1)

        center.finish(path: "/tmp/a.mp4", outcome: .succeeded)
        XCTAssertTrue(center.activeEntries.isEmpty)
        XCTAssertTrue(center.hasFinishedEntries)
        XCTAssertFalse(center.canRetry(path: "/tmp/a.mp4"))
        XCTAssertEqual(center.pendingCount, 0)
    }

    func testFailedTaskCanBeRetriedAndClearedWhenFinished() {
        let center = MaintenanceTaskCenter()
        var retried = false
        center.track(path: "/tmp/b.mp4", channel: "bob", kind: .repair) { retried = true }
        center.markStarted(path: "/tmp/b.mp4", attempt: 1)
        center.finish(path: "/tmp/b.mp4", outcome: .failed("ffmpeg exited 1"))

        XCTAssertEqual(center.failedEntries.map(\.id), ["/tmp/b.mp4"])
        XCTAssertTrue(center.canRetry(path: "/tmp/b.mp4"))

        center.retry(path: "/tmp/b.mp4")
        XCTAssertTrue(retried)

        center.clearCompleted()
        XCTAssertFalse(center.hasFinishedEntries)
    }

    func testRetryingStateRecordsErrorAndAttempt() {
        let center = MaintenanceTaskCenter()
        center.track(path: "/tmp/c.mp4", channel: "carol", kind: .finalize)
        center.markStarted(path: "/tmp/c.mp4", attempt: 1)
        center.markRetrying(path: "/tmp/c.mp4", error: "transient", delaySeconds: 2)

        let entry = center.entries.first { $0.id == "/tmp/c.mp4" }
        XCTAssertEqual(entry?.state, .retrying)
        XCTAssertEqual(entry?.lastError, "transient")
        XCTAssertEqual(entry?.attempt, 1)

        center.markStarted(path: "/tmp/c.mp4", attempt: 2)
        XCTAssertNil(center.entries.first { $0.id == "/tmp/c.mp4" }?.lastError)
        XCTAssertEqual(center.entries.first { $0.id == "/tmp/c.mp4" }?.attempt, 2)
    }

    func testEditTasksOnSameFileAreTrackedSeparately() {
        let center = MaintenanceTaskCenter()
        center.track(id: "trim:1", fileName: "d.mp4", channel: "dan", kind: .trim)
        center.track(id: "split:1", fileName: "d.mp4", channel: "dan", kind: .split)

        XCTAssertEqual(center.entries.map(\.kind), [.trim, .split])
        XCTAssertEqual(center.entries.map(\.fileName), ["d.mp4", "d.mp4"])
    }
}
