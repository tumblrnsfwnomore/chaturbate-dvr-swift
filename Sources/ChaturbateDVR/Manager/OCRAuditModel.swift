import Foundation
import Combine

@MainActor
final class OCRAuditModel: ObservableObject {
    private static weak var activeModel: OCRAuditModel?
    @Published private(set) var isRunning = false
    @Published private(set) var report = "Choose a period and run the OCR audit."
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
            report = "Another Tools operation is already running."
            return
        }
        Self.activeModel = self
        isRunning = true
        report = "Running OCR audit..."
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
                        guard !received, let text = event.report else {
                            throw ToolProcessError.failed("invalid audit response")
                        }
                        received = true
                        report = text
                    case .fatal:
                        throw ToolProcessError.failed(event.message ?? "unknown audit error")
                    case .result, .failure:
                        throw ToolProcessError.failed("unexpected scan response")
                    }
                }
                guard received else { throw ToolProcessError.failed("worker exited without an audit report") }
            } catch is CancellationError {
                report = "OCR audit cancelled."
            } catch {
                report = "OCR audit failed: \(error.localizedDescription)"
            }
        }
    }
}
