import Foundation
import Darwin

struct ToolsScanJob: Codable {
    let index: Int
    let path: String
    let channel: String
}

struct ToolsScanRequest: Codable {
    let version: Int
    let jobs: [ToolsScanJob]
    let tail: Int
    let interval: Int
    let keywords: [String]
    var audit: ToolsAuditOptions? = nil
    var errorReport: ErrorReportOptions? = nil
    var retention: RetentionAnalysisOptions? = nil
}

struct ToolsScanEvent: Codable {
    enum Kind: String, Codable {
        case started, result, failure, fatal, audit, errorReport, retention
    }

    let kind: Kind
    var index: Int?
    var candidates: [BreakScreenCandidate]?
    var message: String?
    var processID: Int32?
    var report: String?
    var auditResult: OCRAuditResult?
    var errorReportResult: ErrorReportResult?
    var retentionResult: RetentionAnalysisResult?
}

enum ToolsWorker {
    static func run() async {
        let parent = getppid()
        guard parent > 1 else { return }
        Task.detached(priority: .background) {
            while getppid() == parent {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            _exit(1)
        }
        do {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            let request = try JSONDecoder().decode(ToolsScanRequest.self, from: data)
            guard request.version == 1, request.jobs.count <= 500,
                  (120...1800).contains(request.tail), (5...60).contains(request.interval),
                  [request.audit != nil, request.errorReport != nil, request.retention != nil]
                    .filter({ $0 }).count <= 1,
                  (request.audit == nil && request.errorReport == nil && request.retention == nil)
                    || request.jobs.isEmpty else {
                throw ToolProcessError.invalidRequest
            }
            try emit(ToolsScanEvent(kind: .started, processID: getpid()))
            if let audit = request.audit {
                let result = try OCRLogAudit.analyze(options: audit)
                try emit(ToolsScanEvent(kind: .audit, report: result.text, auditResult: result))
                return
            }
            if let options = request.errorReport {
                let result = try ErrorReport.analyze(options: options)
                try emit(ToolsScanEvent(kind: .errorReport, errorReportResult: result))
                return
            }
            if let options = request.retention {
                let result = try await RetentionAnalysis.analyze(options: options)
                try emit(ToolsScanEvent(kind: .retention, retentionResult: result))
                return
            }
            for job in request.jobs {
                do {
                    let found = try await BreakScreenScanner.scan(
                        path: job.path, channel: job.channel, tail: request.tail,
                        interval: request.interval, keywords: request.keywords
                    )
                    try emit(ToolsScanEvent(kind: .result, index: job.index, candidates: found))
                } catch let error as BreakScanError where error == .visionBusy || error == .visionTimeout {
                    try emit(ToolsScanEvent(kind: .fatal, index: job.index, message: error.localizedDescription))
                    return
                } catch {
                    try emit(ToolsScanEvent(kind: .failure, index: job.index, message: BreakScanError.describe(error)))
                }
            }
        } catch {
            do {
                try emit(ToolsScanEvent(kind: .fatal, message: error.localizedDescription))
            } catch {
                fputs("Tools worker could not report its error: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
    }

    private static func emit(_ event: ToolsScanEvent) throws {
        var data = try JSONEncoder().encode(event)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}

enum ToolProcessError: LocalizedError {
    case missingExecutable
    case invalidRequest
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .missingExecutable: return "The Tools worker executable could not be located."
        case .invalidRequest: return "The Tools worker received an invalid request."
        case .failed(let reason): return "Tools worker failed: \(reason)"
        }
    }
}

@MainActor
enum ToolsWorkerGate {
    private static var inUse = false

    static func acquire() -> Bool {
        guard !inUse else { return false }
        inUse = true
        return true
    }

    static func release() { inUse = false }
}

enum ToolProcessRunner {
    static func run(
        request: ToolsScanRequest,
        executable: URL? = Bundle.main.executableURL,
        onEvent: @escaping @MainActor (ToolsScanEvent) throws -> Void
    ) async throws {
        guard let executable else { throw ToolProcessError.missingExecutable }
        let data = try JSONEncoder().encode(request)
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        process.executableURL = executable
        process.arguments = ["--tools-worker"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        try Task.checkCancellation()
        try process.run()

        let writer = Task.detached {
            defer { try? input.fileHandleForWriting.close() }
            try input.fileHandleForWriting.write(contentsOf: data)
        }
        let errorReader = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                for try await line in output.fileHandleForReading.bytes.lines {
                    try Task.checkCancellation()
                    guard let eventData = line.data(using: .utf8) else {
                        throw ToolProcessError.failed("invalid response encoding")
                    }
                    let event = try JSONDecoder().decode(ToolsScanEvent.self, from: eventData)
                    try await onEvent(event)
                }
                try await writer.value
                await Task.detached { process.waitUntilExit() }.value
                let errorData = await errorReader.value
                try Task.checkCancellation()
                guard process.terminationStatus == 0 else {
                    let detail = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    throw ToolProcessError.failed(detail.isEmpty ? "exit status \(process.terminationStatus)" : detail)
                }
            } onCancel: {
                if process.isRunning { process.terminate() }
            }
        } catch {
            if process.isRunning { process.terminate() }
            let escalation = Task.detached {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            await Task.detached { process.waitUntilExit() }.value
            escalation.cancel()
            _ = try? await writer.value
            _ = await errorReader.value
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }
}
