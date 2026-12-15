import Foundation
import XCTest
@testable import ChaturbateDVR

final class RetentionAnalysisTests: XCTestCase {
    func testRetentionAndFavoriteDefaultsAreBackwardCompatible() throws {
        let appConfig = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        XCTAssertFalse(appConfig.retentionEnabled)
        XCTAssertTrue(appConfig.retentionUseMaximumAge)
        XCTAssertEqual(appConfig.retentionMaximumAgeDays, 90)
        XCTAssertNil(appConfig.retentionMaximumBytesPerChannel)
        XCTAssertNil(appConfig.retentionMaximumDurationSecondsPerChannel)

        let channelJSON = """
        {
          "username": "legacy",
          "framerate": 30,
          "resolution": 1080,
          "pattern": "test",
          "maxDuration": 0,
          "maxFilesize": 0,
          "createdAt": 1
        }
        """
        let channel = try JSONDecoder().decode(ChannelConfig.self, from: Data(channelJSON.utf8))
        XCTAssertFalse(channel.isFavorite)

        var disabledAge = AppConfig()
        disabledAge.retentionUseMaximumAge = false
        let roundTrip = try JSONDecoder().decode(
            AppConfig.self,
            from: JSONEncoder().encode(disabledAge)
        )
        XCTAssertFalse(roundTrip.retentionUseMaximumAge)
    }

    func testReadOnlyAnalysisDoesNotCreateMissingLedger() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await RetentionAnalysis.analyze(options: RetentionAnalysisOptions(
            appFolder: folder.path,
            maximumAgeDays: 90,
            maximumBytesPerChannel: nil,
            maximumDurationSecondsPerChannel: nil,
            protectedChannels: []
        ))

        XCTAssertEqual(result.recordingCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("recordings.sqlite").path))
    }

    @MainActor
    func testRetentionAnalysisRunsInToolsWorker() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ledger = RecordingLedger(appFolder: folder)
        await ledger.initialize()
        let now = Date().addingTimeInterval(-120 * 86_400)
        let optionalRecordingID = await ledger.startRecording(
            channelUsername: "fixture",
            filePath: folder.appendingPathComponent("old.mp4").path,
            workingFilePath: nil,
            container: "mp4",
            startedAt: now
        )
        let recordingID = try XCTUnwrap(optionalRecordingID)
        try Data("fixture".utf8).write(to: folder.appendingPathComponent("old.mp4"))
        await ledger.finishRecording(
            recordingID: recordingID,
            endedAt: now.addingTimeInterval(60),
            durationSeconds: 60,
            fileSizeBytes: 7,
            finalPath: folder.appendingPathComponent("old.mp4").path,
            wasRemuxed: false,
            status: "completed"
        )

        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("ChaturbateDVR")
        var request = ToolsScanRequest(
            version: 1,
            jobs: [],
            tail: 300,
            interval: 15,
            keywords: []
        )
        request.retention = RetentionAnalysisOptions(
            appFolder: folder.path,
            maximumAgeDays: 90,
            maximumBytesPerChannel: nil,
            maximumDurationSecondsPerChannel: nil,
            protectedChannels: []
        )
        var result: RetentionAnalysisResult?
        try await ToolProcessRunner.run(request: request, executable: executable) { event in
            if event.kind == .retention {
                result = event.retentionResult
            }
            if event.kind == .fatal {
                XCTFail(event.message ?? "retention worker failed")
            }
        }

        XCTAssertEqual(try XCTUnwrap(result).candidateCount, 1)
        XCTAssertEqual(result?.channels.first?.name, "fixture")
    }

    func testCombinedPolicyDeletesOldestUntilAllCapsAreSatisfied() {
        let now = Date(timeIntervalSince1970: 200 * 86_400)
        let entries = [
            entry("alpha", "a-old.mp4", daysAgo: 120, bytes: 10, duration: 10, now: now),
            entry("alpha", "a-mid.mp4", daysAgo: 30, bytes: 60, duration: 60, now: now),
            entry("alpha", "a-new.mp4", daysAgo: 1, bytes: 50, duration: 50, now: now),
            entry("beta", "b-old.mp4", daysAgo: 10, bytes: 20, duration: 20, now: now),
        ]
        let options = RetentionAnalysisOptions(
            appFolder: "/unused",
            maximumAgeDays: 90,
            maximumBytesPerChannel: 55,
            maximumDurationSecondsPerChannel: 55,
            protectedChannels: []
        )

        let result = RetentionAnalysis.analyze(entries: entries, options: options, now: now)

        XCTAssertEqual(result.candidateCount, 2)
        XCTAssertEqual(Set(result.candidates.map { $0.path }), [
            "a-old.mp4", "a-mid.mp4"
        ])
        let alpha = try! XCTUnwrap(result.channels.first { $0.name == "alpha" })
        XCTAssertEqual(alpha.retainedBytes, 50)
        XCTAssertEqual(alpha.retainedDurationSeconds, 50)
        XCTAssertEqual(
            result.candidates.first { $0.path == "a-old.mp4" }?.reasons.first,
            "older than 90 days"
        )
        XCTAssertTrue(
            result.candidates.first { $0.path == "a-mid.mp4" }?
                .reasons.contains("per-channel storage cap") == true
        )
        XCTAssertTrue(result.report.contains("Dry run only"))
    }

    func testActiveMissingAndDiscardedRecordingsAreExcluded() {
        let now = Date(timeIntervalSince1970: 10_000)
        let existing = entry("alpha", "existing.mp4", daysAgo: 100, bytes: 10, duration: 10, now: now)
        let missing = with(existing, path: "missing.mp4", fileExists: false)
        let active = with(existing, path: "active.mp4", status: "active")
        let discarded = with(existing, path: "discarded.mp4", status: "discarded")
        let result = RetentionAnalysis.analyze(
            entries: [existing, missing, active, discarded],
            options: RetentionAnalysisOptions(
                appFolder: "/unused",
                maximumAgeDays: 30,
                maximumBytesPerChannel: nil,
                maximumDurationSecondsPerChannel: nil,
                protectedChannels: []
            ),
            now: now
        )

        XCTAssertEqual(result.recordingCount, 1)
        XCTAssertEqual(result.candidateCount, 1)
        XCTAssertEqual(result.candidates.first?.path, "existing.mp4")
    }

    func testFavoriteRecordingsAndChannelsAreProtected() {
        let now = Date(timeIntervalSince1970: 200 * 86_400)
        let fileFavorite = with(
            entry("alpha", "favorite.mp4", daysAgo: 100, bytes: 10, duration: 10, now: now),
            isFavorite: true
        )
        let protectedChannel = entry(
            "beta",
            "channel-protected.mp4",
            daysAgo: 100,
            bytes: 10,
            duration: 10,
            now: now
        )
        let removable = entry(
            "gamma",
            "removable.mp4",
            daysAgo: 100,
            bytes: 10,
            duration: 10,
            now: now
        )
        let result = RetentionAnalysis.analyze(
            entries: [fileFavorite, protectedChannel, removable],
            options: RetentionAnalysisOptions(
                appFolder: "/unused",
                maximumAgeDays: 30,
                maximumBytesPerChannel: nil,
                maximumDurationSecondsPerChannel: nil,
                protectedChannels: ["beta"]
            ),
            now: now
        )

        XCTAssertEqual(result.candidates.map(\.path), ["removable.mp4"])
    }

    func testRecordingFavoritePersistsInLedger() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("favorite.mp4").path
        try Data("media".utf8).write(to: URL(fileURLWithPath: path))
        let ledger = RecordingLedger(appFolder: folder)
        await ledger.initialize()
        let started = await ledger.startRecording(
            channelUsername: "fixture",
            filePath: path,
            workingFilePath: nil,
            container: "mp4",
            startedAt: Date()
        )
        let id = try XCTUnwrap(started)
        await ledger.finishRecording(
            recordingID: id,
            endedAt: Date(),
            durationSeconds: 60,
            fileSizeBytes: 5,
            finalPath: path,
            wasRemuxed: false,
            status: "completed"
        )

        let didFavorite = await ledger.setRecordingFavorite(filePath: path, isFavorite: true)
        XCTAssertTrue(didFavorite)
        let detail = await ledger.fetchRecordingDetail(filePath: path)
        let entries = await ledger.fetchLibraryEntries()
        XCTAssertTrue(try XCTUnwrap(detail).isFavorite)
        XCTAssertTrue(try XCTUnwrap(entries.first).isFavorite)
    }

    private func entry(
        _ channel: String,
        _ path: String,
        daysAgo: Int,
        bytes: Int64,
        duration: Double,
        now: Date
    ) -> RecordingLedgerEntry {
        let date = now.addingTimeInterval(-Double(daysAgo) * 86_400)
        return RecordingLedgerEntry(
            path: path,
            workingFilePath: nil,
            channelUsername: channel,
            fileExtension: "mp4",
            fileSizeBytes: bytes,
            durationSeconds: duration,
            mediaDurationSeconds: duration,
            mediaDurationCheckedAt: date,
            startedAt: date,
            endedAt: date.addingTimeInterval(duration),
            modifiedAt: date,
            fileExists: true,
            status: "completed",
            isFavorite: false
        )
    }

    private func with(
        _ entry: RecordingLedgerEntry,
        path: String? = nil,
        fileExists: Bool? = nil,
        status: String? = nil,
        isFavorite: Bool? = nil
    ) -> RecordingLedgerEntry {
        RecordingLedgerEntry(
            path: path ?? entry.path,
            workingFilePath: entry.workingFilePath,
            channelUsername: entry.channelUsername,
            fileExtension: entry.fileExtension,
            fileSizeBytes: entry.fileSizeBytes,
            durationSeconds: entry.durationSeconds,
            mediaDurationSeconds: entry.mediaDurationSeconds,
            mediaDurationCheckedAt: entry.mediaDurationCheckedAt,
            startedAt: entry.startedAt,
            endedAt: entry.endedAt,
            modifiedAt: entry.modifiedAt,
            fileExists: fileExists ?? entry.fileExists,
            status: status ?? entry.status,
            isFavorite: isFavorite ?? entry.isFavorite
        )
    }
}
