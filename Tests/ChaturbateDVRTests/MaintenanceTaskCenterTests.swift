import XCTest
@testable import ChaturbateDVR

@MainActor
final class MaintenanceTaskCenterTests: XCTestCase {
    private final class Flag: @unchecked Sendable {
        var value = false
    }

    func testProgressParserReadsMicrosecondsAgainstDuration() {
        XCTAssertEqual(FFmpegProgressParser.fraction(fromLine: "out_time_us=5000000", durationSeconds: 10), 0.5)
        XCTAssertEqual(FFmpegProgressParser.outputTimeMicroseconds(fromLine: "out_time_us=5000000"), 5_000_000)
        XCTAssertNil(FFmpegProgressParser.fraction(fromLine: "frame=120", durationSeconds: 10))
        XCTAssertNil(FFmpegProgressParser.fraction(fromLine: "out_time_us=N/A", durationSeconds: 10))
    }

    func testTrackedTaskMovesThroughRunningToSucceeded() {
        let center = MaintenanceTaskCenter()
        center.track(path: "/tmp/a.mp4", channel: "alice", kind: .finalize)
        XCTAssertEqual(center.queuedEntries.map(\.id), ["/tmp/a.mp4"])
        XCTAssertEqual(center.pendingCount, 1)
        XCTAssertEqual(center.queuedEntries.first?.recordingPath, "/tmp/a.mp4")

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
        XCTAssertEqual(center.finishedEntries.first?.recordingPath, "/tmp/a.mp4")
    }

    func testFailedTaskCanBeRetriedAndClearedWhenFinished() {
        let center = MaintenanceTaskCenter()
        let retried = Flag()
        center.track(
            path: "/tmp/b.mp4",
            channel: "bob",
            kind: .repair,
            retry: { retried.value = true }
        )
        center.markStarted(path: "/tmp/b.mp4", attempt: 1)
        center.finish(path: "/tmp/b.mp4", outcome: .failed("ffmpeg exited 1"))

        XCTAssertEqual(center.failedEntries.map(\.id), ["/tmp/b.mp4"])
        XCTAssertTrue(center.canRetry(path: "/tmp/b.mp4"))

        center.retry(path: "/tmp/b.mp4")
        XCTAssertTrue(retried.value)

        center.clearCompleted()
        XCTAssertFalse(center.hasFinishedEntries)
    }

    func testActiveTaskCanBeCancelled() {
        let center = MaintenanceTaskCenter()
        let cancelled = Flag()
        center.track(
            path: "/tmp/cancel.mp4",
            channel: "sam",
            kind: .finalize,
            cancel: { cancelled.value = true }
        )
        center.markStarted(path: "/tmp/cancel.mp4", attempt: 1)

        XCTAssertTrue(center.canCancel(path: "/tmp/cancel.mp4"))
        center.cancel(path: "/tmp/cancel.mp4")
        XCTAssertTrue(cancelled.value)
        XCTAssertFalse(center.canCancel(path: "/tmp/cancel.mp4"))
        XCTAssertEqual(center.entries.first?.state, .cancelled)
        XCTAssertEqual(center.entries.first?.stage, "Cancelled")
    }

    func testCancelledTasksCanBeClearedIndividually() {
        let center = MaintenanceTaskCenter()
        center.track(path: "/tmp/cancelled.mp4", channel: "sam", kind: .optimize)
        center.markStarted(path: "/tmp/cancelled.mp4", attempt: 1)

        center.finish(
            path: "/tmp/cancelled.mp4",
            outcome: .cancelled("Cancelled by user")
        )

        XCTAssertEqual(center.cancelledEntries.map(\.id), ["/tmp/cancelled.mp4"])
        XCTAssertTrue(center.cancelledEntries.first?.lastError == nil)
        center.clear(path: "/tmp/cancelled.mp4")
        XCTAssertTrue(center.entries.isEmpty)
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
        XCTAssertEqual(center.entries.compactMap(\.recordingPath), [])
    }

    func testNewRemuxTaskReplacesFinishedTaskForSameRecording() {
        let center = MaintenanceTaskCenter()
        center.track(
            id: "/tmp/cbdvr_inprogress_lena.mp4",
            fileName: "lena.mp4",
            channel: "lena",
            kind: .finalize
        )
        center.markStarted(path: "/tmp/cbdvr_inprogress_lena.mp4", attempt: 1)
        center.finish(
            path: "/tmp/cbdvr_inprogress_lena.mp4",
            outcome: .cancelled("Interrupted by app restart")
        )

        center.track(
            id: "/tmp/lena.mp4",
            fileName: "lena.mp4",
            channel: "lena",
            kind: .repair
        )

        XCTAssertEqual(center.entries.count, 1)
        XCTAssertEqual(center.entries.first?.id, "/tmp/lena.mp4")
        XCTAssertEqual(center.entries.first?.kind, .repair)
        XCTAssertEqual(center.entries.first?.state, .queued)
    }

    func testTaskCanRecordOutputPathForNavigation() {
        let center = MaintenanceTaskCenter()
        center.track(
            id: "/tmp/cbdvr_inprogress_source.mp4",
            fileName: "source.mp4",
            channel: "dan",
            kind: .finalize,
            recordingPath: "/tmp/source.mp4"
        )

        XCTAssertEqual(center.entries.first?.id, "/tmp/cbdvr_inprogress_source.mp4")
        XCTAssertEqual(center.entries.first?.fileName, "source.mp4")
        XCTAssertEqual(center.entries.first?.recordingPath, "/tmp/source.mp4")
    }

    func testTaskHistoryRestoresInterruptedWorkAsRetryableFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageURL = directory.appendingPathComponent("tasks.json")

        let original = MaintenanceTaskCenter(storageURL: storageURL)
        original.track(path: "/tmp/restored.mp4", channel: "sam", kind: .repair)
        original.markStarted(path: "/tmp/restored.mp4", attempt: 2)
        original.setStage(path: "/tmp/restored.mp4", "Remuxing (ffmpeg)")
        original.setProgress(path: "/tmp/restored.mp4", fraction: 0.4)

        let restored = MaintenanceTaskCenter(storageURL: storageURL)
        let entry = try XCTUnwrap(restored.entries.first)

        XCTAssertEqual(entry.state, .failed)
        XCTAssertEqual(entry.stage, "Interrupted")
        XCTAssertEqual(entry.attempt, 2)
        XCTAssertNil(entry.progress)
        XCTAssertTrue(entry.logLines.last?.contains("restart") == true)
        XCTAssertTrue(restored.canRetry(path: entry.id))
        XCTAssertFalse(restored.canCancel(path: entry.id))
    }

    func testSharedTaskHistoryIsDisabledInTests() {
        XCTAssertNil(MaintenanceTaskCenter.defaultStorageURL())
    }

    func testTaskHistoryPersistsCompletedEntries() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageURL = directory.appendingPathComponent("tasks.json")

        let original = MaintenanceTaskCenter(storageURL: storageURL)
        original.track(path: "/tmp/completed.mp4", channel: "alex", kind: .finalize)
        original.markStarted(path: "/tmp/completed.mp4", attempt: 1)
        original.finish(path: "/tmp/completed.mp4", outcome: .succeeded)

        let restored = MaintenanceTaskCenter(storageURL: storageURL)

        XCTAssertEqual(restored.entries.count, 1)
        XCTAssertEqual(restored.entries.first?.state, .succeeded)
        XCTAssertEqual(restored.entries.first?.stage, "Done")
    }
}
