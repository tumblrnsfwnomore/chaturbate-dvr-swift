import Foundation
import Combine

@MainActor
final class ErrorReportModel: ObservableObject {
    private static weak var activeModel: ErrorReportModel?

    enum Phase: Equatable {
        case idle, running, finished, cancelled
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var result: ErrorReportResult?
    private var task: Task<Void, Never>?
    var isRunning: Bool { phase == .running }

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
        result = nil
        phase = .running
        task = Task {
            defer {
                task = nil
                Self.activeModel = nil
                ToolsWorkerGate.release()
            }
            do {
                let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("ChaturbateDVR/logs").path
                var request = ToolsScanRequest(version: 1, jobs: [], tail: 300, interval: 15, keywords: [])
                request.errorReport = ErrorReportOptions(logDirectory: directory, days: days, allSessions: allSessions)
                var received = false
                try await ToolProcessRunner.run(request: request) { [self] event in
                    switch event.kind {
                    case .started:
                        break
                    case .errorReport:
                        guard !received, let report = event.errorReportResult else {
                            throw ToolProcessError.failed("invalid error report response")
                        }
                        received = true
                        result = report
                    case .fatal:
                        throw ToolProcessError.failed(event.message ?? "unknown error report failure")
                    case .audit, .result, .failure, .retention:
                        throw ToolProcessError.failed("unexpected Tools response")
                    }
                }
                guard received else { throw ToolProcessError.failed("worker exited without an error report") }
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
