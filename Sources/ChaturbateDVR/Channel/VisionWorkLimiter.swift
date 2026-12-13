import Foundation

final class VisionWorkLimiter: @unchecked Sendable {
    static let shared = VisionWorkLimiter(limit: max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2)))
    static let ocrShared = VisionWorkLimiter(limit: 1)
    static let scanShared = VisionWorkLimiter(limit: 1)

    private let lock = NSLock()
    private let limit: Int
    private var activeKeys: Set<UUID> = []
    private var waiters: [(key: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) {
        precondition(limit > 0)
        self.limit = limit
    }

    func start<T: Sendable>(
        key: UUID,
        operation: @escaping @Sendable () -> T
    ) -> Task<T, Never>? {
        lock.lock()
        guard activeKeys.count < limit, activeKeys.insert(key).inserted else {
            lock.unlock()
            return nil
        }
        lock.unlock()

        return Task.detached(priority: .utility) { [self] in
            // A timed-out caller cannot release the slot while Vision is still running.
            defer { finish(key: key) }
            return operation()
        }
    }

    func enqueue<T: Sendable>(
        key: UUID,
        operation: @escaping @Sendable () -> T
    ) async -> Task<T, Never>? {
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(returning: false)
                } else if activeKeys.count < limit, activeKeys.insert(key).inserted {
                    lock.unlock()
                    continuation.resume(returning: true)
                } else {
                    waiters.append((key: key, continuation: continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            cancelWaiter(key: key)
        }

        guard acquired, !Task.isCancelled else {
            if acquired { finish(key: key) }
            return nil
        }

        return Task.detached(priority: .utility) { [self] in
            defer { finish(key: key) }
            return operation()
        }
    }

    func snapshot(key: UUID) -> (active: Int, limit: Int, keyIsActive: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (activeKeys.count, limit, activeKeys.contains(key))
    }

    private func finish(key: UUID) {
        lock.lock()
        let removed = activeKeys.remove(key)
        guard removed != nil else {
            lock.unlock()
            return
        }
        if let next = waiters.first {
            waiters.removeFirst()
            activeKeys.insert(next.key)
            lock.unlock()
            next.continuation.resume(returning: true)
            return
        }
        lock.unlock()
    }

    private func cancelWaiter(key: UUID) {
        lock.lock()
        guard let index = waiters.firstIndex(where: { $0.key == key }) else {
            lock.unlock()
            return
        }
        let continuation = waiters.remove(at: index).continuation
        lock.unlock()
        continuation.resume(returning: false)
    }
}
