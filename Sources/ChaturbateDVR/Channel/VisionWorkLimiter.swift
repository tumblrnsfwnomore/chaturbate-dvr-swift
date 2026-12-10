import Foundation

final class VisionWorkLimiter: @unchecked Sendable {
    static let shared = VisionWorkLimiter(limit: max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2)))
    static let ocrShared = VisionWorkLimiter(limit: 1)
    static let scanShared = VisionWorkLimiter(limit: 1)

    private let lock = NSLock()
    private let limit: Int
    private var activeKeys: Set<UUID> = []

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

    func snapshot(key: UUID) -> (active: Int, limit: Int, keyIsActive: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (activeKeys.count, limit, activeKeys.contains(key))
    }

    private func finish(key: UUID) {
        lock.lock()
        activeKeys.remove(key)
        lock.unlock()
    }
}
