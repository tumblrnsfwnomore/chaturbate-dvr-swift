import Foundation
import XCTest
@testable import ChaturbateDVR

final class VisionWorkLimiterTests: XCTestCase {
    func testWorkRemainsBoundedUntilUnderlyingOperationFinishes() async throws {
        let limiter = VisionWorkLimiter(limit: 2)
        let firstKey = UUID()
        let secondKey = UUID()
        let thirdKey = UUID()
        let releaseFirst = DispatchSemaphore(value: 0)
        let releaseSecond = DispatchSemaphore(value: 0)

        let first = try XCTUnwrap(limiter.start(key: firstKey) {
            releaseFirst.wait()
            return 1
        })
        XCTAssertNil(limiter.start(key: firstKey) { 3 })
        let second = try XCTUnwrap(limiter.start(key: secondKey) {
            releaseSecond.wait()
            return 2
        })
        defer {
            releaseFirst.signal()
            releaseSecond.signal()
        }

        XCTAssertNil(limiter.start(key: firstKey) { 3 })
        XCTAssertNil(limiter.start(key: thirdKey) { 3 })
        first.cancel()
        XCTAssertNil(limiter.start(key: thirdKey) { 3 })

        releaseFirst.signal()
        _ = await first.value
        let third = try XCTUnwrap(limiter.start(key: thirdKey) { 3 })
        let result = await third.value
        XCTAssertEqual(result, 3)
        releaseSecond.signal()
        _ = await second.value
    }

    func testTimeoutCancelsQueuedWorkWithoutStartingIt() async throws {
        let limiter = VisionWorkLimiter(limit: 1)
        let activeRelease = DispatchSemaphore(value: 0)
        let queuedStarted = expectation(description: "queued work started")
        queuedStarted.isInverted = true
        defer { activeRelease.signal() }

        let active = try XCTUnwrap(limiter.start(key: UUID()) {
            activeRelease.wait()
            return 1
        })
        let queuedKey = UUID()
        do {
            _ = try await withAsyncDeadline(seconds: 0.05, cancelOperation: {}) {
                guard let work = await limiter.enqueue(key: queuedKey, operation: {
                    queuedStarted.fulfill()
                    return 2
                }) else {
                    return 0
                }
                return await work.value
            }
            XCTFail("Expected queued work to time out")
        } catch is AsyncDeadlineExceeded {
        }

        activeRelease.signal()
        _ = await active.value
        await fulfillment(of: [queuedStarted], timeout: 0.1)
        XCTAssertFalse(limiter.snapshot(key: queuedKey).keyIsActive)
        XCTAssertEqual(limiter.snapshot(key: queuedKey).active, 0)
    }
}
