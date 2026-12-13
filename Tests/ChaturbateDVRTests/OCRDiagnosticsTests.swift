import XCTest
@testable import ChaturbateDVR

final class OCRDiagnosticsTests: XCTestCase {
    func testCompletionIsReportedAfterCallerTimeout() async throws {
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "late Vision completion")
        let id = UUID()
        let key = UUID()
        let work = try XCTUnwrap(OCRDiagnostics.start(key: key, requestID: id, channel: "fixture", source: "live", onFinish: { message, channel in
            XCTAssertEqual(channel, "fixture")
            XCTAssertTrue(message.contains("request=\(id.uuidString)"))
            XCTAssertTrue(message.contains("source=live"))
            XCTAssertTrue(message.contains("execution_ms="))
            finished.fulfill()
        }, operation: {
            release.wait()
            return (true, 42)
        }))
        do {
            _ = try await withAsyncDeadline(seconds: 0.05, cancelOperation: {}) { await work.value }
            XCTFail("Expected timeout")
        } catch is AsyncDeadlineExceeded {
            XCTAssertTrue(VisionWorkLimiter.ocrShared.snapshot(key: key).keyIsActive)
        }
        release.signal()
        let value = await work.value
        XCTAssertEqual(value, 42)
        await fulfillment(of: [finished], timeout: 2)
    }

    @MainActor
    func testAuditWorkerCorrelatesTimeoutsAndSelectsLatestSession() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let file = directory.appendingPathComponent("chaturbate-dvr-ocr-\(formatter.string(from: Date())).log")
        let log = """
        10:00:00.000 [OCR] [old] version=1 session=OLD started timeout_ms=3000
        10:01:00.000 [OCR] [fixture] version=1 session=NEW queued request=abc source=live urgent=true effective_interval_s=5
        10:01:00.450 [OCR] [fixture] version=1 session=NEW started request=abc source=live contention_ms=450 timeout_ms=5000
        10:01:00.700 [OCR] [fixture] version=1 session=NEW completed request=abc elapsed_ms=700 observations=3 max_confidence=0.82 accurate_fallback=true matched=false consecutive_matches=0 required_matches=2
        10:01:03.050 [OCR] [fixture] version=1 session=NEW timeout elapsed_ms=3050 configured_timeout_ms=3000
        10:01:03.051 [OCR] [fixture] version=1 session=NEW timeout-context request=abc source=live handler_delay_ms=50 configured_timeout_ms=3000 process_cpu_pct=120.0 resident_bytes=1000 automatic_slots=4 manual_slots=1
        10:01:05.000 [OCR] [fixture] version=1 session=NEW vision-finished request=abc source=live execution_ms=5000 succeeded=true
        10:02:00.000 [OCR] [fixture] version=1 session=NEW skipped reason=ocr-slot-busy
        10:03:00.000 [OCR] [fixture] version=1 session=NEW preflight-ocr started request=def
        10:03:03.050 [OCR] [fixture] version=1 session=NEW timeout-context request=def source=preflight handler_delay_ms=50 configured_timeout_ms=3000 process_cpu_pct=45.0 resident_bytes=2000 automatic_slots=4 manual_slots=1

        """
        try log.write(to: file, atomically: true, encoding: .utf8)
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ChaturbateDVR")
        var request = ToolsScanRequest(version: 1, jobs: [], tail: 300, interval: 15, keywords: [])
        request.audit = ToolsAuditOptions(logDirectory: directory.path, days: 1, allSessions: false)
        var report: String?
        try await ToolProcessRunner.run(request: request, executable: executable) { event in
            if event.kind == .audit { report = event.report }
            if event.kind == .fatal { XCTFail(event.message ?? "audit failed") }
        }
        let result = try XCTUnwrap(report)
        XCTAssertTrue(result.contains("session NEW"))
        XCTAssertFalse(result.contains("old |"))
        XCTAssertTrue(result.contains("skips: 1 (50.0%)"))
        XCTAssertTrue(result.contains("completion: 1/2"))
        XCTAssertTrue(result.contains("execution=5000ms"))
        XCTAssertTrue(result.contains("execution=not observed"))
        XCTAssertTrue(result.contains("source=preflight"))
        XCTAssertTrue(result.contains("cpu=120.0%"))
        XCTAssertTrue(result.contains("contention before a successful start: 450 ms"))
        XCTAssertTrue(result.contains("Confidence avg/p95"))
        XCTAssertTrue(result.contains("0/0/0/1"))
        XCTAssertTrue(result.contains("0.82/0.82"))
        XCTAssertTrue(result.contains("Accurate fallback"))

        request.audit = ToolsAuditOptions(logDirectory: directory.path, days: 1, allSessions: true)
        var allReport: String?
        try await ToolProcessRunner.run(request: request, executable: executable) { event in
            if event.kind == .audit { allReport = event.report }
        }
        XCTAssertTrue(try XCTUnwrap(allReport).contains("old |"))
    }

    func testAuditUsesRollingDayAcrossDateBoundary() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("chaturbate-dvr-ocr-2026-12-09.log")
        let log = """
        01:00:00.000 [OCR] [old] version=1 session=OLD started request=old source=live contention_ms=0 timeout_ms=3000
        03:00:00.000 [OCR] [recent] version=1 session=RECENT started request=recent source=live contention_ms=0 timeout_ms=3000

        """
        try log.write(to: file, atomically: true, encoding: .utf8)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let now = try XCTUnwrap(formatter.date(from: "2026-12-10 02:00:00.000"))
        let report = try OCRLogAudit.generate(
            options: ToolsAuditOptions(logDirectory: directory.path, days: 1, allSessions: true),
            now: now
        )

        XCTAssertTrue(report.contains("recent |"))
        XCTAssertFalse(report.contains("old |"))
    }
}
