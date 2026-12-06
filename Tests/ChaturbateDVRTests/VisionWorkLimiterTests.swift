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
}
