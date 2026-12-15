import Foundation
import Combine

@MainActor
final class OCRAuditModel: ObservableObject {
    private static weak var activeModel: OCRAuditModel?
    enum Phase: Equatable {
        case idle, running, finished, cancelled
        case failed(String)
    }

    @Published private(set) var isRunning = false
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var result: OCRAuditResult?
    @Published private(set) var lastRunAt: Date?
    private var task: Task<Void, Never>?

    func cancel() { task?.cancel() }

    static func cancelAndWaitForShutdown() async {
        let task = activeModel?.task
        task?.cancel()
        await task?.value
    }

    func start(days: Int, allSessions: Bool) {
        guard !isRunning else { return }
        guard ToolsWorkerGate.acquire() else {
            phase = .failed("Another Tools operation is already running. Wait for it to finish or cancel it.")
            return
        }
        Self.activeModel = self
        isRunning = true
        phase = .running
        task = Task {
            defer {
                isRunning = false
                task = nil
                Self.activeModel = nil
                ToolsWorkerGate.release()
            }
            do {
                let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("ChaturbateDVR/logs").path
                var request = ToolsScanRequest(version: 1, jobs: [], tail: 300, interval: 15, keywords: [])
                request.audit = ToolsAuditOptions(logDirectory: directory, days: days, allSessions: allSessions)
                var received = false
                try await ToolProcessRunner.run(request: request) { [self] event in
                    switch event.kind {
                    case .started: break
                    case .audit:
                        guard !received, let audit = event.auditResult else {
                            throw ToolProcessError.failed("invalid audit response")
                        }
                        received = true
                        result = audit
                        lastRunAt = Date()
                    case .fatal:
                        throw ToolProcessError.failed(event.message ?? "unknown audit error")
                    case .result, .failure, .errorReport, .retention:
                        throw ToolProcessError.failed("unexpected scan response")
                    }
                }
                guard received else { throw ToolProcessError.failed("worker exited without an audit report") }
                phase = .finished
            } catch is CancellationError {
                phase = .cancelled
            } catch {
                if case ToolProcessError.failed(let reason) = error {
                    phase = .failed(reason)
                } else {
                    phase = .failed(error.localizedDescription)
                }
            }
        }
    }
}
