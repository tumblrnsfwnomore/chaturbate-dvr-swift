import Foundation
import XCTest
@testable import ChaturbateDVR

private actor SuspendedOperation {
    private var continuation: CheckedContinuation<Void, Never>?

    func wait(started: XCTestExpectation) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started.fulfill()
        }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

final class AsyncDeadlineTests: XCTestCase {
    func testTimeoutReturnsWithoutWaitingForUncooperativeWork() async {
        let operation = SuspendedOperation()
        let started = expectation(description: "operation started")
        let cancelled = expectation(description: "underlying operation cancelled")
        let task = Task {
            try await withAsyncDeadline(seconds: 0.1, cancelOperation: { cancelled.fulfill() }) {
                await operation.wait(started: started)
                return 42
            }
        }

        await fulfillment(of: [started], timeout: 2)
        do {
            _ = try await task.value
            XCTFail("Expected timeout")
        } catch {
            XCTAssertTrue(error is AsyncDeadlineExceeded)
        }
        await fulfillment(of: [cancelled], timeout: 2)
        await operation.release()
    }

    func testCancellationReturnsWithoutWaitingForUncooperativeWork() async {
        let operation = SuspendedOperation()
        let started = expectation(description: "operation started")
        let cancelled = expectation(description: "underlying operation cancelled")
        let task = Task {
            try await withAsyncDeadline(seconds: 60, cancelOperation: { cancelled.fulfill() }) {
                await operation.wait(started: started)
                return 42
            }
        }

        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        await fulfillment(of: [cancelled], timeout: 2)
        await operation.release()
    }

    func testSuccessfulOperationReturnsValue() async throws {
        let result = try await withAsyncDeadline(seconds: 1, cancelOperation: {
            XCTFail("Successful operation should not be cancelled")
        }) {
            42
        }
        XCTAssertEqual(result, 42)
    }

    func testAlreadyCancelledTaskDoesNotStartOperation() async {
        let gate = SuspendedOperation()
        let started = expectation(description: "task started")
        let cancelled = expectation(description: "cancellation handled")
        let task = Task {
            await gate.wait(started: started)
            return try await withAsyncDeadline(seconds: 60, cancelOperation: { cancelled.fulfill() }) {
                XCTFail("Cancelled task started metadata work")
                return 42
            }
        }

        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        await fulfillment(of: [cancelled], timeout: 2)
    }
}
