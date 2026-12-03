import Foundation
import SQLite3
import XCTest
@testable import ChaturbateDVR

final class RecordingLedgerTests: XCTestCase {
    func testOptimizedSiblingUsesOptimizationEvents() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("source.mp4")
        let optimizedURL = directory.appendingPathComponent("source_optimized.mp4")
        try Data("source".utf8).write(to: sourceURL)
        try Data("optimized".utf8).write(to: optimizedURL)
        let ledger = RecordingLedger(appFolder: directory)
        await ledger.initialize()
        let startedID = await ledger.startRecording(
            channelUsername: "test",
            filePath: sourceURL.path,
            workingFilePath: nil,
            container: "mp4",
            startedAt: Date()
        )
        let recordingID = try XCTUnwrap(startedID)
        await ledger.finishRecording(
            recordingID: recordingID,
            endedAt: Date(),
            durationSeconds: 60,
            fileSizeBytes: 6,
            finalPath: sourceURL.path,
            wasRemuxed: false,
            status: "completed"
        )

        await ledger.registerManualTrimmedCopy(
            sourceFilePath: sourceURL.path,
            newFilePath: optimizedURL.path,
            channelUsername: "test",
            durationSeconds: 60,
            fileSizeBytes: 9,
            trimStartSeconds: 0,
            trimEndSeconds: 60,
            derivedEventType: "manual_optimize_created_copy",
            derivedEventMessage: "Optimized H.264 copy created at CRF 22",
            sourceEventType: "manual_optimize_created_sibling",
            sourceEventMessage: "Created optimized sibling file: \(optimizedURL.lastPathComponent)"
        )

        let source = await ledger.fetchRecordingDetail(filePath: sourceURL.path)
        let optimized = await ledger.fetchRecordingDetail(filePath: optimizedURL.path)
        XCTAssertTrue(source?.events.contains { $0.eventType == "manual_optimize_created_sibling" } == true)
        XCTAssertTrue(optimized?.events.contains { $0.eventType == "manual_optimize_created_copy" } == true)
        XCTAssertFalse(optimized?.events.contains { $0.eventType == "manual_trim_created_copy" } == true)
    }

    func testReplacingRecordingFilePreservesMetadataAndEvents() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let oldURL = directory.appendingPathComponent("legacy.ts")
        let newURL = directory.appendingPathComponent("legacy.mp4")
        try Data("old".utf8).write(to: oldURL)
        try Data("new recording".utf8).write(to: newURL)

        let ledger = RecordingLedger(appFolder: directory)
        await ledger.initialize()
        let startedID = await ledger.startRecording(
            channelUsername: "test",
            filePath: oldURL.path,
            workingFilePath: nil,
            container: "ts",
            startedAt: Date(timeIntervalSince1970: 1_000)
        )
        let recordingID = try XCTUnwrap(startedID)
        await ledger.appendEvent(
            recordingID: recordingID,
            level: "INFO",
            eventType: "original_event",
            message: "preserve me"
        )
        await ledger.finishRecording(
            recordingID: recordingID,
            endedAt: Date(timeIntervalSince1970: 1_060),
            durationSeconds: 60,
            fileSizeBytes: 3,
            finalPath: oldURL.path,
            wasRemuxed: false,
            status: "completed"
        )

        let replaced = await ledger.replaceRecordingFile(
            recordingID: recordingID,
            oldFilePath: oldURL.path,
            newFilePath: newURL.path,
            durationSeconds: 59.8,
            fileSizeBytes: 13
        )
        let detail = await ledger.fetchRecordingDetail(filePath: newURL.path)
        let oldDetail = await ledger.fetchRecordingDetail(filePath: oldURL.path)

        XCTAssertTrue(replaced)
        XCTAssertNil(oldDetail)
        XCTAssertEqual(detail?.id, recordingID)
        XCTAssertEqual(detail?.fileExtension, "mp4")
        XCTAssertEqual(detail?.fileSizeBytes, 13)
        XCTAssertEqual(detail?.durationSeconds, 59.8)
        XCTAssertTrue(detail?.events.contains { $0.eventType == "original_event" } == true)
        XCTAssertTrue(detail?.events.contains { $0.eventType == "recording_optimized_in_place" } == true)
    }

    func testAutomaticRepairFailureRemainsFailedUntilManualRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let path = directory.appendingPathComponent("damaged.mp4").path
        let ledger = RecordingLedger(appFolder: directory)
        await ledger.initialize()
        let startedID = await ledger.startRecording(
            channelUsername: "test",
            filePath: path,
            workingFilePath: nil,
            container: "mp4",
            startedAt: Date()
        )
        let recordingID = try XCTUnwrap(startedID)
        await ledger.finishRecording(
            recordingID: recordingID,
            endedAt: Date(),
            durationSeconds: 60,
            fileSizeBytes: 100,
            finalPath: path,
            wasRemuxed: false,
            status: "completed_with_remux_warning"
        )

        await ledger.markAutoRepairOutcome(filePath: path, failureReason: "ffmpeg failed")
        let failedDetail = await ledger.fetchRecordingDetail(filePath: path)
        XCTAssertEqual(failedDetail?.status, "completed_invalid")

        await ledger.requeueInvalidForRepair(filePath: path)
        let retriedDetail = await ledger.fetchRecordingDetail(filePath: path)
        XCTAssertEqual(retriedDetail?.status, "completed_with_remux_warning")
    }

    func testBackfillIgnoresTemporaryTrimFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let channelDirectory = directory.appendingPathComponent("alpha")
        try FileManager.default.createDirectory(at: channelDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let temporaryPath = channelDirectory
            .appendingPathComponent("alpha_2026-12-01_trim_\(UUID().uuidString).mp4")
        let completedPath = channelDirectory
            .appendingPathComponent("alpha_2026-12-01_trimmed_010000.mp4")
        try Data("temporary".utf8).write(to: temporaryPath)
        try Data("completed".utf8).write(to: completedPath)

        let ledger = RecordingLedger(appFolder: directory)
        await ledger.initialize()
        let summary = await ledger.backfillExistingRecordings(
            channelConfigs: [ChannelConfig(username: "alpha")],
            defaultOutputRoot: directory.path,
            repairedPaths: []
        )
        let entries = await ledger.fetchLibraryEntries(includeMissing: true)

        XCTAssertEqual(summary.inserted, 1)
        XCTAssertEqual(entries.map(\.path), [completedPath.path])
    }

    func testFetchLatestRecordingTimestampsByChannel() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let ledger = RecordingLedger(appFolder: directory)
        await ledger.initialize()
        let earlierStart = Date(timeIntervalSince1970: 1_000)
        let laterStart = Date(timeIntervalSince1970: 2_000)

        let olderID = await ledger.startRecording(
            channelUsername: "alpha",
            filePath: directory.appendingPathComponent("older.mp4").path,
            workingFilePath: nil,
            container: "mp4",
            startedAt: earlierStart
        )
        await ledger.finishRecording(
            recordingID: try XCTUnwrap(olderID),
            endedAt: earlierStart.addingTimeInterval(60),
            durationSeconds: 60,
            fileSizeBytes: 100,
            finalPath: directory.appendingPathComponent("older.mp4").path,
            wasRemuxed: false,
            status: "complete"
        )

        let newerID = await ledger.startRecording(
            channelUsername: "alpha",
            filePath: directory.appendingPathComponent("newer.mp4").path,
            workingFilePath: nil,
            container: "mp4",
            startedAt: laterStart
        )
        await ledger.finishRecording(
            recordingID: try XCTUnwrap(newerID),
            endedAt: laterStart.addingTimeInterval(60),
            durationSeconds: 60,
            fileSizeBytes: 100,
            finalPath: directory.appendingPathComponent("newer.mp4").path,
            wasRemuxed: false,
            status: "complete"
        )

        let timestamps = await ledger.fetchLatestRecordingTimestampsByChannel()

        XCTAssertEqual(timestamps["alpha"], Int64(laterStart.timeIntervalSince1970))
    }

    func testDiscardedRecordingStaysHiddenAfterReconciliation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let ledger = RecordingLedger(appFolder: directory)
        await ledger.initialize()
        let activePath = directory.appendingPathComponent("active.mp4").path
        let activeID = await ledger.startRecording(
            channelUsername: "test", filePath: activePath, workingFilePath: nil,
            container: "mp4", startedAt: Date()
        )
        XCTAssertNotNil(activeID)
        let path = directory.appendingPathComponent("discarded.mp4").path
        let startedID = await ledger.startRecording(
            channelUsername: "test",
            filePath: path,
            workingFilePath: nil,
            container: "mp4",
            startedAt: Date()
        )
        let recordingID = try XCTUnwrap(startedID)
        await ledger.finishRecording(
            recordingID: recordingID, endedAt: Date(), durationSeconds: 1,
            fileSizeBytes: 0, finalPath: path, wasRemuxed: false, status: "discarded"
        )

        let before = await ledger.fetchLibraryEntries(includeMissing: true)
        let channelEntries = await ledger.fetchChannelRecordingEntries(username: "test", includeMissing: true)
        let splitMembership = await ledger.fetchSplitGroupMembership()
        let summary = await ledger.reconcileFilesystem(rootPath: directory.path)
        let detail = await ledger.fetchRecordingDetail(filePath: path)
        let after = await ledger.fetchLibraryEntries(includeMissing: true)

        XCTAssertEqual(before.map(\.path), [activePath])
        XCTAssertEqual(channelEntries.map(\.path), [activePath])
        XCTAssertEqual(splitMembership.map(\.path), [activePath])
        XCTAssertEqual(summary.checked, 0)
        XCTAssertEqual(detail?.status, "discarded")
        XCTAssertEqual(after.map(\.path), [activePath])
    }

    func testMigrationRepairsOnlyMissingRecordingsWithDiscardEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let ledger = RecordingLedger(appFolder: directory)
        await ledger.initialize()
        let discardedPath = directory.appendingPathComponent("discarded.mp4").path
        let missingPath = directory.appendingPathComponent("missing.mp4").path

        for path in [discardedPath, missingPath] {
            let startedID = await ledger.startRecording(
                channelUsername: "test", filePath: path, workingFilePath: nil,
                container: "mp4", startedAt: Date()
            )
            let id = try XCTUnwrap(startedID)
            await ledger.finishRecording(
                recordingID: id, endedAt: Date(), durationSeconds: 1,
                fileSizeBytes: 0, finalPath: path, wasRemuxed: false, status: "missing"
            )
            if path == discardedPath {
                await ledger.appendEvent(
                    recordingID: id, level: "INFO", eventType: "channel_log",
                    message: "Discarding empty recording file (ffmpeg wrote no media)"
                )
            }
        }

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("recordings.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version = 3", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let reopened = RecordingLedger(appFolder: directory)
        await reopened.initialize()
        let entries = await reopened.fetchLibraryEntries(includeMissing: true)
        let discarded = await reopened.fetchRecordingDetail(filePath: discardedPath)
        let missing = await reopened.fetchRecordingDetail(filePath: missingPath)

        XCTAssertEqual(entries.map(\.path), [missingPath])
        XCTAssertEqual(discarded?.status, "discarded")
        XCTAssertEqual(missing?.status, "missing")
        _ = await reopened.reconcileFilesystem(rootPath: directory.path)
        let after = await reopened.fetchRecordingDetail(filePath: discardedPath)
        XCTAssertEqual(after?.status, "discarded")
    }
}
