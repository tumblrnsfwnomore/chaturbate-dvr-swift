import Foundation

struct AsyncDeadlineExceeded: LocalizedError {
    let seconds: TimeInterval

    var errorDescription: String? {
        "Media duration load timed out after \(Int(seconds)) seconds"
    }
}

private final class AsyncDeadlineState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let cancelOperation: @Sendable () -> Void
    private var result: Result<Value, Error>?
    private var continuation: CheckedContinuation<Value, Error>?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    init(cancelOperation: @escaping @Sendable () -> Void) {
        self.cancelOperation = cancelOperation
    }

    func install(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return false
        } else {
            self.continuation = continuation
            lock.unlock()
            return true
        }
    }

    func install(work: Task<Void, Never>, timer: Task<Void, Never>) {
        lock.lock()
        if result != nil {
            lock.unlock()
            work.cancel()
            timer.cancel()
        } else {
            self.work = work
            self.timer = timer
            lock.unlock()
        }
    }

    func resolve(_ result: Result<Value, Error>, cancelOperation: Bool = false) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        let work = self.work
        let timer = self.timer
        self.work = nil
        self.timer = nil
        lock.unlock()

        work?.cancel()
        timer?.cancel()
        if cancelOperation {
            self.cancelOperation()
        }
        continuation?.resume(with: result)
    }
}

func withAsyncDeadline<Value: Sendable>(
    seconds: TimeInterval,
    cancelOperation: @escaping @Sendable () -> Void,
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let state = AsyncDeadlineState<Value>(cancelOperation: cancelOperation)
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            guard state.install(continuation) else { return }
            let work = Task.detached {
                guard !Task.isCancelled else { return }
                do {
                    state.resolve(.success(try await operation()))
                } catch {
                    state.resolve(.failure(error))
                }
            }
            let timer = Task.detached {
                do {
                    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    state.resolve(.failure(AsyncDeadlineExceeded(seconds: seconds)), cancelOperation: true)
                } catch {
                    return
                }
            }
            state.install(work: work, timer: timer)
        }
    } onCancel: {
        state.resolve(.failure(CancellationError()), cancelOperation: true)
    }
}
