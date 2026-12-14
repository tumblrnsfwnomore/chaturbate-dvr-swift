import Foundation
import XCTest
@testable import ChaturbateDVR

final class HTTPRequestBackoffTests: XCTestCase {
    func testOfflineGateRejectsHTTPWithoutOpeningNetworkRequest() async {
        HTTPClient.setOfflineMode(true)
        defer { HTTPClient.setOfflineMode(false) }

        let client = HTTPClient(config: AppConfig())
        do {
            _ = try await client.getData("https://127.0.0.1:1/not-reachable.m3u8")
            XCTFail("Expected Offline Mode to reject request")
        } catch ChaturbateError.offlineMode {
            // Expected.
        } catch {
            XCTFail("Expected offlineMode, got \(error)")
        }
    }

    func testOneRejectionStartsCooldownAndConcurrentRejectionsDoNotExtendIt() async {
        let backoff = HTTPRequestBackoff(baseDelay: 10, maximumDelay: 300)
        let start = Date()

        let firstDelay = await backoff.recordRejection(at: start)
        let concurrentDelay = await backoff.recordRejection(at: start.addingTimeInterval(1))
        XCTAssertEqual(firstDelay, 10)
        XCTAssertNil(concurrentDelay)

        let state = await backoff.state()
        XCTAssertEqual(state.blockedUntil, start.addingTimeInterval(10))
        XCTAssertEqual(state.consecutiveFailureRounds, 1)
    }

    func testFailedRecoveryProbeEscalatesCooldown() async {
        let backoff = HTTPRequestBackoff(baseDelay: 10, maximumDelay: 300)
        let start = Date()

        let firstDelay = await backoff.recordRejection(at: start)
        let secondDelay = await backoff.recordRejection(after: 1, at: start.addingTimeInterval(10))
        let thirdDelay = await backoff.recordRejection(after: 2, at: start.addingTimeInterval(30))
        XCTAssertEqual(firstDelay, 10)
        XCTAssertEqual(secondDelay, 20)
        XCTAssertEqual(thirdDelay, 40)

        let state = await backoff.state()
        XCTAssertEqual(state.blockedUntil, start.addingTimeInterval(70))
        XCTAssertEqual(state.consecutiveFailureRounds, 3)
    }

    func testSuccessfulMediaResponseResetsCooldown() async {
        let backoff = HTTPRequestBackoff(baseDelay: 10, maximumDelay: 300)
        let start = Date()

        let firstDelay = await backoff.recordRejection(at: start)
        await backoff.recordSuccessfulResponse(after: 1)
        let resetDelay = await backoff.recordRejection(at: start)
        XCTAssertEqual(firstDelay, 10)
        XCTAssertEqual(resetDelay, 10)

        let state = await backoff.state()
        XCTAssertEqual(state.blockedUntil, start.addingTimeInterval(10))
        XCTAssertEqual(state.consecutiveFailureRounds, 1)
    }

    func testReachablePerStreamRestrictionReleasesGlobalCircuit() async {
        let backoff = HTTPRequestBackoff(baseDelay: 10, maximumDelay: 300)
        _ = await backoff.recordRejection(at: Date())

        await backoff.recordSuccessfulResponse(after: 1)

        let state = await backoff.state()
        XCTAssertEqual(state.blockedUntil, .distantPast)
        XCTAssertEqual(state.consecutiveFailureRounds, 0)
        XCTAssertFalse(state.recoveryProbeInFlight)
    }

    func testResponseStartedBeforeRejectionCannotClearCooldown() async {
        let backoff = HTTPRequestBackoff(baseDelay: 10, maximumDelay: 300)
        let start = Date()

        _ = await backoff.recordRejection(at: start)
        await backoff.recordSuccessfulResponse(after: 0)

        let state = await backoff.state()
        XCTAssertEqual(state.blockedUntil, start.addingTimeInterval(10))
        XCTAssertEqual(state.consecutiveFailureRounds, 1)
    }

    func testSustainedFailuresReachThirtyMinuteCircuitOpenInterval() async {
        let backoff = HTTPRequestBackoff(baseDelay: 10, maximumDelay: 30 * 60)
        let start = Date()
        var now = start
        var round = 0
        var finalDelay: TimeInterval?

        while round < 10 {
            let delay = await backoff.recordRejection(after: round, at: now)
            XCTAssertNotNil(delay)
            finalDelay = delay
            now = await backoff.state().blockedUntil
            round += 1
        }

        let state = await backoff.state()
        XCTAssertEqual(state.consecutiveFailureRounds, 10)
        XCTAssertEqual(finalDelay, 30 * 60)
    }

    func testAutomaticOfflineEscalatesOnceAfterSixFailedRecoveryRounds() async {
        let backoff = HTTPRequestBackoff(baseDelay: 10, maximumDelay: 30 * 60)
        var now = Date()

        for round in 0..<6 {
            _ = await backoff.recordRejection(after: round, at: now)
            now = await backoff.state().blockedUntil
        }

        let first = await backoff.automaticOfflineFailureCount()
        let duplicate = await backoff.automaticOfflineFailureCount()
        XCTAssertEqual(first, 6)
        XCTAssertNil(duplicate)

        await backoff.recordSuccessfulResponse(after: 6)
        _ = await backoff.recordRejection(after: 0, at: now)
        let resetEscalation = await backoff.automaticOfflineFailureCount()
        XCTAssertNil(resetEscalation)
    }
}
