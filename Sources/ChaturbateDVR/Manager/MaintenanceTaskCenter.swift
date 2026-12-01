import Foundation

/// Tracks finalize, repair, and audio-sync work on MP4 files so the Tasks tab can show a live queue.
@MainActor
final class MaintenanceTaskCenter: ObservableObject {
    static let shared = MaintenanceTaskCenter()

    /// Total attempts for automatic retries of retryable failures.
    nonisolated static let maxAttempts = 3

    enum Kind: String, Sendable {
        case finalize
        case repair
        case audioSync
        case trim
        case split
        case combine

        var title: String {
            switch self {
            case .finalize: return "Finalize"
            case .repair: return "Repair"
            case .audioSync: return "Audio sync"
            case .trim: return "Trim"
            case .split: return "Split"
            case .combine: return "Combine"
            }
        }
    }

    enum State: Sendable {
        case queued
        case running
        case retrying
        case succeeded
        case skipped
        case failed

        var isActive: Bool {
            self == .running || self == .retrying
        }

        var isFinished: Bool {
            self == .succeeded || self == .skipped || self == .failed
        }
    }

    enum Outcome: Sendable {
        case succeeded
        case skipped(String)
        case failed(String)
    }

    struct Entry: Identifiable, Equatable {
        let id: String
        let kind: Kind
        let fileName: String
        let channel: String
        var state: State
        var stage: String
        var progress: Double?
        var attempt: Int
        let maxAttempts: Int
        var lastError: String?
        let queuedAt: Date
        var startedAt: Date?
        var finishedAt: Date?
        var logLines: [String]

        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.id == rhs.id && lhs.state == rhs.state && lhs.stage == rhs.stage
                && lhs.progress == rhs.progress && lhs.attempt == rhs.attempt
                && lhs.lastError == rhs.lastError && lhs.logLines == rhs.logLines
        }
    }

    @Published private(set) var entries: [Entry] = []
    private var retryActions: [String: @Sendable () -> Void] = [:]

    init() {}

    /// Runs a mutation on the shared center from any isolation context.
    nonisolated static func post(_ update: @escaping @Sendable @MainActor (MaintenanceTaskCenter) -> Void) {
        Task { @MainActor in
            update(shared)
        }
    }

    var activeEntries: [Entry] {
        entries.filter { $0.state.isActive }
    }

    var queuedEntries: [Entry] {
        entries.filter { $0.state == .queued }
    }

    var pendingEntries: [Entry] {
        entries.filter { $0.state == .queued || $0.state.isActive }
    }

    var pendingCount: Int {
        pendingEntries.count
    }

    var failedEntries: [Entry] {
        entries.filter { $0.state == .failed }
    }

    var finishedEntries: [Entry] {
        entries.filter { $0.state == .succeeded || $0.state == .skipped }
    }

    var hasFinishedEntries: Bool {
        !finishedEntries.isEmpty
    }

    func track(path: String, channel: String, kind: Kind, retry: (@Sendable () -> Void)? = nil) {
        track(id: path, fileName: URL(fileURLWithPath: path).lastPathComponent, channel: channel, kind: kind, retry: retry)
    }

    /// Tracks work under an explicit id, so several operations can run against the same file.
    func track(id: String, fileName: String, channel: String, kind: Kind, retry: (@Sendable () -> Void)? = nil) {
        if let index = index(of: id) {
            if entries[index].state.isFinished {
                entries.remove(at: index)
            } else {
                return
            }
        }
        entries.append(Entry(
            id: id,
            kind: kind,
            fileName: fileName,
            channel: channel,
            state: .queued,
            stage: "Waiting",
            progress: nil,
            attempt: 0,
            maxAttempts: Self.maxAttempts,
            lastError: nil,
            queuedAt: Date(),
            startedAt: nil,
            finishedAt: nil,
            logLines: ["Queued"]
        ))
        retryActions[id] = retry
    }

    func markStarted(path: String, attempt: Int) {
        mutate(path) {
            $0.state = .running
            $0.attempt = attempt
            $0.stage = "Starting"
            $0.progress = nil
            $0.lastError = nil
            $0.startedAt = Date()
            $0.finishedAt = nil
            $0.logLines.append("Attempt \(attempt)")
        }
    }

    func setStage(path: String, _ stage: String) {
        mutate(path) {
            $0.stage = stage
            $0.progress = nil
            $0.logLines.append(stage)
        }
    }

    func setProgress(path: String, fraction: Double) {
        mutate(path) {
            $0.progress = min(max(fraction, 0), 1)
        }
    }

    func appendLog(path: String, _ line: String) {
        mutate(path) {
            $0.logLines.append(line)
        }
    }

    func markRetrying(path: String, error: String, delaySeconds: Int) {
        mutate(path) {
            $0.state = .retrying
            $0.lastError = error
            $0.stage = "Retrying in \(delaySeconds)s"
            $0.progress = nil
            $0.logLines.append("Error: \(error)")
            $0.logLines.append("Retrying in \(delaySeconds)s")
        }
    }

    func finish(path: String, outcome: Outcome) {
        mutate(path) {
            $0.finishedAt = Date()
            $0.progress = nil
            switch outcome {
            case .succeeded:
                $0.state = .succeeded
                $0.stage = "Done"
                $0.lastError = nil
            case .skipped(let reason):
                $0.state = .skipped
                $0.stage = reason
            case .failed(let reason):
                $0.state = .failed
                $0.stage = "Failed"
                $0.lastError = reason
                $0.logLines.append("Failed: \(reason)")
            }
        }
        if case .succeeded = outcome {
            retryActions[path] = nil
        }
    }

    /// Marks any running or queued work as failed when the user cancels everything.
    func cancelActive(reason: String) {
        for entry in entries where !entry.state.isFinished {
            finish(path: entry.id, outcome: .failed(reason))
        }
    }

    func canRetry(path: String) -> Bool {
        guard let entry = entries.first(where: { $0.id == path }) else { return false }
        return entry.state == .failed && retryActions[path] != nil
    }

    func retry(path: String) {
        guard canRetry(path: path), let action = retryActions[path] else { return }
        action()
    }

    func clearCompleted() {
        entries.removeAll { $0.state == .succeeded || $0.state == .skipped }
    }

    private func index(of path: String) -> Int? {
        entries.firstIndex { $0.id == path }
    }

    private func mutate(_ path: String, _ change: (inout Entry) -> Void) {
        guard let index = index(of: path) else { return }
        change(&entries[index])
    }
}

/// Parses `ffmpeg -progress pipe:1` key=value output into a completion fraction.
enum FFmpegProgressParser {
    static func fraction(fromLine line: String, durationSeconds: Double) -> Double? {
        guard durationSeconds > 0, line.hasPrefix("out_time_us=") else { return nil }
        let value = line.dropFirst("out_time_us=".count).trimmingCharacters(in: .whitespaces)
        guard let microseconds = Double(value) else { return nil }
        return min(max(microseconds / 1_000_000 / durationSeconds, 0), 1)
    }
}

/// Accumulates process stdout across readability callbacks and yields complete lines.
final class ProcessOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var all = Data()

    /// Appends a chunk and returns any newly completed lines.
    func append(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        all.append(data)
        buffer.append(data)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = buffer[buffer.startIndex..<newline]
            lines.append(String(decoding: lineData, as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        return lines
    }

    var output: Data {
        lock.lock()
        defer { lock.unlock() }
        return all
    }
}
