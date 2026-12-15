import Foundation
import XCTest
@testable import ChaturbateDVR

final class ErrorReportTests: XCTestCase {
    func testLatestSessionReportCorrelatesEventsWithoutCopyingSensitiveLogContent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("chaturbate-dvr-2026-12-14.log")
        let log = """
        10:00:00.000 [INFO] [app] launched v1.0 · old-20261214-1000
        10:00:01.000 [WARN] [oldchannel] [live-player] player item failed domain=NSURLErrorDomain code=-1008
        15:00:00.000 [INFO] [app] launched v1.0 · new-20261214-1500
        15:01:00.000 [INFO] [fixture] Attempting to refresh thumbnail from live stream
        15:01:01.000 [INFO] [fixture] Live thumbnail: ✓ updated from recording/stream
        15:01:02.000 [INFO] [fixture] [stream-diagnostic] event=player_start source=12345678-1234-1234-1234-123456789ABC
        15:01:03.000 [WARN] [http] media 403 transport=media-helper-HTTP/3.0 path=edge.live.mmcdn.com/v1/origin.fixture.001/stream.m3u8?token=secret123
        15:01:03.001 [WARN] [http] status=403 path=edge.live.mmcdn.com/v1/origin.fixture.001/stream.m3u8?token=secret123 body="w3: session_duplicated"
        15:01:03.002 [WARN] [fixture] [hls-relay] upstream request failed consumer=player domain=unsafe-secret code=12
        15:01:03.003 [WARN] [fixture] [live-player] player item failed domain=NSURLErrorDomain code=-1008
        15:01:04.000 [WARN] [http] global backoff started status=429 delay_s=10 path=chaturbate.com/fixture
        15:01:05.000 [WARN] [fixture] [stream] HTML fallback failed; keeping XHR classification
        15:01:05.500 [WARN] [fixture] [stream] HTML fallback request failed; keeping XHR classification
        15:01:06.000 [WARN] [manager] arbitrary secret=secret123 path=/Users/private/recording.mp4
        15:01:07.000 [INFO] [fixture] [live-player] recovery URL available
        15:01:08.000 [INFO] [fixture] [live-player] ready

        """
        try log.write(to: file, atomically: true, encoding: .utf8)
        let now = try date("2026-12-14 16:00:00.000")
        let latest = try ErrorReport.analyze(
            options: ErrorReportOptions(logDirectory: directory.path, days: 1, allSessions: false), now: now
        )
        XCTAssertEqual(latest.errorCount, 6)
        XCTAssertTrue(latest.text.contains("App launched: v1.0 · new-20261214-1500"))
        XCTAssertFalse(latest.text.contains("oldchannel"))
        XCTAssertTrue(latest.text.contains("[fixture] HTTP 403 (session_duplicated)"))
        XCTAssertTrue(latest.text.contains("[fixture] Media HTTP 403 transport: HTTP/3"))
        XCTAssertTrue(latest.text.contains("HLS relay player upstream request failed"))
        XCTAssertTrue(latest.text.contains("Player failed code=-1008"))
        XCTAssertTrue(latest.text.contains("Player recovery received a URL"))
        XCTAssertTrue(latest.text.contains("Player ready"))
        XCTAssertTrue(latest.text.contains("source=12345678-1234-1234-1234-123456789ABC"))
        XCTAssertTrue(latest.text.contains("HTTP 429; global backoff delay=10s"))
        XCTAssertEqual(latest.incidents.first?.cause, "session_duplicated")
        XCTAssertTrue(latest.agentHandoff.contains("## Grouped incidents"))
        XCTAssertTrue(latest.agentHandoff.contains("## Requested answer"))
        XCTAssertTrue(latest.agentHandoff.contains("Suspected layer: Concurrent stream consumers"))
        XCTAssertFalse(latest.text.contains("HTML fallback failed"))
        XCTAssertTrue(latest.text.contains("HTML fallback request failed; initial classification retained"))
        XCTAssertEqual(latest.categories.first(where: { $0.name == "Status fallback" })?.count, 1)
        XCTAssertFalse(latest.text.contains("secret123"))
        XCTAssertFalse(latest.text.contains("unsafe-secret"))
        XCTAssertFalse(latest.text.contains("edge.live.mmcdn.com"))
        XCTAssertFalse(latest.text.contains("/Users/private"))
        XCTAssertEqual(latest.categories.first(where: { $0.name == "HTTP 403" })?.count, 1)
        XCTAssertEqual(latest.channels.first(where: { $0.name == "fixture" })?.count, 5)
        XCTAssertEqual(latest.errors.count, latest.errorCount)
        XCTAssertEqual(latest.errors.first?.description, "Other warning (manager); details omitted")
        XCTAssertEqual(latest.timeline.first?.description, "Player ready")
        let encoded = String(decoding: try JSONEncoder().encode(latest), as: UTF8.self)
        XCTAssertFalse(encoded.contains("secret123"))
        XCTAssertFalse(encoded.contains("unsafe-secret"))
        XCTAssertFalse(encoded.contains("edge.live.mmcdn.com"))

        let all = try ErrorReport.analyze(
            options: ErrorReportOptions(logDirectory: directory.path, days: 1, allSessions: true), now: now
        )
        XCTAssertTrue(all.text.contains("oldchannel"))
        XCTAssertEqual(all.errorCount, 7)
    }

    func testAgentHandoffGroupsRepeatedStreamMissedAndRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try """
        15:00:00.000 [INFO] [app] launched v1.0 · fixture-20261214-1500
        15:01:00.000 [WARN] [http] status=404 path=edge.test/v1/origin.fixture.stream/chunklist.m3u8 body="w3: stream_missed"
        15:01:00.050 [WARN] [http] status=404 path=edge.test/v1/origin.fixture.stream/chunklist.m3u8 body="w3: stream_missed"
        15:01:00.060 [WARN] [fixture] [hls-relay] upstream returned HTTP 404 consumer=recording
        15:01:01.000 [INFO] [fixture] Single-pass ffmpeg exited with status 0
        15:01:02.000 [INFO] [fixture] Single-pass ffmpeg started; preview output sampling every 5s

        """.write(to: directory.appendingPathComponent("chaturbate-dvr-2026-12-14.log"), atomically: true, encoding: .utf8)
        let report = try ErrorReport.analyze(
            options: ErrorReportOptions(logDirectory: directory.path, days: 1, allSessions: true),
            now: date("2026-12-14 16:00:00.000")
        )
        let incident = try XCTUnwrap(report.incidents.first)
        XCTAssertEqual(incident.cause, "stream_missed")
        XCTAssertEqual(incident.channel, "fixture")
        XCTAssertTrue(incident.evidence.contains(where: { $0.contains("2 responses in 50ms") }))
        XCTAssertTrue(incident.evidence.contains("Recording process exited status=0"))
        XCTAssertTrue(incident.outcome.contains("Recording restarted 2s later"))
        XCTAssertTrue(report.agentHandoff.contains("Inspect next: Verify 404 w3: stream_missed"))
        XCTAssertFalse(report.agentHandoff.contains("edge.test"))
    }

    func testRollingCutoffAndTruncatedCoverageAreExplicit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("chaturbate-dvr-2026-12-13.log")
        let log = """
        01:00:00.000 [WARN] [old] [live-player] playback stalled
        03:00:00.000 [INFO] [app] launched v1.0 · new-20261213-0300
        03:00:01.000 [WARN] [recent] [live-player] playback stalled

        """
        try log.write(to: file, atomically: true, encoding: .utf8)
        let now = try date("2026-12-14 02:00:00.000")
        let options = ErrorReportOptions(logDirectory: directory.path, days: 1, allSessions: true)
        let report = try ErrorReport.analyze(options: options, now: now)
        XCTAssertFalse(report.text.contains("[old]"))
        XCTAssertTrue(report.text.contains("[recent]"))
        let truncated = try ErrorReport.analyze(options: options, now: now, byteLimit: 80)
        XCTAssertTrue(truncated.text.contains("Coverage limited"))
        XCTAssertTrue(truncated.coverageNotes.contains { $0.contains("Coverage limited") })
        XCTAssertTrue(truncated.text.contains("[recent]"))
    }

    func testPlayerSourceRefreshFailureIsIncludedWithoutRawDetails() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try """
        15:00:00.000 [WARN] [fixture] [live-player] source refresh failed domain=unsafe-secret code=-1; cached URL not reused

        """.write(to: directory.appendingPathComponent("chaturbate-dvr-2026-12-14.log"), atomically: true, encoding: .utf8)
        let report = try ErrorReport.analyze(
            options: ErrorReportOptions(logDirectory: directory.path, days: 1, allSessions: true),
            now: date("2026-12-14 16:00:00.000")
        )
        XCTAssertEqual(report.errorCount, 1)
        XCTAssertEqual(report.categories.first?.name, "Player")
        XCTAssertTrue(report.text.contains("Player source refresh failed; cached URL not reused"))
        XCTAssertFalse(report.text.contains("unsafe-secret"))
    }

    func testLatestSessionCanSpanMultipleLogFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try """
        22:00:00.000 [INFO] [app] launched v1.0 · old-20261213-2200
        22:01:00.000 [WARN] [old] [live-player] playback stalled
        23:00:00.000 [INFO] [app] launched v1.0 · new-20261213-2300
        23:01:00.000 [INFO] [fixture] [live-player] started

        """.write(to: directory.appendingPathComponent("chaturbate-dvr-2026-12-13.log"), atomically: true, encoding: .utf8)
        try """
        00:01:00.000 [WARN] [fixture] [live-player] playback stalled
        00:02:00.000 [INFO] [fixture] Single-pass ffmpeg exited with status 1

        """.write(to: directory.appendingPathComponent("chaturbate-dvr-2026-12-14.log"), atomically: true, encoding: .utf8)
        let report = try ErrorReport.analyze(
            options: ErrorReportOptions(logDirectory: directory.path, days: 1, allSessions: false),
            now: date("2026-12-14 02:00:00.000")
        )
        XCTAssertFalse(report.text.contains("[old]"))
        XCTAssertTrue(report.text.contains("new-20261213-2300"))
        XCTAssertTrue(report.text.contains("Player started"))
        XCTAssertTrue(report.text.contains("Player stalled"))
        XCTAssertTrue(report.text.contains("Recording process exited status=1"))
        XCTAssertEqual(report.errorCount, 2)
    }

    @MainActor
    func testErrorReportRunsInToolsWorker() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let file = directory.appendingPathComponent("chaturbate-dvr-\(formatter.string(from: Date())).log")
        formatter.dateFormat = "HH:mm:ss.SSS"
        let timestamp = formatter.string(from: Date().addingTimeInterval(-2))
        let log = String(repeating: "\(timestamp) [WARN] [fixture] [live-player] playback stalled\n", count: 305)
        try log.write(to: file, atomically: true, encoding: .utf8)
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ChaturbateDVR")
        var request = ToolsScanRequest(version: 1, jobs: [], tail: 300, interval: 15, keywords: [])
        request.errorReport = ErrorReportOptions(logDirectory: directory.path, days: 1, allSessions: true)
        var result: ErrorReportResult?
        try await ToolProcessRunner.run(request: request, executable: executable) { event in
            if event.kind == .errorReport { result = event.errorReportResult }
            if event.kind == .fatal { XCTFail(event.message ?? "report failed") }
        }
        XCTAssertEqual(result?.errorCount, 305)
        XCTAssertEqual(result?.errors.count, 100)
        XCTAssertEqual(result?.timeline.count, 300)
        XCTAssertEqual(Set(result?.timeline.map(\.id) ?? []).count, 300)
        XCTAssertEqual(result?.categories.first?.count, 305)
        XCTAssertTrue(try XCTUnwrap(result?.text).contains("[fixture] Player stalled"))
    }

    private func date(_ string: String) throws -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return try XCTUnwrap(formatter.date(from: string))
    }
}
