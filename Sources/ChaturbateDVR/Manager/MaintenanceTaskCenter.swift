import Foundation

/// Tracks finalize, repair, and audio-sync work on MP4 files so the Tasks tab can show a live queue.
@MainActor
final class MaintenanceTaskCenter: ObservableObject {
    static let shared = MaintenanceTaskCenter(storageURL: defaultStorageURL())

    /// Total attempts for automatic retries of retryable failures.
    nonisolated static let maxAttempts = 3

    enum Kind: String, Codable, Sendable {
        case finalize
        case repair
        case audioSync
        case trim
        case split
        case combine
        case optimize
        case breakScreenScan

        var isRemuxMaintenance: Bool {
            self == .finalize || self == .repair || self == .audioSync
        }

        var title: String {
            switch self {
            case .finalize: return "Finalize"
            case .repair: return "Repair"
            case .audioSync: return "Audio sync"
            case .trim: return "Trim"
            case .split: return "Split"
            case .combine: return "Combine"
            case .optimize: return "Optimize"
            case .breakScreenScan: return "Break screen scan"
            }
        }
    }

    enum State: String, Codable, Sendable {
        case queued
        case running
        case retrying
        case succeeded
        case warning
        case skipped
        case failed
        case cancelled

        var isActive: Bool {
            self == .running || self == .retrying
        }

        var isFinished: Bool {
            self == .succeeded || self == .warning || self == .skipped || self == .failed || self == .cancelled
        }
    }

    enum Outcome: Sendable {
        case succeeded
        case skipped(String)
        case failed(String)
        case cancelled(String)
    }

    struct Entry: Identifiable, Equatable, Codable {
        let id: String
        let kind: Kind
        let fileName: String
        let channel: String
        var recordingPath: String?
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
                && lhs.recordingPath == rhs.recordingPath
        }
    }

    @Published private(set) var entries: [Entry] = []
    private var retryActions: [String: @Sendable () -> Void] = [:]
    private var cancelActions: [String: @Sendable () -> Void] = [:]
    private let storageURL: URL?

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        restore()
    }

    private struct PersistentSnapshot: Codable {
        let version: Int
        let entries: [Entry]
    }

    nonisolated static func defaultStorageURL() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let isTestHost = environment["XCTestConfigurationFilePath"] != nil
            || Bundle.main.bundleURL.pathExtension == "xctest"
            || NSClassFromString("XCTestCase") != nil
        guard !isTestHost else {
            return nil
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChaturbateDVR")
            .appendingPathComponent("maintenance-tasks.json")
    }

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

    var cancelledEntries: [Entry] {
        entries.filter { $0.state == .cancelled }
    }

    var warningEntries: [Entry] {
        entries.filter { $0.state == .warning }
    }

    var finishedEntries: [Entry] {
        entries.filter { $0.state == .succeeded || $0.state == .skipped }
    }

    var hasFinishedEntries: Bool {
        !finishedEntries.isEmpty
    }

    func track(
        path: String,
        channel: String,
        kind: Kind,
        cancel: (@Sendable () -> Void)? = nil,
        retry: (@Sendable () -> Void)? = nil
    ) {
        track(
            id: path,
            fileName: URL(fileURLWithPath: path).lastPathComponent,
            channel: channel,
            kind: kind,
            recordingPath: path,
            cancel: cancel,
            retry: retry
        )
    }

    /// Tracks work under an explicit id, so several operations can run against the same file.
    func track(
        id: String,
        fileName: String,
        channel: String,
        kind: Kind,
        recordingPath: String? = nil,
        cancel: (@Sendable () -> Void)? = nil,
        retry: (@Sendable () -> Void)? = nil
    ) {
        if kind.isRemuxMaintenance {
            let matchingIndexes = entries.indices.filter { index in
                let entry = entries[index]
                return entry.channel == channel
                    && entry.fileName == fileName
                    && entry.kind.isRemuxMaintenance
            }

            for index in matchingIndexes.reversed() where entries[index].state.isFinished {
                let finishedID = entries[index].id
                entries.remove(at: index)
                retryActions[finishedID] = nil
                cancelActions[finishedID] = nil
            }

            if let activeIndex = entries.indices.first(where: { index in
                let entry = entries[index]
                return entry.channel == channel
                    && entry.fileName == fileName
                    && entry.kind.isRemuxMaintenance
                    && !entry.state.isFinished
            }) {
                retryActions[entries[activeIndex].id] = retry
                cancelActions[entries[activeIndex].id] = cancel
                persist()
                return
            }
        }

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
            recordingPath: recordingPath,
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
        cancelActions[id] = cancel
        persist()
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

    func setRecordingPath(path: String, recordingPath: String) {
        mutate(path) {
            $0.recordingPath = recordingPath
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

    /// Downgrades a task that finished successfully but produced a recording that needs review.
    func flagWarning(path: String, reason: String) {
        mutate(path) {
            guard $0.state == .succeeded else { return }
            $0.state = .warning
            $0.stage = "Completed with warnings"
            $0.lastError = reason
            $0.logLines.append("Warning: \(reason)")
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
            case .cancelled(let reason):
                $0.state = .cancelled
                $0.stage = "Cancelled"
                $0.lastError = nil
                $0.logLines.append("Cancelled: \(reason)")
            }
        }
        if case .succeeded = outcome {
            retryActions[path] = nil
        }
        cancelActions[path] = nil
    }

    /// Marks any running or queued work as cancelled during a global shutdown/cancel operation.
    func cancelActive(reason: String) {
        for entry in entries where !entry.state.isFinished {
            finish(path: entry.id, outcome: .cancelled(reason))
        }
    }

    func canRetry(path: String) -> Bool {
        guard let entry = entries.first(where: { $0.id == path }) else { return false }
        return (entry.state == .failed || entry.state == .cancelled) && retryActions[path] != nil
    }

    func retry(path: String) {
        guard canRetry(path: path), let action = retryActions[path] else { return }
        action()
    }

    func canCancel(path: String) -> Bool {
        guard let entry = entries.first(where: { $0.id == path }) else { return false }
        return (entry.state == .queued || entry.state.isActive) && cancelActions[path] != nil
    }

    func cancel(path: String) {
        guard canCancel(path: path), let action = cancelActions[path] else { return }
        finish(path: path, outcome: .cancelled("Cancelled by user"))
        action()
    }

    func clearCompleted() {
        entries.removeAll { $0.state == .succeeded || $0.state == .skipped }
        persist()
    }

    func clear(path: String) {
        guard let index = index(of: path), entries[index].state.isFinished else { return }
        entries.remove(at: index)
        retryActions[path] = nil
        cancelActions[path] = nil
        persist()
    }

    func isCancelled(path: String) -> Bool {
        entries.first(where: { $0.id == path })?.state == .cancelled
    }

    private func index(of path: String) -> Int? {
        entries.firstIndex { $0.id == path }
    }

    private func mutate(_ path: String, _ change: (inout Entry) -> Void) {
        guard let index = index(of: path) else { return }
        change(&entries[index])
        persist()
    }

    private func restore() {
        guard let storageURL,
              FileManager.default.fileExists(atPath: storageURL.path) else {
            return
        }

        do {
            let snapshot = try JSONDecoder().decode(
                PersistentSnapshot.self,
                from: Data(contentsOf: storageURL)
            )
            entries = snapshot.entries
            for index in entries.indices where !entries[index].state.isFinished {
                let previousState = entries[index].state
                entries[index].state = .failed
                entries[index].stage = "Interrupted"
                entries[index].progress = nil
                entries[index].finishedAt = Date()
                entries[index].lastError = previousState == .queued
                    ? "App restarted before the task started"
                    : "App restarted while the task was running"
                entries[index].logLines.append("Interrupted by app restart")
            }
            for entry in entries where entry.state == .failed || entry.state == .cancelled {
                if let retry = restoredRetryAction(for: entry) {
                    retryActions[entry.id] = retry
                }
            }
            persist()
        } catch {
            Task {
                await FileLogger.shared.log(
                    "[tasks] could not restore persistent task history: \(error.localizedDescription)",
                    level: "WARN"
                )
            }
        }
    }

    private func persist() {
        guard let storageURL else { return }

        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let snapshot = PersistentSnapshot(version: 1, entries: entries)
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            Task {
                await FileLogger.shared.log(
                    "[tasks] could not save task history: \(error.localizedDescription)",
                    level: "WARN"
                )
            }
        }
    }

    private func restoredRetryAction(for entry: Entry) -> (@Sendable () -> Void)? {
        switch entry.kind {
        case .finalize:
            guard let destinationPath = entry.recordingPath else { return nil }
            let sourcePath = entry.id
            let channel = entry.channel
            return {
                Task {
                    await Channel.enqueueExistingMP4Finalization(
                        sourcePath: sourcePath,
                        destinationPath: destinationPath,
                        channel: channel
                    )
                }
            }
        case .repair:
            let path = entry.id
            let channel = entry.channel
            return {
                Task {
                    _ = await Channel.repairExistingMP4(path: path, channel: channel)
                }
            }
        case .audioSync:
            let path = entry.id
            let channel = entry.channel
            return {
                Task {
                    _ = await Channel.repairExistingAudioSync(path: path, channel: channel)
                }
            }
        case .trim, .split, .combine, .optimize, .breakScreenScan:
            return nil
        }
    }
}

/// Parses `ffmpeg -progress pipe:1` key=value output into a completion fraction.
enum FFmpegProgressParser {
    static func fraction(fromLine line: String, durationSeconds: Double) -> Double? {
        guard durationSeconds > 0, let microseconds = outputTimeMicroseconds(fromLine: line) else { return nil }
        return min(max(microseconds / 1_000_000 / durationSeconds, 0), 1)
    }

    static func outputTimeMicroseconds(fromLine line: String) -> Double? {
        guard line.hasPrefix("out_time_us=") else { return nil }
        let value = line.dropFirst("out_time_us=".count).trimmingCharacters(in: .whitespaces)
        guard let microseconds = Double(value) else { return nil }
        return microseconds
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
