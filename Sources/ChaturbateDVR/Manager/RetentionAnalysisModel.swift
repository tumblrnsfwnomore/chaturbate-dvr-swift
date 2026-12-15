import Combine
import Foundation

@MainActor
final class RetentionAnalysisModel: ObservableObject {
    private static weak var activeModel: RetentionAnalysisModel?

    enum Phase: Equatable {
        case idle, running, finished, cancelled
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var result: RetentionAnalysisResult?
    @Published private(set) var lastOptions: RetentionAnalysisOptions?
    private var task: Task<Void, Never>?
    var isRunning: Bool { phase == .running }

    func cancel() {
        task?.cancel()
    }

    static func cancelAndWaitForShutdown() async {
        let task = activeModel?.task
        task?.cancel()
        await task?.value
    }

    func start(options: RetentionAnalysisOptions) {
        guard !isRunning else { return }
        guard ToolsWorkerGate.acquire() else {
            phase = .failed("Another Tools operation is already running. Wait for it to finish or cancel it.")
            return
        }
        Self.activeModel = self
        lastOptions = options
        result = nil
        phase = .running
        task = Task {
            defer {
                task = nil
                Self.activeModel = nil
                ToolsWorkerGate.release()
            }
            do {
                var request = ToolsScanRequest(
                    version: 1,
                    jobs: [],
                    tail: 300,
                    interval: 15,
                    keywords: []
                )
                request.retention = options
                var received = false
                try await ToolProcessRunner.run(request: request) { [self] event in
                    switch event.kind {
                    case .started:
                        break
                    case .retention:
                        guard !received, let analysis = event.retentionResult else {
                            throw ToolProcessError.failed("invalid retention analysis response")
                        }
                        received = true
                        result = analysis
                    case .fatal:
                        throw ToolProcessError.failed(event.message ?? "unknown retention analysis failure")
                    case .audit, .errorReport, .result, .failure:
                        throw ToolProcessError.failed("unexpected Tools response")
                    }
                }
                guard received else {
                    throw ToolProcessError.failed("worker exited without a retention analysis")
                }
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
