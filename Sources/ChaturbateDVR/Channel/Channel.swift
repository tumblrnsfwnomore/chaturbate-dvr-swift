import Foundation
import AVFoundation
import AppKit
import Vision
import Darwin

actor PausedPreviewBackoff {
    private var inFlight = false
    private var blockedUntil = Date.distantPast
    private var failures = 0

    func begin(at now: Date = Date()) -> Bool {
        guard !inFlight, now >= blockedUntil else { return false }
        inFlight = true
        return true
    }

    func finish(forbidden: Bool, succeeded: Bool, at now: Date = Date()) {
        inFlight = false
        if forbidden {
            failures += 1
            let delay = min(30 * 60, 5 * 60 * pow(2, Double(min(failures - 1, 3))))
            blockedUntil = now.addingTimeInterval(delay)
        } else if succeeded {
            failures = 0
            blockedUntil = .distantPast
        }
    }
}

struct RecordingOfflineConfirmation {
    private var failures = 0

    mutating func shouldMarkOffline(wasOnline: Bool) -> Bool {
        guard wasOnline else {
            reset()
            return true
        }
        failures += 1
        return failures >= 2
    }

    mutating func reset() {
        failures = 0
    }
}

struct SinglePassSessionProgress {
    private(set) var durationSeconds: TimeInterval = 0
    private(set) var filesizeBytes: Int = 0
    private var previousFilesDuration: TimeInterval = 0
    private var previousFilesBytes: Int = 0

    mutating func beginFile() {
        previousFilesDuration = durationSeconds
        previousFilesBytes = filesizeBytes
    }

    mutating func observeFile(durationSeconds: TimeInterval, filesizeBytes: Int) {
        self.durationSeconds = previousFilesDuration + durationSeconds
        self.filesizeBytes = previousFilesBytes + filesizeBytes
    }
}

func withSinglePassCleanup<T>(
    operation: () async throws -> T,
    cleanup: () async -> Void
) async rethrows -> T {
    do {
        let result = try await operation()
        await cleanup()
        return result
    } catch {
        await cleanup()
        throw error
    }
}

/// Thread-safe record of files currently being written by a live recorder.
final class LiveRecordingRegistry: @unchecked Sendable {
    static let shared = LiveRecordingRegistry()

    private let lock = NSLock()
    private var paths: Set<String> = []

    static func normalize(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    func register(_ newPaths: [String]) {
        lock.lock(); defer { lock.unlock() }
        paths.formUnion(newPaths.map(Self.normalize))
    }

    func unregister(_ oldPaths: [String]) {
        lock.lock(); defer { lock.unlock() }
        paths.subtract(oldPaths.map(Self.normalize))
    }

    func contains(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return paths.contains(Self.normalize(path))
    }
}

private struct ProcessResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

/// Lets repairs started from the Maintenance panel (Retry) report back so the ledger and repair index
/// don't keep showing a recording as invalid after the retry succeeds.
final class RepairOutcomeObserver: @unchecked Sendable {
    static let shared = RepairOutcomeObserver()

    private let lock = NSLock()
    private var handler: (@Sendable (String, String?) async -> Void)?

    func setHandler(_ handler: @escaping @Sendable (String, String?) async -> Void) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    private func currentHandler() -> (@Sendable (String, String?) async -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return handler
    }

    func report(path: String, failureReason: String?) async {
        await currentHandler()?(path, failureReason)
    }
}

private final class FinalizerProcessRegistry {
    static let shared = FinalizerProcessRegistry()

    private let lock = NSLock()
    private var activeProcesses: [String: [Process]] = [:]

    // Callers pass raw and canonical paths interchangeably, so key on the canonical form.
    private func key(_ path: String) -> String {
        ChannelManager.canonicalRecordingPath(path)
    }

    private var cancelledPaths: Set<String> = []

    func markCancelled(_ path: String) {
        let path = key(path)
        lock.lock()
        cancelledPaths.insert(path)
        lock.unlock()
    }

    func clearCancelled(_ path: String) {
        let path = key(path)
        lock.lock()
        cancelledPaths.remove(path)
        lock.unlock()
    }

    func isCancelled(_ path: String) -> Bool {
        let path = key(path)
        lock.lock()
        defer { lock.unlock() }
        return cancelledPaths.contains(path)
    }

    func register(sourcePath: String, process: Process) {
        let sourcePath = key(sourcePath)
        lock.lock()
        activeProcesses[sourcePath, default: []].append(process)
        lock.unlock()
    }

    func unregister(sourcePath: String, process: Process) {
        let sourcePath = key(sourcePath)
        lock.lock()
        activeProcesses[sourcePath]?.removeAll { $0 === process }
        if activeProcesses[sourcePath]?.isEmpty == true {
            activeProcesses.removeValue(forKey: sourcePath)
        }
        lock.unlock()
    }

    func terminateAll(for sourcePaths: [String], immediately: Bool = false) {
        let keys = sourcePaths.map { key($0) }
        lock.lock()
        let allProcesses = keys.flatMap { activeProcesses[$0] ?? [] }
        lock.unlock()

        for process in allProcesses {
            terminate(process, immediately: immediately)
        }
    }

    func terminateAll(for sourcePath: String) {
        let sourcePath = key(sourcePath)
        lock.lock()
        let processes = activeProcesses[sourcePath] ?? []
        lock.unlock()
        for process in processes {
            terminate(process)
        }
    }

    private func terminate(_ process: Process, immediately: Bool = false) {
        guard process.isRunning else { return }
        if immediately {
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
            return
        }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
            guard process.isRunning else { return }
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
        }
    }

    func clear() {
        lock.lock()
        activeProcesses.removeAll(keepingCapacity: true)
        cancelledPaths.removeAll(keepingCapacity: true)
        lock.unlock()
    }
}

private actor MP4Finalizer {
    static let shared = MP4Finalizer()

    static func buildRetimedAudioFilter(
        audioInputIndex: Int,
        tempoAdjustment: Double? = nil,
        audioDelaySeconds: Double? = nil
    ) -> String {
        var stages: [String] = []

        if let tempoAdjustment {
            let tempoText = String(format: "%.6f", tempoAdjustment)
            stages.append("atempo=\(tempoText)")
        }

        if let audioDelaySeconds,
           audioDelaySeconds > 0 {
            let delayMs = max(0, Int(round(audioDelaySeconds * 1000.0)))
            stages.append("adelay=\(delayMs)|\(delayMs)")
        }

        stages.append("aresample=async=1:first_pts=0")
        return "[\(audioInputIndex):a:0]\(stages.joined(separator: ","))[a]"
    }

    private struct PendingJob {
        let sourcePath: String
        let audioSourcePath: String?
        let destinationPath: String
        let channel: String
        let preferRetimingOnFailure: Bool
        let audioDelaySeconds: Double?
        let queuedAt: Date
        let onCompletion: (@Sendable (RepairOutcome) async -> Void)?
    }

    private struct ActiveJob {
        let sourcePath: String
        let destinationPath: String
        let channel: String
        let startedAt: Date
    }

    private static let minDurationRetentionRatio: Double = 0.90
    private static let minFileSizeRetentionRatio: Double = 0.70

    enum RepairOutcome: Equatable, Sendable {
        case succeeded
        case skipped(String)
    }

    private struct MediaMetrics {
        let durationSeconds: Double?
        let sizeBytes: Int64
    }

    private var inFlightPaths: Set<String> = []
    private var activelyProcessingPaths: Set<String> = []
    private var activeJobs: [String: ActiveJob] = [:]
    private var activeTasks: [String: Task<RepairOutcome, Never>] = [:]
    private var pendingJobs: [PendingJob] = []
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancelRequestedPaths: Set<String> = []
    private var maxConcurrentFinalizations: Int = 1

    static func cleanupStaleFinalizingTempFiles(for sourcePath: String) {
        let sourceURL = URL(fileURLWithPath: ChannelManager.canonicalRecordingPath(sourcePath))
        let parentDirectory = sourceURL.deletingLastPathComponent()
        let fileStem = sourceURL.deletingPathExtension().lastPathComponent
        let prefixes = [
            "\(fileStem)_finalizing_",
            "\(fileStem)_audiosync_",
            "cbdvr_inprogress_\(fileStem)_finalizing_",
            "cbdvr_inprogress_\(fileStem)_audiosync_",
            ".cbdvr_work_\(fileStem)_finalizing_",
            ".cbdvr_work_\(fileStem)_audiosync_",
        ]

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: parentDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for candidate in contents where candidate.pathExtension.lowercased() == "mp4" {
            let name = candidate.lastPathComponent
            let isStaleTemp = prefixes.contains(where: { name.hasPrefix($0) })
            guard isStaleTemp else { continue }
            try? FileManager.default.removeItem(at: candidate)
        }
    }

    func activelyFinalizingPaths() -> Set<String> {
        activelyProcessingPaths
    }

    func terminationProgressStatus() -> TerminationProgressStatus {
        let blockingCount = inFlightPaths.count
        guard blockingCount > 0 else {
            return TerminationProgressStatus(blockingCount: 0, reason: "")
        }

        let pendingCount = pendingJobs.count

        if let longestActive = activeJobs.values.min(by: { $0.startedAt < $1.startedAt }) {
            let fileName = URL(fileURLWithPath: longestActive.destinationPath).lastPathComponent
            let elapsed = formatDuration(Date().timeIntervalSince(longestActive.startedAt))
            let base = "Finalizing @\(longestActive.channel): \(fileName) (\(elapsed))."
            if pendingCount > 0 {
                return TerminationProgressStatus(
                    blockingCount: blockingCount,
                    reason: "\(base) \(pendingCount) additional finalization task(s) queued."
                )
            }
            return TerminationProgressStatus(blockingCount: blockingCount, reason: base)
        }

        if pendingCount > 0 {
            return TerminationProgressStatus(
                blockingCount: blockingCount,
                reason: "\(pendingCount) finalization task(s) queued to start."
            )
        }

        return TerminationProgressStatus(
            blockingCount: blockingCount,
            reason: "\(blockingCount) video finalization task(s) are blocking quit."
        )
    }

    func enqueue(
        sourcePath: String,
        audioSourcePath: String? = nil,
        destinationPath: String,
        channel: String,
        preferRetimingOnFailure: Bool = false,
        audioDelaySeconds: Double? = nil,
        onCompletion: (@Sendable (RepairOutcome) async -> Void)? = nil
    ) async {
        let canonicalSourcePath = ChannelManager.canonicalRecordingPath(sourcePath)
        let canonicalDestinationPath = ChannelManager.canonicalRecordingPath(destinationPath)
        let canonicalAudioSourcePath = audioSourcePath.map(ChannelManager.canonicalRecordingPath)

        guard inFlightPaths.insert(canonicalSourcePath).inserted else { return }

        pendingJobs.append(PendingJob(
            sourcePath: canonicalSourcePath,
            audioSourcePath: canonicalAudioSourcePath,
            destinationPath: canonicalDestinationPath,
            channel: channel,
            preferRetimingOnFailure: preferRetimingOnFailure,
            audioDelaySeconds: audioDelaySeconds,
            queuedAt: Date(),
            onCompletion: onCompletion
        ))

        let kind: MaintenanceTaskCenter.Kind = preferRetimingOnFailure ? .repair : .finalize
        let retry: @Sendable () -> Void = {
            Task {
                await MP4Finalizer.shared.enqueue(
                    sourcePath: canonicalSourcePath,
                    audioSourcePath: canonicalAudioSourcePath,
                    destinationPath: canonicalDestinationPath,
                    channel: channel,
                    preferRetimingOnFailure: preferRetimingOnFailure,
                    audioDelaySeconds: audioDelaySeconds
                )
            }
        }
        let cancel: @Sendable () -> Void = {
            Task {
                await MP4Finalizer.shared.cancel(path: canonicalSourcePath)
            }
        }
        await MainActor.run {
            MaintenanceTaskCenter.shared.track(
                id: canonicalSourcePath,
                fileName: URL(fileURLWithPath: canonicalDestinationPath).lastPathComponent,
                channel: channel,
                kind: kind,
                recordingPath: canonicalDestinationPath,
                cancel: cancel,
                retry: retry
            )
        }
        startNextJobsIfPossible()
    }

    func updateMaxConcurrentFinalizations(_ maxConcurrentFinalizations: Int) {
        self.maxConcurrentFinalizations = max(1, maxConcurrentFinalizations)
        startNextJobsIfPossible()
    }

    func repair(path: String, channel: String) async -> RepairOutcome {
        let canonicalPath = ChannelManager.canonicalRecordingPath(path)
        while inFlightPaths.contains(canonicalPath) {
            await waitUntilIdle()
        }
        guard inFlightPaths.insert(canonicalPath).inserted else { return .skipped("repair already in progress") }

        defer {
            inFlightPaths.remove(canonicalPath)
            startNextJobsIfPossible()
            resumeIdleWaitersIfNeeded()
        }

        let retry: @Sendable () -> Void = {
            Task {
                let failure = await Channel.repairExistingMP4(path: canonicalPath, channel: channel)
                await RepairOutcomeObserver.shared.report(path: canonicalPath, failureReason: failure)
            }
        }
        let cancel: @Sendable () -> Void = {
            Task { await MP4Finalizer.shared.cancel(path: canonicalPath) }
        }
        await MainActor.run {
            MaintenanceTaskCenter.shared.track(
                path: canonicalPath,
                channel: channel,
                kind: .repair,
                cancel: cancel,
                retry: retry
            )
        }

        return await runTrackedAttempts(sourcePath: canonicalPath, channel: channel) {
            await self.finalize(
                sourcePath: canonicalPath,
                destinationPath: canonicalPath,
                channel: channel,
                preferRetimingOnFailure: true
            )
        }
    }

    func repairAudioSync(path: String, channel: String, detectedAudioDelaySeconds: Double? = nil) async -> RepairOutcome {
        let canonicalPath = ChannelManager.canonicalRecordingPath(path)
        guard inFlightPaths.insert(canonicalPath).inserted else {
            return .skipped("repair already in progress")
        }

        defer {
            inFlightPaths.remove(canonicalPath)
        }

        let retry: @Sendable () -> Void = {
            Task {
                _ = await MP4Finalizer.shared.repairAudioSync(
                    path: canonicalPath,
                    channel: channel,
                    detectedAudioDelaySeconds: detectedAudioDelaySeconds
                )
            }
        }
        let cancel: @Sendable () -> Void = {
            Task { await MP4Finalizer.shared.cancel(path: canonicalPath) }
        }
        await MainActor.run {
            MaintenanceTaskCenter.shared.track(
                path: canonicalPath,
                channel: channel,
                kind: .audioSync,
                cancel: cancel,
                retry: retry
            )
        }

        return await runTrackedAttempts(sourcePath: canonicalPath, channel: channel) {
            await self.finalizeWithForceRetime(
                sourcePath: canonicalPath,
                destinationPath: canonicalPath,
                channel: channel,
                audioDelaySeconds: detectedAudioDelaySeconds
            )
        }
    }

    private static let maxAutomaticAttempts = MaintenanceTaskCenter.maxAttempts
    private static let mediaDurationTimeoutLadderSeconds: [TimeInterval] = [300]

    private static func isRetryableFailure(_ reason: String) -> Bool {
        reason != "source file missing"
    }

    /// Runs `attempt` with automatic retries for transient failures and reports each step to `MaintenanceTaskCenter`.
    private func runTrackedAttempts(
        sourcePath: String,
        channel: String,
        _ attempt: () async -> RepairOutcome
    ) async -> RepairOutcome {
        let path = ChannelManager.canonicalRecordingPath(sourcePath)
        var outcome: RepairOutcome = .skipped("source file missing")

        for attemptNumber in 1...Self.maxAutomaticAttempts {
            await MainActor.run {
                MaintenanceTaskCenter.shared.markStarted(path: path, attempt: attemptNumber)
            }
            if Task.isCancelled || cancelRequestedPaths.contains(path) {
                outcome = .skipped("Cancelled by user")
                break
            }
            outcome = await attempt()

            if cancelRequestedPaths.contains(path) {
                outcome = .skipped("Cancelled by user")
                break
            }

            guard case .skipped(let reason) = outcome,
                  Self.isRetryableFailure(reason),
                  attemptNumber < Self.maxAutomaticAttempts,
                  FileManager.default.fileExists(atPath: path),
                  !Task.isCancelled else {
                break
            }

            let delaySeconds = attemptNumber * 2
            MaintenanceTaskCenter.post { $0.markRetrying(path: path, error: reason, delaySeconds: delaySeconds) }
            await FileLogger.shared.log(
                "[recording] mp4 finalization attempt \(attemptNumber) failed, retrying in \(delaySeconds)s: \(reason)",
                channel: channel,
                level: "WARN"
            )
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds) * 1_000_000_000)
            if Task.isCancelled { break }
        }

        let taskOutcome: MaintenanceTaskCenter.Outcome
        let wasCancelled = cancelRequestedPaths.contains(path)
        switch outcome {
        case .skipped(let reason) where wasCancelled:
            taskOutcome = .cancelled(reason)
        case .succeeded:
            taskOutcome = .succeeded
        case .skipped(let reason) where reason == "source file missing":
            taskOutcome = .skipped(reason)
        case .skipped(let reason):
            taskOutcome = .failed(reason)
        }
        MaintenanceTaskCenter.post { $0.finish(path: path, outcome: taskOutcome) }
        cancelRequestedPaths.remove(path)
        FinalizerProcessRegistry.shared.clearCancelled(path)
        return outcome
    }

    private func finalize(
        sourcePath: String,
        audioSourcePath: String? = nil,
        destinationPath: String,
        channel: String,
        preferRetimingOnFailure: Bool,
        audioDelaySeconds: Double? = nil
    ) async -> RepairOutcome {
        let sourceURL = URL(fileURLWithPath: ChannelManager.canonicalRecordingPath(sourcePath))
        let audioSourceURL = audioSourcePath.map { URL(fileURLWithPath: ChannelManager.canonicalRecordingPath($0)) }
        let destinationURL = URL(fileURLWithPath: ChannelManager.canonicalRecordingPath(destinationPath))
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            return .skipped("source file missing")
        }

        Self.cleanupStaleFinalizingTempFiles(for: sourceURL.path)

        let hasAudioSidecar = {
            guard let audioSourceURL else { return false }
            return FileManager.default.fileExists(atPath: audioSourceURL.path)
        }()

        let tempURL = sourceURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(sourceURL.deletingPathExtension().lastPathComponent)_finalizing_\(UUID().uuidString).mp4")

        do {
            await MainActor.run {
                MaintenanceTaskCenter.shared.setStage(path: sourceURL.path, "Reading source metadata")
            }
            let sourceAttributes = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
            let sourceMetrics = try await loadMediaMetrics(for: sourceURL)
            var finalizedWithRetiming = false
            let destinationMetrics: MediaMetrics

            do {
                try Task.checkCancellation()
                if cancelRequestedPaths.contains(sourceURL.path) { throw CancellationError() }
                MaintenanceTaskCenter.post { $0.setStage(path: sourceURL.path, "Exporting (stream copy)") }
                try await exportPassthrough(
                    sourceURL: sourceURL,
                    audioSourceURL: hasAudioSidecar ? audioSourceURL : nil,
                    destinationURL: tempURL
                )
                MaintenanceTaskCenter.post { $0.setStage(path: sourceURL.path, "Validating export") }
                let exportedMetrics = try await loadMediaMetrics(for: tempURL)
                try validateExport(source: sourceMetrics, exported: exportedMetrics)
                destinationMetrics = exportedMetrics
            } catch {
                try? FileManager.default.removeItem(at: tempURL)

                try Task.checkCancellation()
                if error is AsyncDeadlineExceeded { throw error }
                guard preferRetimingOnFailure else {
                    throw error
                }

                guard let ffmpegPath = resolveFFMPEGPath() else {
                    throw ChaturbateError.fileError("ffmpeg is required for retime fallback")
                }

                MaintenanceTaskCenter.post { $0.setStage(path: sourceURL.path, "Retiming with ffmpeg (fallback)") }
                let fps = await detectSourceFPS(for: sourceURL)
                try await retimeWithFFMPEG(
                    ffmpegPath: ffmpegPath,
                    sourceURL: sourceURL,
                    audioSourceURL: hasAudioSidecar ? audioSourceURL : nil,
                    destinationURL: tempURL,
                    fps: fps,
                    audioDelaySeconds: audioDelaySeconds
                )

                let retimedMetrics = try await loadMediaMetrics(for: tempURL)
                try validateExport(source: sourceMetrics, exported: retimedMetrics)
                destinationMetrics = retimedMetrics
                finalizedWithRetiming = true
            }

            try Task.checkCancellation()
            if cancelRequestedPaths.contains(sourceURL.path) { throw CancellationError() }
            if FileManager.default.fileExists(atPath: sourceURL.path) {
                try FileManager.default.removeItem(at: sourceURL)
            }
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)

            var preservedAttributes: [FileAttributeKey: Any] = [:]
            if let createdAt = sourceAttributes?[.creationDate] {
                preservedAttributes[.creationDate] = createdAt
            }
            if let modifiedAt = sourceAttributes?[.modificationDate] {
                preservedAttributes[.modificationDate] = modifiedAt
            }
            if !preservedAttributes.isEmpty {
                try? FileManager.default.setAttributes(preservedAttributes, ofItemAtPath: destinationURL.path)
            }

            if hasAudioSidecar, let audioSourceURL {
                try? FileManager.default.removeItem(at: audioSourceURL)
            }

            if finalizedWithRetiming {
                await FileLogger.shared.log(
                    "[recording] finalized mp4 via retime fallback (duration \(formatSeconds(destinationMetrics.durationSeconds)) size \(destinationMetrics.sizeBytes) bytes)",
                    channel: channel,
                    level: "WARN"
                )
            } else {
                await FileLogger.shared.log(
                    "[recording] finalized mp4 for fast open/seek (duration \(formatSeconds(destinationMetrics.durationSeconds)) size \(destinationMetrics.sizeBytes) bytes)",
                    channel: channel
                )
            }
            return .succeeded
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            await FileLogger.shared.log("[recording] mp4 finalization skipped: \(error.localizedDescription)", channel: channel, level: "WARN")
            MaintenanceTaskCenter.post { $0.appendLog(path: sourceURL.path, "Failed: \(error.localizedDescription)") }
            return .skipped(error.localizedDescription)
        }
    }

    private func finalizeWithForceRetime(
        sourcePath: String,
        destinationPath: String,
        channel: String,
        audioDelaySeconds: Double? = nil
    ) async -> RepairOutcome {
        let sourceURL = URL(fileURLWithPath: ChannelManager.canonicalRecordingPath(sourcePath))
        let destinationURL = URL(fileURLWithPath: ChannelManager.canonicalRecordingPath(destinationPath))
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            return .skipped("source file missing")
        }

        // Check for audio sidecar (same name with _audio.m4a suffix)
        let audioSidecarPath = sourcePath.replacingOccurrences(
            of: sourceURL.lastPathComponent,
            with: "\(sourceURL.deletingPathExtension().lastPathComponent)_audio.m4a"
        )
        let hasAudioSidecar = FileManager.default.fileExists(atPath: audioSidecarPath)

        let tempURL = sourceURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(sourceURL.deletingPathExtension().lastPathComponent)_audiosync_\(UUID().uuidString).mp4")

        do {
            await MainActor.run {
                MaintenanceTaskCenter.shared.setStage(path: sourceURL.path, "Reading source metadata")
            }
            let sourceAttributes = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
            let sourceMetrics = try await loadMediaMetrics(for: sourceURL)

            guard let ffmpegPath = resolveFFMPEGPath() else {
                return .skipped("ffmpeg is required for audio sync correction")
            }

            let fps = await detectSourceFPS(for: sourceURL)

            // If we have split audio, calculate tempo adjustment needed
            var audioTempoAdjustment: Double? = nil
            if hasAudioSidecar {
                let audioMetrics = try await loadMediaMetrics(for: URL(fileURLWithPath: audioSidecarPath))
                
                // Calculate tempo adjustment if durations differ by more than 50ms
                if let videoDuration = sourceMetrics.durationSeconds,
                   let audioDuration = audioMetrics.durationSeconds,
                   abs(videoDuration - audioDuration) > 0.05 {
                    audioTempoAdjustment = videoDuration / audioDuration
                    await FileLogger.shared.log(
                        "[recording] audio/video duration mismatch detected: video=\(String(format: "%.2f", videoDuration))s, audio=\(String(format: "%.2f", audioDuration))s, applying tempo adjustment=\(String(format: "%.4f", audioTempoAdjustment!))",
                        channel: channel
                    )
                }
            }

            let effectiveAudioDelay = audioDelaySeconds ?? 0
            if effectiveAudioDelay > 0 {
                await FileLogger.shared.log(
                    "[recording] applying detected audio delay during retime: \(String(format: "%.3f", effectiveAudioDelay))s",
                    channel: channel,
                    level: "WARN"
                )
            }

            try await retimeWithFFMPEG(
                ffmpegPath: ffmpegPath,
                sourceURL: sourceURL,
                audioSourceURL: hasAudioSidecar ? URL(fileURLWithPath: audioSidecarPath) : nil,
                destinationURL: tempURL,
                fps: fps,
                audioTempoAdjustment: audioTempoAdjustment,
                audioDelaySeconds: effectiveAudioDelay
            )

            let retimedMetrics = try await loadMediaMetrics(for: tempURL)
            try validateExport(source: sourceMetrics, exported: retimedMetrics)

            try Task.checkCancellation()
            if cancelRequestedPaths.contains(sourceURL.path) { throw CancellationError() }
            if FileManager.default.fileExists(atPath: sourceURL.path) {
                try FileManager.default.removeItem(at: sourceURL)
            }
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)

            var preservedAttributes: [FileAttributeKey: Any] = [:]
            if let createdAt = sourceAttributes?[.creationDate] {
                preservedAttributes[.creationDate] = createdAt
            }
            if let modifiedAt = sourceAttributes?[.modificationDate] {
                preservedAttributes[.modificationDate] = modifiedAt
            }
            if !preservedAttributes.isEmpty {
                try? FileManager.default.setAttributes(preservedAttributes, ofItemAtPath: destinationURL.path)
            }

            // Clean up audio sidecar if present
            if hasAudioSidecar, FileManager.default.fileExists(atPath: audioSidecarPath) {
                try? FileManager.default.removeItem(atPath: audioSidecarPath)
            }

            await FileLogger.shared.log(
                "[recording] finalized mp4 with audio sync correction (duration \(formatSeconds(retimedMetrics.durationSeconds)) size \(retimedMetrics.sizeBytes) bytes)",
                channel: channel,
                level: "WARN"
            )
            return .succeeded
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            await FileLogger.shared.log("[recording] audio sync correction failed: \(error.localizedDescription)", channel: channel, level: "WARN")
            return .skipped(error.localizedDescription)
        }
    }

    private func exportPassthrough(sourceURL: URL, audioSourceURL: URL? = nil, destinationURL: URL) async throws {
        if let ffmpegPath = resolveFFMPEGPath() {
            try await remuxWithFFMPEG(
                ffmpegPath: ffmpegPath,
                sourceURL: sourceURL,
                audioSourceURL: audioSourceURL,
                destinationURL: destinationURL
            )
            return
        }

        if audioSourceURL != nil {
            throw ChaturbateError.fileError("ffmpeg is required to mux split audio for fragmented MP4 recordings")
        }

        let asset = AVURLAsset(url: sourceURL)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw ChaturbateError.fileError("Could not create export session")
        }

        export.shouldOptimizeForNetworkUse = true
        do {
            try await export.export(to: destinationURL, as: .mp4)
        } catch {
            throw ChaturbateError.fileError(Self.describeAVFoundationError(error))
        }
    }

    private static func describeAVFoundationError(_ error: Error) -> String {
        let nsError = error as NSError
        var details = "AVFoundation export failed: \(nsError.localizedDescription)"

        if let failureReason = nsError.localizedFailureReason,
           !failureReason.isEmpty,
           failureReason != nsError.localizedDescription {
            details += " (\(failureReason))"
        }

        details += " [\(nsError.domain):\(nsError.code)]"

        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            details += "; underlying \(underlying.domain):\(underlying.code): \(underlying.localizedDescription)"
        }

        return details
    }

    private func remuxWithFFMPEG(ffmpegPath: String, sourceURL: URL, audioSourceURL: URL? = nil, destinationURL: URL) async throws {
        var arguments: [String] = [
            "-nostdin",
            "-progress", "pipe:1",
            "-nostats",
            "-hide_banner",
            "-loglevel", "error",
            "-y",
            "-i", sourceURL.path,
        ]

        if let audioSourceURL {
            arguments += [
                "-i", audioSourceURL.path,
                "-map", "0:v:0",
                "-map", "1:a:0?",
                "-c", "copy",
                "-shortest",
                "-movflags", "+faststart",
                destinationURL.path,
            ]
        } else {
            arguments += [
                "-map", "0",
                "-c", "copy",
                "-movflags", "+faststart",
                destinationURL.path,
            ]
        }

        let durationSeconds = try await loadMediaMetrics(for: sourceURL).durationSeconds
        MaintenanceTaskCenter.post { $0.setStage(path: sourceURL.path, "Remuxing (ffmpeg)") }
        let result = await runProcess(
            executablePath: ffmpegPath,
            arguments: arguments,
            sourcePath: sourceURL.path,
            progressDurationSeconds: durationSeconds
        )

        guard result.status == 0 else {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            let trimmed = details.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                throw ChaturbateError.fileError("ffmpeg remux failed with status \(result.status)")
            }
            throw ChaturbateError.fileError("ffmpeg remux failed: \(trimmed)")
        }
    }

    private func retimeWithFFMPEG(
        ffmpegPath: String,
        sourceURL: URL,
        audioSourceURL: URL? = nil,
        destinationURL: URL,
        fps: Double,
        audioTempoAdjustment: Double? = nil,
        audioDelaySeconds: Double? = nil
    ) async throws {
        let fpsText = String(format: "%.6f", fps)
        var arguments: [String] = [
            "-nostdin",
            "-progress", "pipe:1",
            "-nostats",
            "-hide_banner",
            "-loglevel", "error",
            "-y",
            "-i", sourceURL.path,
        ]

        if let audioSourceURL {
            arguments += ["-i", audioSourceURL.path]
        }

        let audioInputIndex = audioSourceURL == nil ? 0 : 1
        let hasAudio = await probeHasAudioStream(fileURL: audioSourceURL ?? sourceURL)

        arguments += [
            "-analyzeduration", "100M",
            "-probesize", "100M",
        ]

        if hasAudio {
            // Normalize both timelines to start at zero so retimed video does not
            // drift from copied/offset audio timestamps.
            // Repairing a file that is consistently late by ~0.5s requires an
            // explicit audio delay while regenerating timestamps; otherwise the
            // ffmpeg retime step leaves the audio effectively unchanged.
            let audioFilter = MP4Finalizer.buildRetimedAudioFilter(
                audioInputIndex: audioInputIndex,
                tempoAdjustment: audioTempoAdjustment,
                audioDelaySeconds: audioDelaySeconds
            )
            let filter = "[0:v:0]setpts=N/(\(fpsText)*TB),fps=\(fpsText),format=yuv420p[v];\(audioFilter)"
            arguments += [
                "-filter_complex", filter,
                "-map", "[v]",
                "-map", "[a]",
                "-c:v", "libx264",
                "-preset", "veryfast",
                "-crf", "20",
                "-c:a", "aac",
                "-b:a", "192k",
                "-ar", "48000",
                "-ac", "2",
                "-shortest",
                "-movflags", "+faststart",
                destinationURL.path,
            ]
        } else {
            arguments += [
                "-vf", "setpts=N/(\(fpsText)*TB),fps=\(fpsText),format=yuv420p",
                "-map", "0:v:0",
                "-c:v", "libx264",
                "-preset", "veryfast",
                "-crf", "20",
                "-movflags", "+faststart",
                destinationURL.path,
            ]
        }

        let durationSeconds = try await loadMediaMetrics(for: sourceURL).durationSeconds
        MaintenanceTaskCenter.post { $0.setStage(path: sourceURL.path, "Retiming (ffmpeg)") }
        let result = await runProcess(
            executablePath: ffmpegPath,
            arguments: arguments,
            sourcePath: sourceURL.path,
            progressDurationSeconds: durationSeconds
        )
        guard result.status == 0 else {
            let details = result.stderr.isEmpty ? result.stdout : result.stderr
            let trimmed = details.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                throw ChaturbateError.fileError("ffmpeg retime failed with status \(result.status)")
            }
            throw ChaturbateError.fileError("ffmpeg retime failed: \(trimmed)")
        }
    }

    private func probeHasAudioStream(fileURL: URL) async -> Bool {
        guard let ffprobePath = resolveFFProbePath() else { return false }
        let result = await runProcess(
            executablePath: ffprobePath,
            arguments: [
                "-v", "error",
                "-select_streams", "a:0",
                "-show_entries", "stream=index",
                "-of", "default=nokey=1:noprint_wrappers=1",
                fileURL.path,
            ],
            sourcePath: fileURL.path
        )

        guard result.status == 0 else { return false }
        return !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func loadMediaMetrics(for fileURL: URL) async throws -> MediaMetrics {
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0

        // Retries re-read the same unchanged source; reuse the result instead of hitting a slow volume again.
        let modifiedAt = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = "\(fileURL.path)|\(size)|\(modifiedAt)"
        if let cached = metricsCache[cacheKey] {
            return MediaMetrics(durationSeconds: cached, sizeBytes: size)
        }

        var lastError: Error?
        var timedOut = false

        // Slow or network volumes can take minutes to answer, so use one long deadline,
        // then fall back to ffprobe, which does not depend on AVFoundation's loader.
        for (index, deadline) in Self.mediaDurationTimeoutLadderSeconds.enumerated() {
            let asset = AVURLAsset(url: fileURL)
            do {
                let durationTime = try await withAsyncDeadline(
                    seconds: deadline,
                    cancelOperation: { asset.cancelLoading() }
                ) {
                    try await asset.load(.duration)
                }
                let rawDuration = CMTimeGetSeconds(durationTime)
                let duration = rawDuration.isFinite && rawDuration > 0 ? rawDuration : nil
                cacheMetrics(key: cacheKey, duration: duration)
                return MediaMetrics(durationSeconds: duration, sizeBytes: size)
            } catch is AsyncDeadlineExceeded {
                timedOut = true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                lastError = error
                try? await Task.sleep(nanoseconds: UInt64(index + 1) * 500_000_000)
            }
        }

        try Task.checkCancellation()
        if let probed = await probeDuration(fileURL: fileURL) {
            cacheMetrics(key: cacheKey, duration: probed)
            return MediaMetrics(durationSeconds: probed, sizeBytes: size)
        }

        if timedOut {
            throw AsyncDeadlineExceeded(seconds: Self.mediaDurationTimeoutLadderSeconds.reduce(0, +))
        }
        let error = lastError ?? ChaturbateError.fileError("Media duration could not be read")
        throw ChaturbateError.fileError(Self.describeAVFoundationError(error))
    }

    private var metricsCache: [String: Double] = [:]

    private func cacheMetrics(key: String, duration: Double?) {
        guard let duration else { return }
        if metricsCache.count >= 64 { metricsCache.removeAll() }
        metricsCache[key] = duration
    }

    private func probeDuration(fileURL: URL) async -> Double? {
        guard let ffprobePath = resolveFFProbePath() else { return nil }
        let result = await runProcess(
            executablePath: ffprobePath,
            arguments: [
                "-v", "error",
                "-show_entries", "format=duration",
                "-of", "default=nokey=1:noprint_wrappers=1",
                fileURL.path,
            ],
            sourcePath: fileURL.path
        )
        guard result.status == 0,
              let value = Double(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite, value > 0 else {
            return nil
        }
        return value
    }

    private func validateExport(source: MediaMetrics, exported: MediaMetrics) throws {
        guard exported.sizeBytes > 0 else {
            throw ChaturbateError.fileError("Finalized file is empty")
        }

        let durationRatio: Double? = {
            guard let sourceDuration = source.durationSeconds,
                  let exportedDuration = exported.durationSeconds,
                  sourceDuration > 0 else {
                return nil
            }
            return exportedDuration / sourceDuration
        }()

        // For short videos (<120s), allow more lenient duration ratio check to avoid
        // rejecting repairs of legitimately short clips that may suffer minor rounding
        // losses during timestamp regeneration. Allow either 85% ratio OR within 2.5s loss.
        let isShort = source.durationSeconds.map { $0 < 120 } ?? false
        let effectiveDurationThreshold = isShort ? 0.85 : Self.minDurationRetentionRatio

        // If the finalized file preserves the playable duration, prefer it even
        // when the container shrinks dramatically. Some fragmented originals are
        // heavily bloated yet still export cleanly to a much smaller MP4.
        if let durationRatio, durationRatio >= effectiveDurationThreshold {
            return
        }

        // For short videos, also allow if absolute duration loss is small (< 2.5s)
        if isShort, let sourceDuration = source.durationSeconds,
           let exportedDuration = exported.durationSeconds,
           sourceDuration > 0 {
            let durationLoss = sourceDuration - exportedDuration
            if durationLoss >= 0 && durationLoss < 2.5 {
                return
            }
        }

        if source.sizeBytes > 0 {
            let sizeRatio = Double(exported.sizeBytes) / Double(source.sizeBytes)
            if sizeRatio < Self.minFileSizeRetentionRatio {
                throw ChaturbateError.fileError("Finalized file too small (\(formatRatio(sizeRatio)); keeping original)")
            }
        }

        if let durationRatio {
            if durationRatio < effectiveDurationThreshold {
                throw ChaturbateError.fileError("Finalized duration too short (\(formatRatio(durationRatio)); keeping original)")
            }
        }
    }

    private func formatSeconds(_ seconds: Double?) -> String {
        guard let seconds else { return "unknown" }
        return String(format: "%.2fs", seconds)
    }

    private func formatRatio(_ ratio: Double) -> String {
        String(format: "%.1f%%", ratio * 100)
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let minutes = clamped / 60
        let secs = clamped % 60
        if minutes > 0 {
            return "\(minutes)m \(secs)s"
        }
        return "\(secs)s"
    }

    private func resolveFFMPEGPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
        ]

        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func resolveFFProbePath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffprobe",
            "/usr/local/bin/ffprobe",
            "/usr/bin/ffprobe",
        ]

        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func detectSourceFPS(for fileURL: URL) async -> Double {
        if let ffprobePath = resolveFFProbePath() {
            for probeArguments in [
                ["-select_streams", "v:0", "-show_entries", "stream=avg_frame_rate"],
                ["-select_streams", "v:0", "-show_entries", "stream=r_frame_rate"],
            ] {
                let result = await runProcess(
                    executablePath: ffprobePath,
                    arguments: ["-v", "error"] + probeArguments + ["-of", "default=nokey=1:noprint_wrappers=1", fileURL.path],
                    sourcePath: fileURL.path
                )
                if result.status == 0,
                   let raw = result.stdout.split(whereSeparator: \ .isNewline).first,
                   let parsed = parseFPS(String(raw)) {
                    return parsed
                }
            }
        }

        return 30.0
    }

    private func parseFPS(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let direct = Double(trimmed), direct.isFinite, direct > 0 {
            return direct
        }

        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let numerator = Double(parts[0]),
              let denominator = Double(parts[1]),
              denominator > 0 else {
            return nil
        }

        let fps = numerator / denominator
        guard fps.isFinite, fps > 0 else { return nil }
        return fps
    }

    private func runProcess(
        executablePath: String,
        arguments: [String],
        sourcePath: String? = nil,
        progressDurationSeconds: Double? = nil
    ) async -> ProcessResult {
        // Run process on utility queue with proper continuation resume on main thread
        // IMPORTANT: Must resume on main thread to maintain actor isolation invariants
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                if let sourcePath {
                    FinalizerProcessRegistry.shared.register(sourcePath: sourcePath, process: process)
                }
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let stdoutCollector = ProcessOutputCollector()
                let progressStateLock = NSLock()
                var lastProgressChangeAt = Date()
                var lastProgressFraction: Double = -1
                var lastOutputTimeMicroseconds: Double = -1
                var stalledWarningLogged = false
                var stalledTerminationStarted = false

                let progressWatchdog: DispatchSourceTimer? = sourcePath == nil
                    ? nil
                    : DispatchSource.makeTimerSource(queue: .global(qos: .utility))

                progressWatchdog?.schedule(deadline: .now() + 30, repeating: 30)
                progressWatchdog?.setEventHandler {
                    progressStateLock.lock()
                    let idleSeconds = Date().timeIntervalSince(lastProgressChangeAt)
                    let shouldWarn = idleSeconds >= 120 && !stalledWarningLogged
                    let shouldTerminate = idleSeconds >= 600 && !stalledTerminationStarted
                    if shouldWarn {
                        stalledWarningLogged = true
                    }
                    if shouldTerminate {
                        stalledTerminationStarted = true
                    }
                    progressStateLock.unlock()

                    if let sourcePath, shouldWarn {
                        MaintenanceTaskCenter.post {
                            $0.appendLog(path: sourcePath, "No progress reported for \(Int(idleSeconds))s")
                        }
                    }
                    if shouldTerminate {
                        if let sourcePath {
                            MaintenanceTaskCenter.post {
                                $0.appendLog(path: sourcePath, "Stopping remux after 10 minutes without progress")
                            }
                        }
                        process.terminate()
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                            guard process.isRunning else { return }
                            if let sourcePath {
                                MaintenanceTaskCenter.post {
                                    $0.appendLog(path: sourcePath, "ffmpeg did not exit; sending SIGKILL")
                                }
                            }
                            _ = Darwin.kill(process.processIdentifier, SIGKILL)
                        }
                    }
                }

                if let sourcePath {
                    stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                        let data = handle.availableData
                        guard !data.isEmpty else { return }
                        for line in stdoutCollector.append(data) {
                            guard let outputTime = FFmpegProgressParser.outputTimeMicroseconds(fromLine: line) else {
                                continue
                            }
                            progressStateLock.lock()
                            let didProgress = outputTime > lastOutputTimeMicroseconds
                            if didProgress {
                                lastOutputTimeMicroseconds = outputTime
                                lastProgressChangeAt = Date()
                                stalledWarningLogged = false
                                stalledTerminationStarted = false
                            }
                            progressStateLock.unlock()
                            if didProgress, let progressDurationSeconds,
                               let fraction = FFmpegProgressParser.fraction(
                                   fromLine: line,
                                   durationSeconds: progressDurationSeconds
                               ),
                               abs(fraction - lastProgressFraction) >= 0.001 {
                                lastProgressFraction = fraction
                                MaintenanceTaskCenter.post {
                                    $0.setProgress(path: sourcePath, fraction: fraction)
                                }
                            }
                        }
                    }
                }

                let stderrCollector = ProcessOutputCollector()
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if !data.isEmpty {
                        _ = stderrCollector.append(data)
                    }
                }

                let result: ProcessResult
                defer {
                    progressWatchdog?.cancel()
                }
                do {
                    // A cancel that landed between stages has no process to kill yet.
                    if let sourcePath, FinalizerProcessRegistry.shared.isCancelled(sourcePath) {
                        throw CancellationError()
                    }
                    try process.run()
                    progressWatchdog?.resume()
                    process.waitUntilExit()
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    let remainingStdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    _ = stdoutCollector.append(remainingStdout)
                    let remainingStderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    _ = stderrCollector.append(remainingStderr)

                    result = ProcessResult(
                        status: process.terminationStatus,
                        stdout: String(decoding: stdoutCollector.output, as: UTF8.self),
                        stderr: String(decoding: stderrCollector.output, as: UTF8.self)
                    )
                } catch {
                    result = ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription)
                }

                if let sourcePath {
                    FinalizerProcessRegistry.shared.unregister(sourcePath: sourcePath, process: process)
                }

                // Resume on main thread to preserve continuation safety and actor isolation
                DispatchQueue.main.async {
                    continuation.resume(returning: result)
                }
            }
        }
    }

    func cancelAll() async {
        let activeTaskSnapshot = Array(activeTasks.values)
        let activePathSnapshot = Array(activeJobs.keys)
        for path in activePathSnapshot {
            cancelRequestedPaths.insert(path)
            FinalizerProcessRegistry.shared.markCancelled(path)
        }
        for task in activeTasks.values {
            task.cancel()
        }

        let staleSources = Array(Set(activePathSnapshot).union(pendingJobs.map(\.sourcePath)))
        for source in staleSources {
            Self.cleanupStaleFinalizingTempFiles(for: source)
        }

        FinalizerProcessRegistry.shared.terminateAll(
            for: activePathSnapshot + pendingJobs.map(\.sourcePath),
            immediately: true
        )

        for job in pendingJobs {
            await job.onCompletion?(.skipped("Cancelled during app shutdown"))
            MaintenanceTaskCenter.post {
                $0.finish(path: job.sourcePath, outcome: .cancelled("Cancelled during app shutdown"))
            }
        }
        pendingJobs.removeAll(keepingCapacity: true)

        for task in activeTaskSnapshot {
            _ = await task.value
        }

        FinalizerProcessRegistry.shared.clear()
        activeTasks.removeAll(keepingCapacity: true)
        activelyProcessingPaths.removeAll(keepingCapacity: true)
        activeJobs.removeAll(keepingCapacity: true)
        cancelRequestedPaths.removeAll(keepingCapacity: true)
        for sourcePath in staleSources {
            inFlightPaths.remove(sourcePath)
        }
        resumeIdleWaitersIfNeeded()
        MaintenanceTaskCenter.post { $0.cancelActive(reason: "Cancelled") }
    }

    func cancel(path: String) async {
        let canonicalPath = ChannelManager.canonicalRecordingPath(path)
        cancelRequestedPaths.insert(canonicalPath)
        FinalizerProcessRegistry.shared.markCancelled(canonicalPath)

        if let pendingIndex = pendingJobs.firstIndex(where: { $0.sourcePath == canonicalPath }) {
            let job = pendingJobs.remove(at: pendingIndex)
            inFlightPaths.remove(canonicalPath)
            cancelRequestedPaths.remove(canonicalPath)
            FinalizerProcessRegistry.shared.clearCancelled(canonicalPath)
            Self.cleanupStaleFinalizingTempFiles(for: canonicalPath)
            await job.onCompletion?(.skipped("Cancelled by user"))
            MaintenanceTaskCenter.post {
                $0.finish(path: canonicalPath, outcome: .cancelled("Cancelled by user"))
            }
            startNextJobsIfPossible()
            resumeIdleWaitersIfNeeded()
            return
        }

        activeTasks[canonicalPath]?.cancel()
        FinalizerProcessRegistry.shared.terminateAll(for: canonicalPath)
        MaintenanceTaskCenter.post { $0.setStage(path: canonicalPath, "Cancelling") }
    }

    func waitUntilIdle() async {
        if inFlightPaths.isEmpty {
            return
        }

        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    private func startNextJobsIfPossible() {
        while activelyProcessingPaths.count < maxConcurrentFinalizations,
              !pendingJobs.isEmpty {
            let job = pendingJobs.removeFirst()
            activelyProcessingPaths.insert(job.sourcePath)
            activeJobs[job.sourcePath] = ActiveJob(
                sourcePath: job.sourcePath,
                destinationPath: job.destinationPath,
                channel: job.channel,
                startedAt: Date()
            )

            let task: Task<RepairOutcome, Never> = Task(priority: .utility) { [self] in
                let outcome = await runTrackedAttempts(sourcePath: job.sourcePath, channel: job.channel) {
                    await self.finalize(
                        sourcePath: job.sourcePath,
                        audioSourcePath: job.audioSourcePath,
                        destinationPath: job.destinationPath,
                        channel: job.channel,
                        preferRetimingOnFailure: job.preferRetimingOnFailure,
                        audioDelaySeconds: job.audioDelaySeconds
                    )
                }
                await job.onCompletion?(outcome)
                finishJob(sourcePath: job.sourcePath)
                return outcome
            }
            activeTasks[job.sourcePath] = task
        }
    }

    private func finishJob(sourcePath: String) {
        activelyProcessingPaths.remove(sourcePath)
        activeJobs.removeValue(forKey: sourcePath)
        activeTasks.removeValue(forKey: sourcePath)
        inFlightPaths.remove(sourcePath)
        startNextJobsIfPossible()
        resumeIdleWaitersIfNeeded()
    }

    private func resumeIdleWaitersIfNeeded() {
        guard inFlightPaths.isEmpty, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume(returning: ())
        }
    }
}

actor Channel {
    private struct BreakFrameVisionResult: Sendable {
        let hasPerson: Bool
    }

    private struct BreakScreenOCRResult: Sendable {
        let succeeded: Bool
        let matched: Bool
        let text: String
        let observationCount: Int
        let maximumConfidence: Float
        let usedAccurateFallback: Bool
        let failureDescription: String?
    }

    private static let workingFilePrefix = "cbdvr_inprogress_"

    static func buildRetimedAudioFilter(
        audioInputIndex: Int,
        tempoAdjustment: Double? = nil,
        audioDelaySeconds: Double? = nil
    ) -> String {
        MP4Finalizer.buildRetimedAudioFilter(
            audioInputIndex: audioInputIndex,
            tempoAdjustment: tempoAdjustment,
            audioDelaySeconds: audioDelaySeconds
        )
    }

    nonisolated static func cleanupStaleFinalizingTempFiles(for sourcePath: String) {
        MP4Finalizer.cleanupStaleFinalizingTempFiles(for: sourcePath)
    }

    private enum IngestContainerMode {
        case unknown
        case transportStream
        case fragmentedMP4
    }

    enum OfflineThumbnailBackfillResult: Sendable {
        case skipped
        case noVideoCandidate
        case generated
        case generationFailed
    }

    private static let pausedPreviewMinInterval: TimeInterval = 300
    private static let pausedPreviewBackoff = PausedPreviewBackoff()
    private static let pausedOnlineStickyDuration: TimeInterval = 60
    private static let degradedRecoveryWindowSeconds: TimeInterval = 60
    private static let pausedPreviewMaxSegmentBytes = 6 * 1024 * 1024
    private static let pausedPreviewFallbackMaxSegmentBytes = 24 * 1024 * 1024
    private static let recordingPreviewWindowSeconds: TimeInterval = 30
    private static let recordingPreviewMaxBytes = 12 * 1024 * 1024
    private static let waitingStatusCheckIntervalSeconds: TimeInterval = 30
    private static let waitingPreviewMinInterval: TimeInterval = 120
    private static let waitingOfflineConfirmAttempts: Int = 3
    private static let waitingTransientErrorThreshold: Int = 5  // Abort wait after too many transient errors
    private static let breakStaticMotionThreshold: Double = 0.003
    private static let breakLowMotionThreshold: Double = 0.015
    private static let breakAnalysisImageSize: Int = 64
    private static let breakScreenSignatureWidth: Int = 48
    private static let breakScreenSignatureHeight: Int = 27
    private static let breakScreenMatchThreshold: Double = 0.065
    private static let breakScreenRequiredMatches: Int = 2
    private static let noPersonOfflineCarryWindowSeconds: TimeInterval = 600
    private static let noPersonThenStaticConfirmSeconds: TimeInterval = 45
    private static let mp4Finalizer = MP4Finalizer.shared
    private static let segmentTimelineMismatchMinClaimedSeconds: Double = 120
    private static let segmentTimelineMismatchMaxRatio: Double = 2.0
    private static let segmentTimelineMismatchRequiredEvents: Int = 3
    private static let fmp4ForwardDecodeJumpThresholdSeconds: Double = 45
    // A jump caused by skipped segments spans the previous segment plus the skipped gap.
    /// Seconds without a new segment before a stalled session re-checks channel status.
    private static let stallHealThresholdSeconds: Double = 20
    /// In-place heal attempts allowed per stall burst before the session ends and splits.
    private static let maxStallHealAttempts = 3
    /// Quiet time after a heal that resets the attempt budget.
    private static let stallHealBudgetResetSeconds: Double = 60
    private static let privateOfflineGraceSeconds: Double = 300
    private static let privateOfflineRecheckSeconds: Double = 15
    private static let minRolloverFragmentDurationSeconds: Double = 8.0
    private static let minRolloverFragmentSizeBytes = 256 * 1024
    private static let maxAudioLeadSeconds: Double = 0.75
    private static let maxConsecutiveAudioDeferrals = 3
    private static let activeRecordingTransientFailureWindowSeconds: TimeInterval = 25
    private static let activeRecordingTransientFailureThreshold: Int = 6

    private struct PreviewSegmentChunk {
        let data: Data
        let duration: Double
    }

    private struct ThumbnailGenerationResult {
        let success: Bool
        let breakDetected: Bool
    }

    private(set) var config: ChannelConfig
    private let onRecordingFinalized: (@Sendable (String) -> Void)?
    private let onBreakScreenTemplateChanged: (@Sendable () -> Void)?
    private(set) var isOnline: Bool = false
    private(set) var isPrivate: Bool = false
    private(set) var isAway: Bool = false
    private(set) var isHidden: Bool = false
    private(set) var streamedAt: Date?
    private(set) var duration: Double = 0 // seconds
    private(set) var filesize: Int = 0 // bytes
    private(set) var sequence: Int = 0
    private(set) var sessionDurationSeconds: TimeInterval = 0 // seconds since session started
    private(set) var sessionFilesizeBytes: Int = 0 // bytes written in current online session
    private(set) var isPausedBySessionLimit: Bool = false
    private(set) var logs: [String] = []
    private(set) var currentFilename: String?
    private(set) var pendingFilenameBase: String?
    private(set) var thumbnailPath: String?
    private(set) var liveStreamURL: String?
    private(set) var isChecking: Bool = false
    private(set) var isWaitingForRecordingSlot: Bool = false
    private(set) var isInvalid: Bool
    private(set) var invalidReason: ChannelInvalidReason?
    
    private var currentFile: FileHandle?
    private var currentWorkingFilename: String?
    private var monitoringTask: Task<Void, Never>?
    private var waitingForSlotStatusTask: Task<Void, Never>?
    private var pendingFinalizationSetupTasks: [UUID: Task<Void, Never>] = [:]
    private var client: ChaturbateClient
    private var mediaHTTPClient: HTTPClient
    private var appConfig: AppConfig
    private var previousOnlineState: Bool = false
    private var onlineSinceAt: Int64?
    private var lastThumbnailTime: Date = Date.distantPast
    private var lastPausedPreviewTime: Date = Date.distantPast
    private var lastWaitingPreviewTime: Date = Date.distantPast
    private var isRefreshingPausedPreview: Bool = false
    private var isRefreshingWaitingPreview: Bool = false
    private var waitingOfflineProbeFailures: Int = 0
    private var waitingTransientErrorCount: Int = 0  // Track non-offline errors while waiting for slot
    private var playbackOfflineProbeFailures: Int = 0
    private var pausedOnlineStickyUntil: Date?
    private var recentPreviewSegments: [PreviewSegmentChunk] = []
    private var recentPreviewDuration: Double = 0
    private var recentPreviewBytes: Int = 0
    private var recordingPreviewTempPath: String?
    private var activeInitSegmentURI: String?
    private var activeInitSegmentData: Data?
    private var activeAudioPlaylistURL: String?
    private var activeAudioInitSegmentURI: String?
    private var activeAudioInitSegmentData: Data?
    private var activeFragmentTimescale: UInt32?
    private var ingestContainerMode: IngestContainerMode = .unknown
    private var currentFileDecodeTimeOffset: UInt64?
    private var currentAudioFile: FileHandle?
    private var currentAudioWorkingFilename: String?
    private var currentAudioFilesize: Int = 0
    private var currentAudioDuration: Double = 0
    private var previousRawSegmentDecodeStartTime: UInt64?
    private var previousSegmentDecodeStartTime: UInt64?
    private var cumulativeClaimedSegmentDuration: Double = 0
    private var cumulativeObservedSegmentDuration: Double = 0
    private var segmentTimelineMismatchEvents: Int = 0
    private var consecutiveUnobservedFragmentTimings: Int = 0
    private var pendingTimestampDiscontinuity: Bool = false
    private var pendingSkippedMediaSeconds: Double = 0
    // Video segments skipped as gaps leave a hole in the video timeline. The matching audio
    // must be dropped too, or audio runs behind video for the rest of the file.
    private var audioDropBudgetSeconds: Double = 0
    private var skippedVideoSecondsInFile: Double = 0
    private var droppedAudioSecondsInFile: Double = 0
    private var sessionStartedAt: Date? // tracks session start for session duration limits
    private var lastPreviewFailureLogAt: Date = Date.distantPast
    private var cloudflareBlockCount: Int = 0
    private var segmentRetryCount: Int = 0
    private var consecutiveSegmentFailures: Int = 0
    private var lastSegmentFailureAt: Date?
    private var timelineMismatchCount: Int = 0
    private var lastTimelineMismatchAt: Date?
    private var degradedRecoveryStartedAt: Date?
    private var lastBreakAnalysisAt: Date?
    private var lastBreakLumaFrame: [UInt8]?
    private var latestPersonDetected: Bool?
    private var lastPersonSeenAt: Date?
    private var activeRecordingTransientFailureCount: Int = 0
    private var activeRecordingTransientFailureStartedAt: Date?
    private var isNoPersonLikely: Bool = false
    private var noPersonSince: Date?
    private var lastRawPersonDetection: Bool?
    private var noPersonStreakSeconds: TimeInterval = 0
    private var noPersonCarryExpiryAt: Date?
    private var noPersonEvidenceExpiryAt: Date?
    private var activePersonMotionSeconds: TimeInterval = 0
    private var breakRecoveryPersonSamples: Int = 0
    private let visionWorkID = UUID()
    private let ocrWorkID = UUID()
    private var lastVisionFailureLogAt: Date = .distantPast
    private var visionBackoffUntil: Date = .distantPast
    private var breakScreenOCRMatches = BreakScreenOCRMatchTracker()
    private var breakScreenOCRTask: Task<Void, Never>?
    private var breakScreenOCRGeneration: UInt64 = 0
    private var isBreakScreenOCRRunning: Bool = false
    private var lastBreakScreenOCRAttemptAt: Date = .distantPast
    private var breakScreenOCRConsecutiveFailures: Int = 0
    private var breakScreenOCRCircuitOpenUntil: Date = .distantPast
    private var lastOCRFailureLogAt: Date = .distantPast
    private var breakScreenVisualSamples: Int = 0
    private var breakEnforced: Bool = false
    private var breakEnforcedAt: Date?
    private var manualBreakOverrideActive: Bool = false
    private var staticFrameStreakSeconds: TimeInterval = 0
    private var noPersonNoMotionStreakSeconds: TimeInterval = 0
    private var pendingBreakOfflineReason: String?
    private let requestCoordinator: RequestCoordinator
    private let recordingRequestCoordinator: RequestCoordinator
    private let recordingCoordinator: RecordingCoordinator
    private let manualRecordingSlotManager: ManualRecordingSlotManager
    private let recordingLedger: RecordingLedger
    private var activeRecordingID: Int64?
    /// Final and working paths of the file currently being written; repair must never touch these.
    private var registeredLivePaths: [String] = []

    private var activeRecordingStartedAt: Date?
    private var activeRecordingFirstPersonDetectedAt: Date?
    private var currentRecordingTimingSuspect: Bool = false
    private var currentRecordingTimingIssueReasons: Set<String> = []
    private var lastRecordingProgressPersistAt: Date = .distantPast
    private var lastStorageCapacityCheckAt: Date = .distantPast
    private var isFirstCheck: Bool = true
    private var isInGlobalRecordingPauseMode: Bool = false
    
    // Audio/video sync diagnostics
    private var audioVideoSyncDriftDetections: Int = 0 // Count of times audio lead exceeded threshold
    private var audioVideoSyncSkippedSegments: Int = 0 // Audio segments skipped due to lead
    private var maxAudioLeadObserved: Double = 0 // Maximum audio lead observed during session
    private var lastSyncDiagnosticLogAt: Date = .distantPast
    
    // Session-level recording control: blocks this channel from recording until offline + back online,
    // regardless of isPaused/auto-record setting. Used to stop current recording while preserving auto-record state.
    private var shouldBlockRecordingThisSession: Bool = false
    
    // Temporary slot management for manual "Record Now" requests
    private var isUsingTemporarySlot: Bool = false
    private var manualRecordingSlotID: UUID?
    private var isManualRecordingRequest: Bool = false
    private var recordingOfflineConfirmation = RecordingOfflineConfirmation()
    private var singlePassProcess: Process?
    private var singlePassPreviewPath: String?
    private var singlePassRecordLogPath: String?
    private var singlePassRelay: LocalHLSRelay?
    
    init(
        config: ChannelConfig,
        appConfig: AppConfig,
        requestCoordinator: RequestCoordinator,
        recordingRequestCoordinator: RequestCoordinator,
        recordingCoordinator: RecordingCoordinator,
        manualRecordingSlotManager: ManualRecordingSlotManager,
        recordingLedger: RecordingLedger,
        onRecordingFinalized: (@Sendable (String) -> Void)? = nil,
        onBreakScreenTemplateChanged: (@Sendable () -> Void)? = nil
    ) {
        self.config = config
        self.onRecordingFinalized = onRecordingFinalized
        self.onBreakScreenTemplateChanged = onBreakScreenTemplateChanged
        self.appConfig = appConfig
        self.client = ChaturbateClient(config: appConfig)
        self.mediaHTTPClient = HTTPClient(config: appConfig)
        self.requestCoordinator = requestCoordinator
        self.recordingRequestCoordinator = recordingRequestCoordinator
        self.recordingCoordinator = recordingCoordinator
        self.manualRecordingSlotManager = manualRecordingSlotManager
        self.recordingLedger = recordingLedger
        self.isInvalid = config.isInvalid
        self.invalidReason = config.invalidReason
        
        // Load existing thumbnail if available
        self.thumbnailPath = Self.findExistingThumbnail(username: config.username)
    }

    func updateAppConfig(_ newAppConfig: AppConfig) {
        appConfig = newAppConfig
        lastStorageCapacityCheckAt = .distantPast
        client = ChaturbateClient(config: newAppConfig)
        mediaHTTPClient = HTTPClient(config: newAppConfig)
    }

    func replaceRecordingHistoryPath(oldPath: String, newPath: String) {
        let normalizedOldPath = ChannelManager.canonicalRecordingPath(oldPath)
        let normalizedNewPath = ChannelManager.canonicalRecordingPath(newPath)
        config.recordingHistory = config.recordingHistory.map {
            ChannelManager.canonicalRecordingPath($0) == normalizedOldPath ? normalizedNewPath : $0
        }
    }
    
    private nonisolated static func findExistingThumbnail(username: String) -> String? {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let thumbnailsDir = appSupport.appendingPathComponent("ChaturbateDVR").appendingPathComponent("thumbnails")
        let expectedPath = thumbnailsDir.appendingPathComponent("\(username)_thumb.jpg").path
        
        if FileManager.default.fileExists(atPath: expectedPath) {
            return expectedPath
        }
        return nil
    }
    
    func pause() {
        let wasOnline = isOnline
        clearActiveRecordingTransientFailureState()
        config.isAutoRecordEnabled = false
        shouldBlockRecordingThisSession = false
        isPausedBySessionLimit = false
        isManualRecordingRequest = false
        pausedOnlineStickyUntil = wasOnline ? Date().addingTimeInterval(Self.pausedOnlineStickyDuration) : nil
        resetBreakDetectionState()
        clearDegradedState()
        monitoringTask?.cancel()
        monitoringTask = nil
        endWaitingForSlotMonitoring()
        closeCurrentFile(resetStats: true)
        clearRecordingPreviewState(removeTempFile: true)
        if wasOnline {
            addLog("Auto-record disabled (kept as paused-online for up to 1 minute)")
        } else {
            addLog("Auto-record disabled")
        }

    }

    func enterOfflineMode() {
        clearActiveRecordingTransientFailureState()
        pausedOnlineStickyUntil = nil
        isManualRecordingRequest = false
        isChecking = false
        monitoringTask?.cancel()
        monitoringTask = nil
        waitingForSlotStatusTask?.cancel()
        waitingForSlotStatusTask = nil
        endWaitingForSlotMonitoring()
        closeCurrentFile(resetStats: true)
        clearRecordingPreviewState(removeTempFile: true)
        markOfflineAndClearDegradedState()
        liveStreamURL = nil
        addLog("Offline Mode enabled; network monitoring and recording stopped")
    }
    
    func pauseForSessionLimit(reason: String) {
        let wasOnline = isOnline
        clearActiveRecordingTransientFailureState()
        config.isAutoRecordEnabled = false
        shouldBlockRecordingThisSession = false
        isPausedBySessionLimit = true
        isManualRecordingRequest = false
        pausedOnlineStickyUntil = wasOnline ? Date().addingTimeInterval(Self.pausedOnlineStickyDuration) : nil
        resetBreakDetectionState()
        clearDegradedState()
        monitoringTask?.cancel()
        monitoringTask = nil
        endWaitingForSlotMonitoring()
        closeCurrentFile(resetStats: true)
        clearRecordingPreviewState(removeTempFile: true)
        addLog("Session limit reached (\(reason)). Auto-record paused until channel goes offline and comes back online.")
    }
    
    func resume() {
        guard !appConfig.offlineMode, !isInvalid else {
            if isInvalid {
                addLog("Auto-record start skipped for invalid/banned channel")
                return
            }
            enterOfflineMode()
            return
        }
        clearActiveRecordingTransientFailureState()
        config.isAutoRecordEnabled = true
        shouldBlockRecordingThisSession = false
        isPausedBySessionLimit = false
        pausedOnlineStickyUntil = nil
        sessionDurationSeconds = 0
        sessionFilesizeBytes = 0
        sessionStartedAt = nil
        guard monitoringTask == nil else { return }
        
        monitoringTask = Task {
            await monitor()
        }
        addLog("Auto-record enabled")
    }
    
    /// Request manual recording: starts recording immediately for this session without changing auto-record setting.
    /// If already recording or session is blocked, attempts to proceed anyway.
    func requestManualRecording() {
        guard !appConfig.offlineMode else {
            addLog("Manual recording unavailable in Offline Mode")
            return
        }
        guard !isInvalid else {
            addLog("Manual recording unavailable for invalid/banned channel; refresh manually to recheck")
            return
        }
        clearActiveRecordingTransientFailureState()
        shouldBlockRecordingThisSession = false
        isManualRecordingRequest = true
        isPausedBySessionLimit = false
        pausedOnlineStickyUntil = nil
        
        // If monitoring task is already running, cancel it and restart to immediately
        // evaluate the new manual recording request
        if let existing = monitoringTask {
            existing.cancel()
            monitoringTask = Task {
                await monitor()
            }
            addLog("Manual recording requested (restarted monitor)")
            return
        }
        
        monitoringTask = Task {
            await monitor()
        }
        addLog("Manual recording requested")
    }
    
    /// Toggle auto-record setting for this channel (independent of manual recording state)
    func toggleAutoRecord() {
        config.isAutoRecordEnabled = !config.isAutoRecordEnabled
        let state = config.isAutoRecordEnabled ? "enabled" : "disabled"
        addLog("Auto-record \(state)")
        
        if config.isAutoRecordEnabled && !appConfig.offlineMode && monitoringTask == nil {
            // Start monitoring if auto-record just got enabled and we're not already monitoring
            monitoringTask = Task {
                await monitor()
            }
        } else if !config.isAutoRecordEnabled {
            // Stop the monitor so it can't keep marking the channel offline with auto-record off
            let wasOnline = isOnline
            pausedOnlineStickyUntil = wasOnline ? Date().addingTimeInterval(Self.pausedOnlineStickyDuration) : nil
            monitoringTask?.cancel()
            monitoringTask = nil
        }
    }
    
    /// Manually refresh the channel's online status (non-blocking check)
    func refreshChannelStatus() {
        Task {
            do {
                let stream = try await withRequestSlot(priority: .low) {
                    try await client.getStream(username: config.username)
                }
                markChannelValid()
                markChannelOnlineNow()
                liveStreamURL = stream.hlsSource
                addLog("Manual status check: channel is online")
            } catch let cbError as ChaturbateError {
                switch cbError {
                case .invalidChannel:
                    markChannelInvalid(reason: .notFound)
                    addLog("Manual status check: \(cbError.localizedDescription)")
                case .channelBanned:
                    markChannelInvalid(reason: .banned)
                    addLog("Manual status check: \(cbError.localizedDescription)")
                case .channelOffline:
                    markChannelOffline()
                    liveStreamURL = nil
                    addLog("Manual status check: channel is offline")
                case .privateStream:
                    markChannelValid()
                    markChannelPrivate()
                    addLog("Manual status check: channel is private")
                case .channelAway:
                    markChannelValid()
                    markChannelAway()
                    addLog("Manual status check: performer is away")
                case .channelHidden:
                    markChannelValid()
                    markChannelHidden()
                    addLog("Manual status check: channel is hidden")
                default:
                    addLog("Manual status check: error - \(cbError.localizedDescription)")
                }
            } catch {
                addLog("Manual status check: error - \(error.localizedDescription)")
            }
        }
    }
    
    /// Stop recording this session: blocks recording for the current session without changing auto-record setting.
    /// Recording will resume automatically when the channel goes offline and comes back online.
    func stopRecordingThisSession() {
        if !isOnline || currentFile == nil {
            addLog("Stop recording: not currently recording")
            return
        }
        
        shouldBlockRecordingThisSession = true
        isManualRecordingRequest = false
        
        // Clean up manual recording state
        if isUsingTemporarySlot {
            if let slotID = manualRecordingSlotID {
                Task {
                    await self.manualRecordingSlotManager.releaseSlot(slotID: slotID)
                }
                manualRecordingSlotID = nil
            }
            isUsingTemporarySlot = false
        }
        
        closeCurrentFile(resetStats: false) // keep the file, just stop
        addLog("Stopped recording (will resume auto-record when channel goes offline and back online)")
    }
    
    func stopForDeletion() {
        clearActiveRecordingTransientFailureState()
        config.isAutoRecordEnabled = false
        shouldBlockRecordingThisSession = false
        pausedOnlineStickyUntil = nil
        resetBreakDetectionState()
        monitoringTask?.cancel()
        monitoringTask = nil
        endWaitingForSlotMonitoring()
        markChannelOffline()
        closeCurrentFile(resetStats: true)
        clearRecordingPreviewState(removeTempFile: true)
        cleanupThumbnail()
        addLog("Channel deleted")
    }

    func shutdownForTermination() async {
        pausedOnlineStickyUntil = nil
        resetBreakDetectionState()
        let task = monitoringTask
        task?.cancel()
        monitoringTask = nil
        endWaitingForSlotMonitoring()
        await stopSinglePassProcesses()
        await task?.value
        markChannelOffline()
        closeCurrentFile(resetStats: true)
        clearRecordingPreviewState(removeTempFile: true)
        let setupTasks = Array(pendingFinalizationSetupTasks.values)
        for task in setupTasks {
            await task.value
        }
        pendingFinalizationSetupTasks.removeAll(keepingCapacity: true)
    }

    static func waitForMP4FinalizationToComplete() async {
        await Task.yield()
        await mp4Finalizer.waitUntilIdle()
    }

    static func cancelPendingFinalizationsForTermination() async {
        await mp4Finalizer.cancelAll()
    }

    static func terminationProgressStatus() async -> TerminationProgressStatus {
        await mp4Finalizer.terminationProgressStatus()
    }

    static func activelyFinalizingPaths() async -> Set<String> {
        await mp4Finalizer.activelyFinalizingPaths()
    }

    static func updateMaxConcurrentFinalizations(_ maxConcurrentFinalizations: Int) async {
        await mp4Finalizer.updateMaxConcurrentFinalizations(maxConcurrentFinalizations)
    }

    static func enqueueExistingMP4Repair(path: String, channel: String) async {
        await mp4Finalizer.enqueue(
            sourcePath: path,
            destinationPath: path,
            channel: channel,
            preferRetimingOnFailure: true
        )
    }

    static func enqueueExistingMP4Finalization(
        sourcePath: String,
        destinationPath: String,
        channel: String
    ) async {
        await mp4Finalizer.enqueue(
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            channel: channel
        )
    }

    static func repairExistingMP4(path: String, channel: String) async -> String? {
        let outcome = await mp4Finalizer.repair(path: path, channel: channel)
        switch outcome {
        case .succeeded:
            return nil
        case .skipped(let reason):
            return reason
        }
    }

    static func repairExistingAudioSync(path: String, channel: String) async -> String? {
        let outcome = await mp4Finalizer.repairAudioSync(path: path, channel: channel)
        switch outcome {
        case .succeeded:
            return nil
        case .skipped(let reason):
            return reason
        }
    }
    
    func updateConfig(_ newConfig: ChannelConfig) {
        let wasRecording = config.isAutoRecordEnabled && isOnline
        let previous = config
        
        // Update config fields (keep username as identifier)
        config.outputDirectory = newConfig.outputDirectory
        config.framerate = newConfig.framerate
        config.resolution = newConfig.resolution
        config.pattern = newConfig.pattern
        config.maxDuration = newConfig.maxDuration
        config.maxFilesize = newConfig.maxFilesize
        config.maxSessionDuration = newConfig.maxSessionDuration
        config.maxSessionFilesize = newConfig.maxSessionFilesize
        config.bioMetadata = newConfig.bioMetadata
        config.aliases = newConfig.aliases
        config.breakScreenTemplate = newConfig.breakScreenTemplate
        config.isFavorite = newConfig.isFavorite
        
        // Metadata refreshes call this with unchanged values; only log real changes while recording.
        let changed = previous.outputDirectory != config.outputDirectory
            || previous.framerate != config.framerate
            || previous.resolution != config.resolution
            || previous.pattern != config.pattern
            || previous.maxDuration != config.maxDuration
            || previous.maxFilesize != config.maxFilesize
            || previous.maxSessionDuration != config.maxSessionDuration
            || previous.maxSessionFilesize != config.maxSessionFilesize
            || previous.bioMetadata != config.bioMetadata
            || previous.aliases != config.aliases
            || previous.breakScreenTemplate != config.breakScreenTemplate
            || previous.isFavorite != config.isFavorite
        if wasRecording && changed {
            addLog("Settings updated - changes will apply to next recording session")
        }

        if previous.isAutoRecordEnabled != newConfig.isAutoRecordEnabled {
            if newConfig.isAutoRecordEnabled {
                resume()
            } else {
                pause()
            }
        }
    }

    /// Absorbs another channel's identity after a merge. Files stay where they are; history paths are kept so they remain listed.
    func absorbMergedChannel(aliases: [String], recordingHistory paths: [String]) {
        config.aliases = ChannelConfig.normalizeAliases(aliases, excluding: config.username)
        let existing = Set(config.recordingHistory)
        config.recordingHistory += paths.filter { !existing.contains($0) }
        if config.recordingHistory.count > 200 {
            config.recordingHistory.removeFirst(config.recordingHistory.count - 200)
        }
        addLog("Merged channel history and aliases")
    }

    func renameUsername(to newUsername: String) {
        let oldUsername = config.username
        guard !newUsername.isEmpty, newUsername != oldUsername else { return }

        config.username = newUsername

        if let oldPath = thumbnailPath,
           FileManager.default.fileExists(atPath: oldPath) {
            let newPath = (oldPath as NSString)
                .deletingLastPathComponent + "/\(newUsername)_thumb.jpg"
            do {
                // Replace any stale thumbnail for the new username.
                if FileManager.default.fileExists(atPath: newPath) {
                    try FileManager.default.removeItem(atPath: newPath)
                }
                try FileManager.default.moveItem(atPath: oldPath, toPath: newPath)
                thumbnailPath = newPath
            } catch {
                addLog("Could not rename thumbnail file during channel rename")
            }
        }

        addLog("Channel renamed from \(oldUsername) to \(newUsername)")
    }
    
    func setManualBreakOverrideEnabled(_ enabled: Bool) {
        manualBreakOverrideActive = enabled
        if enabled {
            let reason = "Manual break override: channel marked as on break"
            breakEnforced = true
            breakEnforcedAt = Date()
            pendingBreakOfflineReason = reason
            lastBreakAnalysisAt = nil
            lastBreakLumaFrame = nil
            addLog(reason)
        } else {
            addLog("Manual break override cleared")
            breakEnforced = false
            breakEnforcedAt = nil
            pendingBreakOfflineReason = nil
            lastBreakAnalysisAt = nil
            lastBreakLumaFrame = nil
        }
    }

    func getInfo() -> ChannelInfo {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd hh:mm a"
        let waitingBecauseGlobalPause = isInGlobalRecordingPauseMode
            && !appConfig.recordingEnabled
            && isOnline
            && config.isAutoRecordEnabled
            && !isManualRecordingRequest
        let effectiveWaitingForSlot = (isWaitingForRecordingSlot || waitingBecauseGlobalPause) && (config.isAutoRecordEnabled || isManualRecordingRequest) && !shouldBlockRecordingThisSession
        
        return ChannelInfo(
            isOnline: isOnline,
            isPrivate: isPrivate,
            isAway: isAway,
            isHidden: isHidden,
            isAutoRecordEnabled: config.isAutoRecordEnabled,
            isFavorite: config.isFavorite,
            isRecordingSessionBlocked: shouldBlockRecordingThisSession,
            isPausedBySessionLimit: isPausedBySessionLimit,
            isActivelyRecording: currentFile != nil || activeRecordingID != nil,
            isManualRecording: isManualRecordingRequest && (currentFile != nil || activeRecordingID != nil),
            username: config.username,
            duration: formatDuration(duration),
            filesize: formatFilesize(filesize),
            filename: currentFilename,
            streamedAt: streamedAt.map { formatter.string(from: $0) },
            lastOnlineAt: config.lastOnlineAt.map { formatter.string(from: Date(timeIntervalSince1970: TimeInterval($0))) },
            lastOnlineAtUnix: config.lastOnlineAt,
            onlineSinceAt: onlineSinceAt.map { formatter.string(from: Date(timeIntervalSince1970: TimeInterval($0))) },
            onlineSinceAtUnix: onlineSinceAt,
            recordings: config.recordingHistory,
            recordingsDirectory: recordingsDirectoryPath(),
            maxDuration: formatDuration(Double(config.maxDuration * 60)),
            maxFilesize: formatFilesize(config.maxFilesize * 1024 * 1024),
            createdAt: config.createdAt,
            logs: Array(logs.suffix(100)),
            thumbnailPath: thumbnailPath,
            liveStreamURL: isOnline ? liveStreamURL : nil,
            isChecking: isChecking,
            isWaitingForRecordingSlot: effectiveWaitingForSlot,
            isInvalid: isInvalid,
            invalidReason: invalidReason,
            cloudflareBlockCount: cloudflareBlockCount,
            isPersonDetected: latestPersonDetected,
            isNoPersonDetected: isNoPersonLikely,
            noPersonDurationSeconds: max(0, Int(noPersonStreakSeconds.rounded())),
            segmentRetryCount: segmentRetryCount,
            consecutiveSegmentFailures: consecutiveSegmentFailures,
            lastSegmentFailureAt: lastSegmentFailureAt.map { formatter.string(from: $0) },
            timelineMismatchCount: timelineMismatchCount,
            lastTimelineMismatchAt: lastTimelineMismatchAt.map { formatter.string(from: $0) },
            bioMetadata: config.bioMetadata,
            globalRecordingEnabled: appConfig.recordingEnabled,
            isManualBreakOverrideActive: manualBreakOverrideActive
        )
    }

    func checkAndResetOnlineTransition() -> Bool {
        let wasJustOnline = !previousOnlineState && isOnline
        previousOnlineState = isOnline
        return wasJustOnline
    }

    func backfillOfflineThumbnailIfNeeded() async -> OfflineThumbnailBackfillResult {
        // Only skip if we already have a successful thumbnail
        guard thumbnailPath == nil,
                            !isOnline else {
            return .skipped
        }

        // Keep retrying until successful; don't give up after first failure
        return await generateThumbnailFromExistingVideoIfNeeded()
    }

    func refreshPausedOnlineStatus(bypassRateLimit: Bool = false) async {
        guard !config.isAutoRecordEnabled,
              !isManualRecordingRequest,
              !isChecking,
              !isInvalid else {
            return
        }

        let wasOnline = isOnline
        isChecking = true

        // Startup/import sweeps can bypass the shared request pool.
        if !bypassRateLimit {
            await requestCoordinator.acquireSlot(priority: .normal)
        }
        if Task.isCancelled || config.isAutoRecordEnabled || isManualRecordingRequest {
            if !bypassRateLimit {
                await requestCoordinator.releaseSlot()
            }
            isChecking = false
            return
        }

        do {
            let stream = try await client.getStream(
                username: config.username,
                allowHTMLFallback: false
            )
            liveStreamURL = stream.hlsSource
            isChecking = false
            if !bypassRateLimit {
                await requestCoordinator.releaseSlot()
            }
            guard !Task.isCancelled, !config.isAutoRecordEnabled, !isManualRecordingRequest else { return }

            markChannelValid()
            markChannelOnlineNow()

            // Keep paused previews as low-priority, best-effort work.
            // Refreshes are heavily throttled inside the helper.
            if !bypassRateLimit {
                schedulePausedPreviewRefresh(hlsSource: stream.hlsSource)
            }

            if !wasOnline {
                addLog("Background check: channel is now online")
            }
        } catch {
            isChecking = false
            if !bypassRateLimit {
                await requestCoordinator.releaseSlot()
            }
            guard !Task.isCancelled, !config.isAutoRecordEnabled, !isManualRecordingRequest else { return }

            var detectedNonPublicState = false
            if let cbError = error as? ChaturbateError {
                switch cbError {
                case .invalidChannel:
                    markChannelInvalid(reason: .notFound)
                    addLog("Background check: \(cbError.localizedDescription) (marked not found)")
                case .channelBanned:
                    markChannelInvalid(reason: .banned)
                    addLog("Background check: \(cbError.localizedDescription) (marked invalid)")
                case .authenticationRequired:
                    addLog("Background check: authentication required (session expired)")
                case .rateLimited, .networkError, .cloudflareBlocked:
                    addLog("Background check failed: \(cbError.localizedDescription)")
                    return
                case .privateStream:
                    markChannelValid()
                    markPrivateAndClearDegradedState()
                    detectedNonPublicState = true
                    addLog("Background check: channel is private")
                case .channelAway:
                    markChannelValid()
                    markAwayAndClearDegradedState()
                    detectedNonPublicState = true
                    addLog("Background check: performer is away")
                case .channelHidden:
                    markChannelValid()
                    markHiddenAndClearDegradedState()
                    detectedNonPublicState = true
                    addLog("Background check: channel is hidden")
                default:
                    break
                }
            }
            if detectedNonPublicState {
                pausedOnlineStickyUntil = nil
                return
            }
            let stickyActive = pausedOnlineStickyUntil.map { Date() < $0 } ?? false
            if stickyActive {
                // Preserve paused-online state briefly for channels that were
                // active at pause time, but continue probing in the background.
                isOnline = true
                if wasOnline {
                    addLog("Background check: probe failed/offline, keeping paused-online sticky state")
                }
            } else {
                pausedOnlineStickyUntil = nil
                markOfflineAndClearDegradedState()
                if wasOnline {
                    addLog("Background check: channel went offline")
                }
            }
        }
    }

    func refreshLiveStreamURLForPlayback() async -> String? {
        guard isOnline else {
            liveStreamURL = nil
            return nil
        }

        do {
            let stream = try await withRequestSlot(priority: .normal) {
                try await client.getStream(username: config.username)
            }
            playbackOfflineProbeFailures = 0
            liveStreamURL = stream.hlsSource
            markChannelValid()
            return stream.hlsSource
        } catch {
            guard !Task.isCancelled else { return nil }
            let failure = error as NSError
            await FileLogger.shared.log(
                "[live-player] source refresh failed domain=\(failure.domain) code=\(failure.code); cached URL not reused",
                channel: config.username, level: "WARN"
            )
            if let cbError = error as? ChaturbateError {
                switch cbError {
                case .channelOffline, .authenticationRequired:
                    playbackOfflineProbeFailures += 1
                    // Two consecutive offline/private probes are treated as a real
                    // offline transition. Keep the last known URL for a single
                    // transient misclassification while playback is active.
                    if playbackOfflineProbeFailures >= 2 {
                        liveStreamURL = nil
                        markOfflineAndClearDegradedState()
                        return nil
                    }
                    return nil
                case .privateStream:
                    markChannelValid()
                    playbackOfflineProbeFailures += 1
                    if playbackOfflineProbeFailures >= 2 {
                        liveStreamURL = nil
                        markPrivateAndClearDegradedState()
                        return nil
                    }
                    return nil
                case .channelAway:
                    markChannelValid()
                    playbackOfflineProbeFailures += 1
                    if playbackOfflineProbeFailures >= 2 {
                        liveStreamURL = nil
                        markAwayAndClearDegradedState()
                        return nil
                    }
                    return nil
                case .channelHidden:
                    markChannelValid()
                    playbackOfflineProbeFailures += 1
                    if playbackOfflineProbeFailures >= 2 {
                        liveStreamURL = nil
                        markHiddenAndClearDegradedState()
                        return nil
                    }
                    return nil
                case .invalidChannel:
                    markChannelInvalid(reason: .notFound)
                    liveStreamURL = nil
                    return nil
                case .channelBanned:
                    markChannelInvalid(reason: .banned)
                    liveStreamURL = nil
                    return nil
                default:
                    break
                }
            }
            return nil
        }
    }

    func refreshStatusForDetailView(refreshPausedThumbnail: Bool = false) async {
        // Avoid competing probes while a check is already in progress.
        guard !isChecking else { return }

        // If actively recording, the recorder loop already provides fresh state.
        if currentFile != nil && config.isAutoRecordEnabled {
            return
        }

        isChecking = true
        defer { isChecking = false }

        do {
            let stream = try await withRequestSlot(priority: .normal) {
                try await client.getStream(username: config.username)
            }

            playbackOfflineProbeFailures = 0
            liveStreamURL = stream.hlsSource
            markChannelValid()
            markChannelOnlineNow()

            if refreshPausedThumbnail {
                await updatePausedChannelThumbnailIfNeeded(hlsSource: stream.hlsSource)
            }
        } catch {
            if let cbError = error as? ChaturbateError {
                switch cbError {
                case .channelOffline, .authenticationRequired:
                    playbackOfflineProbeFailures += 1

                    // Confirm with two probes before forcing offline if we were
                    // online. Keep the last known URL during the first transient
                    // failure to reduce open-channel flapping.
                    if playbackOfflineProbeFailures >= 2 || !isOnline {
                        liveStreamURL = nil
                        markOfflineAndClearDegradedState()
                    }
                case .privateStream:
                    markChannelValid()
                    playbackOfflineProbeFailures += 1
                    if playbackOfflineProbeFailures >= 2 || !isOnline {
                        markPrivateAndClearDegradedState()
                    }
                case .channelAway:
                    markChannelValid()
                    playbackOfflineProbeFailures += 1
                    if playbackOfflineProbeFailures >= 2 || !isOnline {
                        markAwayAndClearDegradedState()
                    }
                case .channelHidden:
                    markChannelValid()
                    playbackOfflineProbeFailures += 1
                    if playbackOfflineProbeFailures >= 2 || !isOnline {
                        markHiddenAndClearDegradedState()
                    }
                case .invalidChannel:
                    markChannelInvalid(reason: .notFound)
                    liveStreamURL = nil
                    markOfflineAndClearDegradedState()
                case .channelBanned:
                    markChannelInvalid(reason: .banned)
                    liveStreamURL = nil
                    markOfflineAndClearDegradedState()
                default:
                    break
                }
            }
        }
    }

    private func schedulePausedPreviewRefresh(hlsSource: String) {
        let sourceReceivedAt = Date()
        Task(priority: .background) { [weak self] in
            guard let self else { return }
            await self.updatePausedChannelThumbnailIfNeeded(hlsSource: hlsSource, sourceReceivedAt: sourceReceivedAt)
        }
    }

    private func updatePausedChannelThumbnailIfNeeded(hlsSource: String, sourceReceivedAt: Date = Date()) async {
        guard !StreamSessionDiagnostics.pausedThumbnailsDisabled else { return }
        let now = Date()
        guard now.timeIntervalSince(lastPausedPreviewTime) >= Self.pausedPreviewMinInterval else {
            return
        }

        guard !isRefreshingPausedPreview else {
            return
        }
        guard await Self.pausedPreviewBackoff.begin() else { return }
        isRefreshingPausedPreview = true
        // Throttle on attempts (not only successes) to avoid retry storms.
        lastPausedPreviewTime = now
        defer { isRefreshingPausedPreview = false }

        do {
            try await fetchPausedChannelThumbnail(hlsSource: hlsSource)
            await Self.pausedPreviewBackoff.finish(forbidden: false, succeeded: true)
        } catch {
            let forbidden: Bool
            if case ChaturbateError.mediaForbidden = error {
                forbidden = true
            } else if case ChaturbateError.sessionMissed = error {
                forbidden = true
            } else {
                forbidden = false
            }
            await Self.pausedPreviewBackoff.finish(forbidden: forbidden, succeeded: false)
            if forbidden {
                let age = Int(max(0, Date().timeIntervalSince(sourceReceivedAt)))
                await FileLogger.shared.log(
                    "[preview] media access rejected source_age_s=\(age); paused previews backing off",
                    channel: config.username,
                    level: "WARN"
                )
            }
            guard !shouldSuppressBestEffortThumbnailFailure(error) else {
                return
            }
            await FileLogger.shared.logLiveThumbnailFailure(channel: config.username, error: error.localizedDescription)
        }
    }

    private func fetchPausedChannelThumbnail(hlsSource: String) async throws {
        if StreamSessionDiagnostics.enabled {
            await StreamSessionDiagnostics.shared.event("paused_thumbnail_start", channel: config.username, source: hlsSource)
        }
        defer {
            if StreamSessionDiagnostics.enabled {
                let username = config.username
                Task { await StreamSessionDiagnostics.shared.event("paused_thumbnail_end", channel: username, source: hlsSource) }
            }
        }
        let playlist = try await withRequestSlot(priority: .low) {
            try await client.getPlaylist(
                hlsSource: hlsSource,
                resolution: config.resolution,
                framerate: config.framerate
            )
        }

        let httpClient = mediaHTTPClient
        let mediaPlaylistContent = try await withRequestSlot(priority: .low) {
            try await httpClient.get(playlist.playlistURL)
        }
        let segments = try M3U8Parser.parseMediaPlaylist(mediaPlaylistContent)
        let recentSegments = Array(segments.suffix(4)).reversed()
        guard !recentSegments.isEmpty else { return }

        var selectedSegmentData: Data?
        var selectedSegmentSize = 0
        var selectedOversizedFallback = false
        var smallestOversizedData: Data?
        var smallestOversizedSize = Int.max

        for segment in recentSegments {
            let segmentURL = resolveSegmentURL(segment.uri, playlistURL: playlist.playlistURL)
            let segmentData = try await downloadSegmentWithRetry(
                httpClient: httpClient,
                url: segmentURL,
                maxRetries: 1,
                allowPaused: true,
                updateStreamHealth: false,
                priority: .low
            )
            let segmentSize = segmentData.count

            if segmentSize <= Self.pausedPreviewMaxSegmentBytes {
                selectedSegmentData = segmentData
                selectedSegmentSize = segmentSize
                selectedOversizedFallback = false
                break
            }

            if segmentSize <= Self.pausedPreviewFallbackMaxSegmentBytes,
               segmentSize < smallestOversizedSize {
                smallestOversizedData = segmentData
                smallestOversizedSize = segmentSize
            }
        }

        if selectedSegmentData == nil, let fallback = smallestOversizedData {
            selectedSegmentData = fallback
            selectedSegmentSize = smallestOversizedSize
            selectedOversizedFallback = true
        }

        guard let segmentData = selectedSegmentData else {
            addLog("Live preview segment too large to thumbnail (all recent segments exceeded \(formatFilesize(Self.pausedPreviewFallbackMaxSegmentBytes)))")
            return
        }

        if selectedOversizedFallback {
            addLog("Using larger live preview segment for thumbnail fallback (\(formatFilesize(selectedSegmentSize)))")
        }

        let tempDir = NSTemporaryDirectory()
        let initData = try await loadInitSegmentDataIfPresent(
            mediaPlaylistContent: mediaPlaylistContent,
            playlistURL: playlist.playlistURL,
            httpClient: httpClient
        )
        let tempExtension = initData == nil ? "ts" : "mp4"
        let tempSegmentPath = (tempDir as NSString).appendingPathComponent("\(config.username)_paused_preview.\(tempExtension)")
        let tempSegmentURL = URL(fileURLWithPath: tempSegmentPath)

        var previewData = Data()
        if let initData {
            previewData.append(initData)
        }
        previewData.append(segmentData)

        try previewData.write(to: tempSegmentURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempSegmentURL) }

        addLog("Attempting to refresh thumbnail from live stream")
        let success = await generateThumbnail(from: tempSegmentPath)
        if success {
            await FileLogger.shared.logLiveThumbnailSuccess(channel: config.username)
        }
}
    
    func addLogFromManager(_ message: String) {
        addLog(message)
    }

    func getRecordingFolderPath() -> String {
        recordingsDirectoryPath()
    }
    
    func remuxWithAudioSyncCorrection(fileURL: URL) async throws {
        // Fix audio/video sync by regenerating timestamps for both streams IN-PLACE.
        // This MUST use forced retime (not passthrough) to properly regenerate audio/video timestamps.
        // Stream copy alone does not fix sync issues; re-encoding is required.
        let fileName = fileURL.lastPathComponent
        addLog("Starting audio/video sync correction with retime: \(fileName)")
        
        // Use MP4Finalizer's dedicated audio sync correction which forces retime
        let outcome = await Self.mp4Finalizer.repairAudioSync(path: fileURL.path, channel: config.username)
        
        switch outcome {
        case .succeeded:
            addLog("✓ Audio/video sync correction applied: \(fileName)")
        case .skipped(let reason):
            throw ChaturbateError.fileError("Audio/video sync correction skipped: \(reason)")
        }
    }
    
    private func resolveFFMPEGPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
        ]

        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    
    private func runProcess(executablePath: String, arguments: [String]) async -> ProcessResult {
        // Run process on utility queue with proper continuation resume on main thread
        // IMPORTANT: Must resume on main thread to maintain actor isolation invariants
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let result: ProcessResult
                do {
                    try process.run()
                    process.waitUntilExit()

                    let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

                    result = ProcessResult(
                        status: process.terminationStatus,
                        stdout: String(decoding: stdoutData, as: UTF8.self),
                        stderr: String(decoding: stderrData, as: UTF8.self)
                    )
                } catch {
                    result = ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription)
                }
                
                // Resume on main thread to preserve continuation safety and actor isolation
                DispatchQueue.main.async {
                    continuation.resume(returning: result)
                }
            }
        }
    }
    

    
    private func monitor() async {
        addLog("Starting to record `\(config.username)`")
        
        while !Task.isCancelled {
            if !config.isAutoRecordEnabled && !isManualRecordingRequest {
                break
            }

            // Check if this session should be blocked (user explicitly stopped recording)
            if shouldBlockRecordingThisSession {
                if config.isAutoRecordEnabled {
                    if !isInGlobalRecordingPauseMode {
                        isInGlobalRecordingPauseMode = true
                        addLog("Recording blocked this session; switching to low-volume status checks")
                    }
                    await runLowVolumeStatusCheckWhileRecordingPaused()
                    continue
                }
                break
            }
            
            if !appConfig.recordingEnabled && config.isAutoRecordEnabled && !isManualRecordingRequest {
                if !isInGlobalRecordingPauseMode {
                    isInGlobalRecordingPauseMode = true
                    addLog("Recording is globally paused; switching to low-volume status checks")
                }
                await runLowVolumeStatusCheckWhileRecordingPaused()
                continue
            }

            if isInGlobalRecordingPauseMode {
                isInGlobalRecordingPauseMode = false
                addLog("Recording re-enabled; resuming normal monitoring")
            }

            do {
                try await recordStream()
                // Success - reset Cloudflare block count and first check flag
                clearActiveRecordingTransientFailureState()
                cloudflareBlockCount = 0
                isFirstCheck = false
                // Clear manual recording flag after successful session
                isManualRecordingRequest = false
            } catch {
                isChecking = false
                // NOTE: DO NOT clear isManualRecordingRequest here!
                // Manual recording should persist across retries until explicitly stopped
                // or the channel goes offline. Only clear it on success or offline transition.
                
                if shouldBlockRecordingThisSession {
                    if config.isAutoRecordEnabled {
                        continue
                    }
                    break
                }

                if Task.isCancelled { break }
                if !config.isAutoRecordEnabled && !isManualRecordingRequest { break }
                
                var waitTime = appConfig.interval * 60 // base wait in seconds
                
                if error is ChaturbateError {
                    let cbError = error as! ChaturbateError
                    switch cbError {
                    case .channelOffline, .privateStream, .channelAway, .channelHidden:
                        break
                    default:
                        recordingOfflineConfirmation.reset()
                    }
                    switch cbError {
                    case .invalidChannel:
                        markChannelInvalid(reason: .notFound)
                        addLog("\(cbError.localizedDescription). Automatic scans stopped; use manual refresh to recheck")
                        cloudflareBlockCount = 0
                    case .channelBanned:
                        markChannelInvalid(reason: .banned)
                        addLog("\(cbError.localizedDescription). Automatic scans stopped; use manual refresh to recheck")
                        cloudflareBlockCount = 0
                    case .recordingBreakHold(let reason):
                        waitTime = min(waitTime, 45)
                        markChannelValid()
                        markChannelOnlineNow()
                        isChecking = false
                        addLog("\(reason). Channel remains online; automatic recording will retry in \(formatWaitTime(waitTime))")
                        cloudflareBlockCount = 0
                    case .channelOffline:
                        let breakReason = consumePendingBreakOfflineReason()
                        if breakReason != nil {
                            // Retry sooner for break-gated holds so recovery is detected quickly.
                            waitTime = min(waitTime, 45)
                        }

                        let isActivelyRecording = currentFile != nil || activeRecordingID != nil
                        if isActivelyRecording && !shouldForceOfflineForActiveRecordingTransientFailure() {
                            waitTime = max(15, min(waitTime, 60))
                            addLog("Active recording hit a temporary offline signal; backing off for \(formatWaitTime(waitTime)) before forcing a full offline transition")
                            cloudflareBlockCount = 0
                            break
                        }

                        if isManualRecordingRequest && breakReason == nil && !breakEnforced
                            && !recordingOfflineConfirmation.shouldMarkOffline(wasOnline: isOnline) {
                            waitTime = 5
                            addLog("Offline signal while online; confirming before ending the session")
                            break
                        }

                        markOfflineAndClearDegradedState()
                        if let breakReason {
                            addLog("\(breakReason). Treating stream as offline, trying again in \(formatWaitTime(waitTime))")
                        } else if isFirstCheck {
                            addLog("Channel is offline or private (initial check)")
                        } else {
                            addLog("Channel is offline, trying again in \(formatWaitTime(waitTime))")
                        }
                        cloudflareBlockCount = 0 // Reset on normal offline
                    case .privateStream:
                        let isActivelyRecording = currentFile != nil || activeRecordingID != nil
                        if isActivelyRecording && !shouldForceOfflineForActiveRecordingTransientFailure() {
                            waitTime = max(15, min(waitTime, 60))
                            addLog("Active recording hit a temporary private-stream signal; backing off for \(formatWaitTime(waitTime)) before forcing a full offline transition")
                            cloudflareBlockCount = 0
                            break
                        }
                        if isManualRecordingRequest && !recordingOfflineConfirmation.shouldMarkOffline(wasOnline: isOnline) {
                            waitTime = 5
                            addLog("Private-stream signal while online; confirming before ending the session")
                            break
                        }
                        markChannelValid()
                        markPrivateAndClearDegradedState()
                        if isFirstCheck {
                            addLog("Channel is online but private (initial check)")
                        } else {
                            addLog("Channel is private, trying again in \(formatWaitTime(waitTime))")
                        }
                        cloudflareBlockCount = 0 // Reset on normal offline
                    case .channelAway:
                        let isActivelyRecording = currentFile != nil || activeRecordingID != nil
                        if isActivelyRecording && !shouldForceOfflineForActiveRecordingTransientFailure() {
                            waitTime = max(15, min(waitTime, 60))
                            addLog("Active recording hit an away signal; backing off for \(formatWaitTime(waitTime)) before forcing a full offline transition")
                            cloudflareBlockCount = 0
                            break
                        }
                        if isManualRecordingRequest && !recordingOfflineConfirmation.shouldMarkOffline(wasOnline: isOnline) {
                            waitTime = 5
                            addLog("Away signal while online; confirming before ending the session")
                            break
                        }
                        markChannelValid()
                        markAwayAndClearDegradedState()
                        addLog("Performer is away, trying again in \(formatWaitTime(waitTime))")
                        cloudflareBlockCount = 0
                    case .channelHidden:
                        let isActivelyRecording = currentFile != nil || activeRecordingID != nil
                        if isActivelyRecording && !shouldForceOfflineForActiveRecordingTransientFailure() {
                            waitTime = max(15, min(waitTime, 60))
                            addLog("Active recording hit a hidden-stream signal; backing off for \(formatWaitTime(waitTime)) before forcing a full offline transition")
                            cloudflareBlockCount = 0
                            break
                        }
                        if isManualRecordingRequest && !recordingOfflineConfirmation.shouldMarkOffline(wasOnline: isOnline) {
                            waitTime = 5
                            addLog("Hidden-stream signal while online; confirming before ending the session")
                            break
                        }
                        markChannelValid()
                        markHiddenAndClearDegradedState()
                        addLog("Channel is hidden, trying again in \(formatWaitTime(waitTime))")
                        cloudflareBlockCount = 0
                    case .authenticationRequired:
                        markOfflineAndClearDegradedState()
                        waitTime = max(waitTime, 5 * 60)
                        addLog("Authentication required (session expired). Re-login in Settings. Retrying in \(formatWaitTime(waitTime))")
                        cloudflareBlockCount = 0
                    case .cloudflareBlocked:
                        let isActivelyRecording = currentFile != nil || activeRecordingID != nil
                        if isActivelyRecording && !shouldForceOfflineForActiveRecordingTransientFailure() {
                            waitTime = max(15, min(waitTime, 60))
                            addLog("Active recording hit a temporary Cloudflare block; backing off for \(formatWaitTime(waitTime)) before forcing a full offline transition")
                            cloudflareBlockCount += 1
                            break
                        }
                        cloudflareBlockCount += 1
                        waitTime = calculateExponentialBackoff(baseInterval: waitTime, blockCount: cloudflareBlockCount)
                        addLog("Blocked by Cloudflare (block #\(cloudflareBlockCount)). Using exponential backoff, trying again in \(formatWaitTime(waitTime))")
                    case .paused:
                        // .paused can mean: (1) manual pause, (2) slot request timeout, or (3) recording globally paused.
                        // All should add backoff to avoid rapid retry cycles.
                        isChecking = false
                        waitTime = max(waitTime, 30)  // Add minimum backoff on slot failure
                        addLog("Slot request failed (timeout or unavailable). Retrying in \(formatWaitTime(waitTime))")
                        cloudflareBlockCount = 0
                    case .storageLimitReached, .storageCapacityUnavailable:
                        waitTime = max(waitTime, 60)
                        isChecking = false
                        addLog("\(cbError.localizedDescription). Retrying in \(formatWaitTime(waitTime))")
                        cloudflareBlockCount = 0
                    default:
                        addLog("Error: \(cbError.localizedDescription). Retrying in \(formatWaitTime(waitTime))")
                        cloudflareBlockCount = 0
                    }
                } else {
                    recordingOfflineConfirmation.reset()
                    addLog("Error: \(error.localizedDescription). Retrying in \(formatWaitTime(waitTime))")
                    cloudflareBlockCount = 0
                }

                if isInvalid {
                    isManualRecordingRequest = false
                    isChecking = false
                    break
                }
                if !config.isAutoRecordEnabled && !isManualRecordingRequest {
                    break
                }
                
                isFirstCheck = false
                
                let jitter = Double.random(in: 0.9...1.1)
                let adjustedWait = UInt64(Double(waitTime) * jitter * 1_000_000_000)
                
                // For long waits (>30s), provide periodic feedback
                if waitTime > 30 {
                    let checkInterval: UInt64 = 30_000_000_000 // 30 seconds
                    var elapsed: UInt64 = 0
                    while elapsed < adjustedWait && !Task.isCancelled {
                        let sleepDuration = min(checkInterval, adjustedWait - elapsed)
                        try? await Task.sleep(nanoseconds: sleepDuration)
                        elapsed += sleepDuration
                        if elapsed < adjustedWait && !Task.isCancelled {
                            let remainingSeconds = Int((adjustedWait - elapsed) / 1_000_000_000)
                            addLog("Waiting to retry... \(formatWaitTime(remainingSeconds)) remaining")
                        }
                    }
                } else {
                    try? await Task.sleep(nanoseconds: adjustedWait)
                }
            }
        }

        if !Task.isCancelled && !config.isAutoRecordEnabled && !isManualRecordingRequest {
            monitoringTask = nil
        }
        if config.isAutoRecordEnabled {
            markChannelOffline()
        }
        resetBreakDetectionState()
        endWaitingForSlotMonitoring()
        closeCurrentFile(resetStats: true)
        clearRecordingPreviewState(removeTempFile: true)
    }

    private func runLowVolumeStatusCheckWhileRecordingPaused() async {
        // Keep request activity low while still surfacing online/offline transitions.
        let waitTimeSeconds = max(appConfig.interval * 60, 180)
        let wasOnline = isOnline
        let wasRecordingEnabled = appConfig.recordingEnabled

        endWaitingForSlotMonitoring()
        isChecking = true

        do {
            let stream = try await withRequestSlot(priority: .normal) {
                try await client.getStream(username: config.username)
            }
            liveStreamURL = stream.hlsSource
            markChannelValid()
            markChannelOnlineNow()

            if shouldBlockRecordingThisSession && breakEnforced {
                if await shouldRemainOnBreakBeforeRecording(hlsSource: stream.hlsSource) {
                    addLog("Break hold: no clear person+motion recovery; recording remains blocked")
                } else {
                    shouldBlockRecordingThisSession = false
                    isInGlobalRecordingPauseMode = false
                    addLog("Break cleared after confirmed person+motion recovery; recording may resume")
                }
            }

            if !wasOnline {
                addLog("Channel is online (recording remains globally paused)")
            }

            cloudflareBlockCount = 0
        } catch {
            if let cbError = error as? ChaturbateError {
                switch cbError {
                case .invalidChannel:
                    markChannelInvalid(reason: .notFound)
                case .channelBanned:
                    markChannelInvalid(reason: .banned)
                case .channelOffline, .authenticationRequired:
                    markOfflineAndClearDegradedState()
                case .privateStream:
                    markChannelValid()
                    markPrivateAndClearDegradedState()
                case .channelAway:
                    markChannelValid()
                    markAwayAndClearDegradedState()
                case .channelHidden:
                    markChannelValid()
                    markHiddenAndClearDegradedState()
                case .cloudflareBlocked:
                    cloudflareBlockCount += 1
                default:
                    break
                }
            } else {
                markOfflineAndClearDegradedState()
            }

            if wasOnline && !isOnline {
                let state = isPrivate ? "private" : (isAway ? "away" : (isHidden ? "hidden" : "offline"))
                addLog("Channel became \(state) during global recording pause")
            }
        }

        isChecking = false
        let jitter = Double.random(in: 0.9...1.1)
        let adjustedWait = UInt64(Double(waitTimeSeconds) * jitter * 1_000_000_000)

        // While globally paused, we still poll slowly, but wake quickly when
        // recording is re-enabled so channels can resume without multi-minute lag.
        let sleepChunk: UInt64 = 5_000_000_000
        var elapsed: UInt64 = 0
        while elapsed < adjustedWait && !Task.isCancelled {
            if Self.shouldWakePausedStatusCheck(
                wasRecordingEnabled: wasRecordingEnabled,
                isRecordingEnabled: appConfig.recordingEnabled
            ) {
                break
            }
            let duration = min(sleepChunk, adjustedWait - elapsed)
            try? await Task.sleep(nanoseconds: duration)
            elapsed += duration
        }
    }
    
    private func recordStream() async throws {
        // Check if this session should be blocked or if auto-record is disabled (unless manual recording)
        if shouldBlockRecordingThisSession {
            throw ChaturbateError.channelOffline
        }
        if !config.isAutoRecordEnabled && !isManualRecordingRequest {
            throw ChaturbateError.channelOffline
        }
        
        isChecking = true
        defer {
            manualBreakOverrideActive = false
        }
        prepareForRecordingAttempt()

        let stream = try await withRequestSlot(priority: .high) {
            try await client.getStream(username: config.username)
        }
        recordingOfflineConfirmation.reset()
        liveStreamURL = stream.hlsSource
        markChannelValid()

        if isManualRecordingRequest && !manualBreakOverrideActive && breakEnforced {
            clearBreakEnforcement()
        }
        if (!isManualRecordingRequest || manualBreakOverrideActive),
           await shouldRemainOnBreakBeforeRecording(hlsSource: stream.hlsSource) {
            throw ChaturbateError.recordingBreakHold(
                pendingBreakOfflineReason ?? "Break detection: automatic recording remains held"
            )
        }

        // Check is complete, now we're in recording mode
        isChecking = false

        var activeHlsSource = stream.hlsSource
        var setupAttempt = 0

        while true {
            setupAttempt += 1
            do {
                beginWaitingForSlotMonitoring(initialHlsSource: activeHlsSource)

                try await withRecordingSlot {
                    // Refresh stream setup after slot acquisition so we do not
                    // start from stale waiting-time metadata.
                    let refreshedStream = try await withRequestSlot(priority: .high) {
                        try await client.getStream(username: config.username)
                    }
                    activeHlsSource = refreshedStream.hlsSource
                    liveStreamURL = refreshedStream.hlsSource
                    let recordingSource = refreshedStream.hlsSource
                    let diagnosticUsername = config.username
                    if StreamSessionDiagnostics.enabled {
                        await StreamSessionDiagnostics.shared.event("recording_start", channel: diagnosticUsername, source: recordingSource)
                    }
                    defer {
                        if StreamSessionDiagnostics.enabled {
                            Task {
                                await StreamSessionDiagnostics.shared.event("recording_end", channel: diagnosticUsername, source: recordingSource)
                            }
                        }
                    }

                    let playlist = try await withRequestSlot(priority: .high) {
                        try await client.getPlaylist(
                            hlsSource: activeHlsSource,
                            resolution: config.resolution,
                            framerate: config.framerate
                        )
                    }

                    if Self.shouldCheckKnownBreakScreenBeforeRecording(isManual: isManualRecordingRequest),
                       try await knownBreakScreenIsVisible(playlist: playlist) {
                        breakEnforced = true
                        breakEnforcedAt = Date()
                        pendingBreakOfflineReason = "Break detection: known screen or message before automatic recording"
                        addLog("Known break screen detected before automatic recording; waiting for a different stream frame")
                        throw ChaturbateError.recordingBreakHold(pendingBreakOfflineReason!)
                    }
                    try Task.checkCancellation()

                    activeAudioPlaylistURL = playlist.audioPlaylistURL

                    endWaitingForSlotMonitoring()

                    streamedAt = Date()
                    sessionStartedAt = Date()
                    sessionDurationSeconds = 0
                    sessionFilesizeBytes = 0
                    sequence = 0

                    try await nextFile()
                    defer {
                        // Ending a recording is not evidence that the channel went offline.
                        closeCurrentFile(resetStats: true)
                        clearRecordingPreviewState(removeTempFile: true)
                    }

                    markChannelOnlineNow()
                    addLog("Recording slot acquired")
                    let codecsSummary = playlist.codecs ?? "unknown"
                    let audioSummary = playlist.audioLikelyPresent ? "audio signaled" : "audio not signaled"
                    addLog("Stream quality - resolution \(playlist.resolution)p (target: \(config.resolution)p), framerate \(playlist.framerate)fps (target: \(config.framerate)fps), codecs \(codecsSummary), \(audioSummary)")
                    if !playlist.audioLikelyPresent {
                        addLog("Selected variant appears video-only; recording may have no audio track")
                    }
                    lastThumbnailTime = Date()

                    if appConfig.singlePassRecordingEnabled {
                        do {
                            try await recordSinglePass(playlist: playlist)
                        } catch SinglePassFailure.inputAccessDenied {
                            closeCurrentFile(resetStats: true)
                            addLog("Single-pass input was rejected by the CDN; switching this session to segmented recording")
                            let refreshedStream = try await withRequestSlot(priority: .high) {
                                try await client.getStream(username: config.username)
                            }
                            if StreamSessionDiagnostics.enabled {
                                await StreamSessionDiagnostics.shared.event("recording_source_changed", channel: config.username, source: refreshedStream.hlsSource)
                            }
                            let fallbackPlaylist = try await withRequestSlot(priority: .high) {
                                try await client.getPlaylist(
                                    hlsSource: refreshedStream.hlsSource,
                                    resolution: config.resolution,
                                    framerate: config.framerate
                                )
                            }
                            liveStreamURL = refreshedStream.hlsSource
                            activeAudioPlaylistURL = fallbackPlaylist.audioPlaylistURL
                            try await watchSegments(playlist: fallbackPlaylist)
                        }
                    } else {
                        if playlist.audioPlaylistURL != nil {
                            addLog("Split audio playlist detected; recording audio sidecar for final MP4 mux")
                        }
                        try await watchSegments(playlist: playlist)
                    }
                }

                endWaitingForSlotMonitoring()
                
                // withRecordingSlot already cleaned up the manual slot
                isUsingTemporarySlot = false
                
                return
            } catch let cbError as ChaturbateError {
                let isRetryableSetupError = Self.shouldRefreshRecordingSource(after: cbError)

                if isRetryableSetupError, !breakEnforced, setupAttempt < 2, (config.isAutoRecordEnabled || isManualRecordingRequest) && !shouldBlockRecordingThisSession {
                    addLog("Stream setup returned offline/private, refreshing stream source and retrying once")
                    let refreshed = try await withRequestSlot(priority: .high) {
                        try await client.getStream(username: config.username)
                    }
                    activeHlsSource = refreshed.hlsSource
                    liveStreamURL = refreshed.hlsSource
                    markChannelValid()
                    markChannelOnlineNow()
                    continue
                }

                endWaitingForSlotMonitoring()
                
                // withRecordingSlot already cleaned up the manual slot
                isUsingTemporarySlot = false
                
                throw cbError
            } catch {
                endWaitingForSlotMonitoring()
                
                // withRecordingSlot already cleaned up the manual slot
                isUsingTemporarySlot = false
                
                throw error
            }
        }
    }

    static func shouldRefreshRecordingSource(after error: ChaturbateError) -> Bool {
        switch error {
        case .privateStream, .channelAway, .channelHidden, .channelOffline, .streamAccessExpired, .sessionMissed:
            return true
        default:
            return false
        }
    }

    private func beginWaitingForSlotMonitoring(initialHlsSource: String) {
        waitingForSlotStatusTask?.cancel()
        isWaitingForRecordingSlot = true
        waitingOfflineProbeFailures = 0
        waitingTransientErrorCount = 0
        // We already confirmed stream availability before queueing for a slot.
        markChannelOnlineNow()
        addLog("Waiting for available recording slot")

        waitingForSlotStatusTask = Task(priority: .background) { [weak self] in
            guard let self else { return }
            var latestHlsSource = initialHlsSource

            await self.refreshWaitingForSlotState(hlsSource: latestHlsSource)

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.waitingStatusCheckIntervalSeconds * 1_000_000_000))
                if Task.isCancelled { break }

                if let refreshed = await self.probeWaitingStreamStatus() {
                    latestHlsSource = refreshed
                    await self.refreshWaitingForSlotState(hlsSource: latestHlsSource)
                }
            }
        }
    }

    private func endWaitingForSlotMonitoring() {
        waitingForSlotStatusTask?.cancel()
        waitingForSlotStatusTask = nil
        isWaitingForRecordingSlot = false
        waitingOfflineProbeFailures = 0
        waitingTransientErrorCount = 0
        Task { [recordingCoordinator, username = config.username] in
            await recordingCoordinator.cancelPendingSlotRequest(for: username)
        }
    }

    // Returns an updated HLS source when stream probing succeeds.
    private func probeWaitingStreamStatus() async -> String? {
        guard isWaitingForRecordingSlot, (config.isAutoRecordEnabled || isManualRecordingRequest) && !shouldBlockRecordingThisSession else { return nil }

        isChecking = true
        let wasOnlineBeforeFailure = isOnline
        do {
            let stream = try await withRequestSlot(priority: .high) {
                try await client.getStream(username: config.username)
            }
            liveStreamURL = stream.hlsSource
            isChecking = false
            waitingOfflineProbeFailures = 0
            markChannelValid()
            markChannelOnlineNow(updateLastOnline: !wasOnlineBeforeFailure)
            return stream.hlsSource
        } catch {
            isChecking = false

            if let cbError = error as? ChaturbateError {
                switch cbError {
                case .invalidChannel:
                    markChannelInvalid(reason: .notFound)
                    endWaitingForSlotMonitoring()
                    addLog("Waiting for slot: \(cbError.localizedDescription) (marked not found)")
                case .channelBanned:
                    markChannelInvalid(reason: .banned)
                    endWaitingForSlotMonitoring()
                    addLog("Waiting for slot: \(cbError.localizedDescription) (marked banned)")
                case .channelOffline, .authenticationRequired:
                    waitingOfflineProbeFailures += 1
                    waitingTransientErrorCount = 0  // Reset transient counter on offline signals
                    if Self.shouldTreatWaitingProbeFailureAsOffline(
                        failureCount: waitingOfflineProbeFailures,
                        wasOnlineBeforeFailure: wasOnlineBeforeFailure
                    ) {
                        endWaitingForSlotMonitoring()
                        markOfflineAndClearDegradedState()
                    }
                case .privateStream:
                    markChannelValid()
                    waitingOfflineProbeFailures += 1
                    waitingTransientErrorCount = 0
                    if Self.shouldTreatWaitingProbeFailureAsOffline(
                        failureCount: waitingOfflineProbeFailures,
                        wasOnlineBeforeFailure: wasOnlineBeforeFailure
                    ) {
                        endWaitingForSlotMonitoring()
                        markPrivateAndClearDegradedState()
                    }
                case .channelAway:
                    markChannelValid()
                    waitingOfflineProbeFailures += 1
                    waitingTransientErrorCount = 0
                    if Self.shouldTreatWaitingProbeFailureAsOffline(
                        failureCount: waitingOfflineProbeFailures,
                        wasOnlineBeforeFailure: wasOnlineBeforeFailure
                    ) {
                        endWaitingForSlotMonitoring()
                        markAwayAndClearDegradedState()
                    }
                case .channelHidden:
                    markChannelValid()
                    waitingOfflineProbeFailures += 1
                    waitingTransientErrorCount = 0
                    if Self.shouldTreatWaitingProbeFailureAsOffline(
                        failureCount: waitingOfflineProbeFailures,
                        wasOnlineBeforeFailure: wasOnlineBeforeFailure
                    ) {
                        endWaitingForSlotMonitoring()
                        markHiddenAndClearDegradedState()
                    }
                case .cloudflareBlocked, .networkError, .ageVerification, .parsingError:
                    // Transient errors during waiting should be tracked separately.
                    // If too many accumulate, abort the wait to prevent channel from being stuck.
                    waitingTransientErrorCount += 1
                    let logMessage: String
                    switch cbError {
                    case .cloudflareBlocked:
                        logMessage = "Waiting for slot: Cloudflare block detected"
                    case .networkError(let msg):
                        logMessage = "Waiting for slot: Network error - \(msg)"
                    case .ageVerification:
                        logMessage = "Waiting for slot: Age verification required"
                    case .parsingError(let msg):
                        logMessage = "Waiting for slot: Parsing error - \(msg)"
                    default:
                        logMessage = "Waiting for slot: Transient error"
                    }
                    
                    if waitingTransientErrorCount >= Self.waitingTransientErrorThreshold {
                        addLog("\(logMessage) (attempt #\(waitingTransientErrorCount)) - aborting wait after too many transient failures")
                        endWaitingForSlotMonitoring()
                        markOfflineAndClearDegradedState()
                    } else {
                        addLog("\(logMessage) (attempt #\(waitingTransientErrorCount))")
                    }
                case .paused:
                    // Channel was manually paused; let normal flow handle cleanup
                    break
                default:
                    // Other errors: reset both offline and transient counters, keep waiting
                    waitingOfflineProbeFailures = 0
                    waitingTransientErrorCount = 0
                    break
                }
            } else {
                // Non-ChaturbateError: treat as transient
                waitingTransientErrorCount += 1
                if waitingTransientErrorCount >= Self.waitingTransientErrorThreshold {
                    addLog("Waiting for slot: Unknown error (attempt #\(waitingTransientErrorCount)) - aborting wait after too many transient failures")
                    endWaitingForSlotMonitoring()
                    markOfflineAndClearDegradedState()
                } else {
                    addLog("Waiting for slot: Unknown error (attempt #\(waitingTransientErrorCount)): \(error.localizedDescription)")
                }
            }

            return nil
        }
    }

    private func refreshWaitingForSlotState(hlsSource: String) async {
        guard isWaitingForRecordingSlot else { return }
        await updateWaitingChannelThumbnailIfNeeded(hlsSource: hlsSource)
    }

    static func shouldTreatWaitingProbeFailureAsOffline(failureCount: Int, wasOnlineBeforeFailure: Bool) -> Bool {
        guard wasOnlineBeforeFailure else {
            return failureCount >= 1
        }
        return failureCount >= Self.waitingOfflineConfirmAttempts
    }

    private func updateWaitingChannelThumbnailIfNeeded(hlsSource: String) async {
        let now = Date()
        guard now.timeIntervalSince(lastWaitingPreviewTime) >= Self.waitingPreviewMinInterval else {
            return
        }

        guard !isRefreshingWaitingPreview else {
            return
        }
        isRefreshingWaitingPreview = true
        // Throttle on attempts (not only successes) to avoid retry storms.
        lastWaitingPreviewTime = now
        defer { isRefreshingWaitingPreview = false }
        if StreamSessionDiagnostics.enabled {
            await StreamSessionDiagnostics.shared.event("waiting_thumbnail_start", channel: config.username, source: hlsSource)
        }
        defer {
            if StreamSessionDiagnostics.enabled {
                let username = config.username
                Task { await StreamSessionDiagnostics.shared.event("waiting_thumbnail_end", channel: username, source: hlsSource) }
            }
        }

        do {
            let playlist = try await withRequestSlot(priority: .low) {
                try await client.getPlaylist(
                    hlsSource: hlsSource,
                    resolution: config.resolution,
                    framerate: config.framerate
                )
            }

            let httpClient = mediaHTTPClient
            let mediaPlaylistContent = try await withRequestSlot(priority: .low) {
                try await httpClient.get(playlist.playlistURL)
            }
            let segments = try M3U8Parser.parseMediaPlaylist(mediaPlaylistContent)
            let recentSegments = Array(segments.suffix(4)).reversed()
            guard !recentSegments.isEmpty else { return }

            var selectedSegmentData: Data?
            var selectedSegmentSize = 0
            var selectedOversizedFallback = false
            var smallestOversizedData: Data?
            var smallestOversizedSize = Int.max

            for segment in recentSegments {
                let segmentURL = resolveSegmentURL(segment.uri, playlistURL: playlist.playlistURL)
                let segmentData = try await downloadSegmentWithRetry(
                    httpClient: httpClient,
                    url: segmentURL,
                    maxRetries: 2,
                    allowPaused: true,
                    updateStreamHealth: false,
                    priority: .low
                )
                let segmentSize = segmentData.count

                if segmentSize <= Self.pausedPreviewMaxSegmentBytes {
                    selectedSegmentData = segmentData
                    selectedSegmentSize = segmentSize
                    selectedOversizedFallback = false
                    break
                }

                if segmentSize <= Self.pausedPreviewFallbackMaxSegmentBytes,
                   segmentSize < smallestOversizedSize {
                    smallestOversizedData = segmentData
                    smallestOversizedSize = segmentSize
                }
            }

            if selectedSegmentData == nil, let fallback = smallestOversizedData {
                selectedSegmentData = fallback
                selectedSegmentSize = smallestOversizedSize
                selectedOversizedFallback = true
            }

            guard let segmentData = selectedSegmentData else {
                addLog("Waiting preview segment too large to thumbnail (all recent segments exceeded \(formatFilesize(Self.pausedPreviewFallbackMaxSegmentBytes)))")
                return
            }

            if selectedOversizedFallback {
                addLog("Using larger waiting preview segment for thumbnail fallback (\(formatFilesize(selectedSegmentSize)))")
            }

            let tempDir = NSTemporaryDirectory()
            let initData = try await loadInitSegmentDataIfPresent(
                mediaPlaylistContent: mediaPlaylistContent,
                playlistURL: playlist.playlistURL,
                httpClient: httpClient
            )
            let tempExtension = initData == nil ? "ts" : "mp4"
            let tempSegmentPath = (tempDir as NSString).appendingPathComponent("\(config.username)_waiting_preview.\(tempExtension)")
            let tempSegmentURL = URL(fileURLWithPath: tempSegmentPath)

            var previewData = Data()
            if let initData {
                previewData.append(initData)
            }
            previewData.append(segmentData)

            try previewData.write(to: tempSegmentURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: tempSegmentURL) }

            let personDetected = await detectHumanPresence(inVideoAtPath: tempSegmentPath)
            if personDetected == true {
                clearNoPersonIndicatorStateAfterWaitingRecovery()
            }

            let success = await generateThumbnail(from: tempSegmentPath)
            if success {
                await FileLogger.shared.logLiveThumbnailSuccess(channel: config.username)
            }
        } catch {
            // Waiting previews are best-effort and should not affect queue progression.
            guard !shouldSuppressBestEffortThumbnailFailure(error) else {
                return
            }
            await FileLogger.shared.logLiveThumbnailFailure(channel: config.username, error: error.localizedDescription)
        }
    }

    private func shouldSuppressBestEffortThumbnailFailure(_ error: Error) -> Bool {
        if let cbError = error as? ChaturbateError {
            if case .paused = cbError {
                return true
            }
        }

        if error.localizedDescription == ChaturbateError.paused.localizedDescription {
            return true
        }

        return false
    }

    private func clearNoPersonIndicatorStateAfterWaitingRecovery() {
        latestPersonDetected = true
        lastPersonSeenAt = Date()
        isNoPersonLikely = false
        noPersonStreakSeconds = 0
        noPersonNoMotionStreakSeconds = 0
        noPersonCarryExpiryAt = nil
        noPersonEvidenceExpiryAt = nil
    }

    private func withRequestSlot<T>(priority: RequestPriority = .normal, _ operation: () async throws -> T) async throws -> T {
        // HIGH priority requests (recording operations) use a dedicated coordinator with guaranteed slots.
        // NORMAL and LOW priority requests use the user-configurable coordinator.
        let coordinator = priority == .high ? recordingRequestCoordinator : requestCoordinator
        await coordinator.acquireSlot(priority: priority)
        do {
            let result = try await operation()
            await coordinator.releaseSlot()
            return result
        } catch {
            await coordinator.releaseSlot()
            throw error
        }
    }

    private func withRecordingSlot<T>(_ operation: () async throws -> T) async throws -> T {
        // Manual recordings get their own slot immediately, completely separate from automatic recordings
        if isManualRecordingRequest {
            let slotID = await manualRecordingSlotManager.acquireSlot(for: config.username)
            manualRecordingSlotID = slotID
            isUsingTemporarySlot = true
            
            do {
                try Task.checkCancellation()
                let result = try await operation()
                
                if let slotID = manualRecordingSlotID {
                    await manualRecordingSlotManager.releaseSlot(slotID: slotID)
                    manualRecordingSlotID = nil
                }
                isUsingTemporarySlot = false
                return result
            } catch {
                if let slotID = manualRecordingSlotID {
                    await manualRecordingSlotManager.releaseSlot(slotID: slotID)
                    manualRecordingSlotID = nil
                }
                isUsingTemporarySlot = false
                throw error
            }
        }
        
        // Automatic recordings use the shared recording coordinator
        let slotGranted = await recordingCoordinator.acquireSlot(for: config.username, forManualRecording: false)
        guard slotGranted else {
            throw ChaturbateError.paused
        }
        
        do {
            try Task.checkCancellation()
            let result = try await operation()
            
            await recordingCoordinator.releaseSlot(for: config.username)
            return result
        } catch {
            await recordingCoordinator.releaseSlot(for: config.username)
            throw error
        }
    }
    
    // MARK: - Single-pass recording (experimental)

    /// Records the stream with one ffmpeg process that copies packets and keeps source timestamps,
    /// avoiding the separate video/audio files and estimated retiming used by the segment path.
    /// A second output from that process writes a periodic preview frame that feeds break and
    /// person detection without opening a duplicate HLS session.
    private func recordSinglePass(playlist: Playlist) async throws {
        addLog("Single-pass recording enabled; segment preview buffer is skipped for this session")
        var sessionProgress = SinglePassSessionProgress()
        while true {
            sessionProgress.beginFile()
            let outcome = try await withSinglePassCleanup {
                try await startSinglePassFile(playlist: playlist)
                return try await superviseSinglePassFile(sessionProgress: &sessionProgress)
            } cleanup: {
                await stopSinglePassProcesses()
            }
            if let path = currentWorkingFilename,
               let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber {
                filesize = size.intValue
                sessionProgress.observeFile(durationSeconds: duration, filesizeBytes: filesize)
                sessionFilesizeBytes = sessionProgress.filesizeBytes
            }
            switch outcome {
            case .ended:
                return
            case .rollover:
                if let reason = Self.sessionLimitReason(
                    durationSeconds: sessionProgress.durationSeconds,
                    filesizeBytes: sessionProgress.filesizeBytes,
                    config: config
                ) {
                    pauseForSessionLimit(reason: reason)
                    return
                }
                try await nextFile()
            case .sessionLimit(let reason):
                pauseForSessionLimit(reason: reason)
                return
            }
        }
    }

    private enum SinglePassOutcome {
        case ended
        case rollover
        case sessionLimit(String)
    }

    private enum SinglePassFailure: Error {
        case inputAccessDenied
    }

    static func shouldFallbackFromSinglePass(errorLines: [String]) -> Bool {
        errorLines.contains { line in
            let normalized = line.lowercased()
            return normalized.contains("403")
                && (normalized.contains("forbidden") || normalized.contains("access denied"))
        }
    }

    static func singlePassRecordingArguments(
        playlist: Playlist,
        userAgent: String,
        cookies: String,
        workingPath: String,
        previewPath: String? = nil
    ) -> [String] {
        var headers = [
            "X-Requested-With: XMLHttpRequest",
            "Accept: application/vnd.apple.mpegurl, application/x-mpegURL, video/mp2t, video/mp4, */*",
            "Cache-Control: no-cache",
            "Pragma: no-cache",
        ]
        if !cookies.isEmpty {
            headers.insert("Cookie: \(cookies)", at: 0)
        }
        let inputOptions = [
            "-user_agent", userAgent,
            "-headers", headers.joined(separator: "\r\n") + "\r\n",
            "-allowed_extensions", "ALL",
            "-f", "hls",
        ]
        var args = ["-hide_banner", "-nostdin", "-loglevel", "error"]
            + inputOptions + ["-i", playlist.playlistURL]
        if let audioURL = playlist.audioPlaylistURL {
            args += inputOptions + ["-i", audioURL, "-map", "0:v:0", "-map", "1:a:0?"]
        } else {
            args += ["-map", "0:v:0", "-map", "0:a:0?"]
        }
        args += [
            "-copyts", "-start_at_zero", "-fflags", "+genpts", "-c", "copy",
            "-movflags", "+frag_keyframe+empty_moov+default_base_moof",
            "-f", "mp4", "-y", workingPath,
        ]
        if let previewPath {
            args += [
                "-map", "0:v:0", "-an", "-vf", "fps=1/5", "-update", "1",
                "-q:v", "5", "-f", "image2", "-y", previewPath,
            ]
        }
        return args
    }

    private func startSinglePassFile(playlist: Playlist) async throws {
        if pendingFilenameBase == nil {
            pendingFilenameBase = try generateFilename()
            sequence += 1
        }
        guard let filenameBase = pendingFilenameBase else {
            throw ChaturbateError.fileError("No pending filename available")
        }
        pendingFilenameBase = nil
        try await createNewFile(filename: filenameBase, fileExtension: "mp4", singlePass: true)
        guard let workingPath = currentWorkingFilename else {
            throw ChaturbateError.fileError("Single-pass working file missing")
        }

        let userAgent = appConfig.getUserAgent()
        let previewPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctbdvr-preview-\(UUID().uuidString).jpg").path
        singlePassPreviewPath = previewPath

        let relay = LocalHLSRelay(httpClient: mediaHTTPClient, channel: config.username, consumer: .recording)
        _ = try await relay.start()
        singlePassRelay = relay
        let relayPlaylist = Playlist(
            playlistURL: try relay.localURL(for: playlist.playlistURL),
            audioPlaylistURL: try playlist.audioPlaylistURL.map { try relay.localURL(for: $0) },
            rootURL: playlist.rootURL,
            resolution: playlist.resolution,
            framerate: playlist.framerate,
            codecs: playlist.codecs,
            audioLikelyPresent: playlist.audioLikelyPresent
        )
        let recordArgs = Self.singlePassRecordingArguments(
            playlist: relayPlaylist,
            userAgent: userAgent,
            cookies: "",
            workingPath: workingPath,
            previewPath: previewPath
        )
        let recordLogPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("ctbdvr-singlepass-\(UUID().uuidString).log").path
        singlePassRecordLogPath = recordLogPath
        singlePassProcess = try launchSinglePassFFmpeg(arguments: recordArgs, errorLogPath: recordLogPath)
        addLog("Single-pass ffmpeg started; preview output sampling every 5s")
    }

    private func launchSinglePassFFmpeg(arguments: [String], errorLogPath: String? = nil) throws -> Process {
        guard let ffmpegPath = resolveFFMPEGPath() else {
            throw ChaturbateError.fileError("ffmpeg not found; single-pass recording requires ffmpeg")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if let errorLogPath {
            // Keep ffmpeg's stderr so a failed session explains itself in the activity log.
            FileManager.default.createFile(atPath: errorLogPath, contents: nil)
            if let handle = FileHandle(forWritingAtPath: errorLogPath) {
                process.standardError = handle
            }
        }
        try process.run()
        return process
    }

    /// Last few lines of the record ffmpeg's stderr, for diagnosing a failed session.
    private func singlePassErrorTail() -> [String] {
        guard let path = singlePassRecordLogPath,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return []
        }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return Array(lines.filter { !$0.isEmpty }.suffix(5))
    }

    /// Returns when the session ends or the file should roll over. Throws on stalls and unexpected exits.
    private func superviseSinglePassFile(sessionProgress: inout SinglePassSessionProgress) async throws -> SinglePassOutcome {
        guard let recordProcess = singlePassProcess, let workingPath = currentWorkingFilename else {
            throw ChaturbateError.fileError("Single-pass recording is not running")
        }
        let stallTimeoutSeconds = 45.0
        let startedAt = Date()
        var lastSize = -1
        var lastSizeChangedAt = Date()
        var lastAnalysisAt = startedAt

        while !Task.isCancelled && (config.isAutoRecordEnabled || isManualRecordingRequest) && !shouldBlockRecordingThisSession && (appConfig.recordingEnabled || isManualRecordingRequest) {
            if breakEnforced {
                throw ChaturbateError.recordingBreakHold(
                    pendingBreakOfflineReason ?? "Break detection: automatic recording remains held"
                )
            }
            if let failure = singlePassRelay?.recordingFailure {
                addLog("Recording media session ended: \(failure.localizedDescription)")
                throw failure
            }
            try ensureRecordingStorageAvailable(force: false)

            let attributes = try? FileManager.default.attributesOfItem(atPath: workingPath)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            if size != lastSize {
                lastSize = size
                lastSizeChangedAt = Date()
            } else if Date().timeIntervalSince(lastSizeChangedAt) > stallTimeoutSeconds {
                addLog("Single-pass file stopped growing for \(Int(stallTimeoutSeconds))s; ending session")
                throw ChaturbateError.networkError("Single-pass recording stalled")
            }
            filesize = size
            duration = max(0, Date().timeIntervalSince(startedAt))
            sessionProgress.observeFile(durationSeconds: duration, filesizeBytes: size)
            sessionDurationSeconds = sessionProgress.durationSeconds
            sessionFilesizeBytes = sessionProgress.filesizeBytes
            // The Recordings tab reads size and duration from the ledger, so keep it current while recording.
            await persistRecordingProgressIfNeeded(force: false)

            if let reason = Self.sessionLimitReason(
                durationSeconds: sessionDurationSeconds, filesizeBytes: sessionFilesizeBytes, config: config
            ) {
                return .sessionLimit(reason)
            }

            if !recordProcess.isRunning {
                let status = recordProcess.terminationStatus
                addLog("Single-pass ffmpeg exited with status \(status)")
                if let failure = singlePassRelay?.recordingFailure {
                    addLog("Recording media session ended: \(failure.localizedDescription)")
                    throw failure
                }
                let errorLines = singlePassErrorTail()
                for line in errorLines {
                    addLog("ffmpeg: \(line)")
                }
                if Self.shouldFallbackFromSinglePass(errorLines: errorLines) {
                    throw SinglePassFailure.inputAccessDenied
                }
                // A zero exit with real output usually means the stream ended cleanly.
                if status == 0, size > 0 {
                    throw ChaturbateError.channelOffline
                }
                throw ChaturbateError.networkError("Single-pass ffmpeg exited with status \(status) and wrote \(size) bytes")
            }

            if shouldSwitchFile() {
                addLog("Single-pass file reached the configured size or duration limit; rolling to a new file")
                return .rollover
            }

            if Date().timeIntervalSince(lastAnalysisAt) >= 5, let frame = loadSinglePassPreviewFrame() {
                lastAnalysisAt = Date()
                saveSinglePassThumbnail(frame)
                _ = await analyzeBreakFrameAndEvaluate(frame)
            }

            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return .ended
    }

    private func stopSinglePassProcesses() async {
        let recordProcess = singlePassProcess
        singlePassProcess = nil

        let processes = [recordProcess].compactMap { $0 }
        for process in processes where process.isRunning {
            process.interrupt()
        }
        await waitForFFmpegProcessesToExit(processes, timeout: 5)

        for process in processes where process.isRunning {
            addLog("Single-pass ffmpeg did not exit after SIGINT; terminating")
            process.terminate()
        }
        await waitForFFmpegProcessesToExit(processes, timeout: 2)

        for process in processes where process.isRunning {
            addLog("Single-pass ffmpeg did not exit after SIGTERM; sending SIGKILL")
            if Darwin.kill(process.processIdentifier, SIGKILL) != 0 {
                addLog("Could not send SIGKILL to single-pass ffmpeg process \(process.processIdentifier)")
            }
        }
        await waitForFFmpegProcessesToExit(processes, timeout: 2)
        for process in processes where process.isRunning {
            addLog("Single-pass ffmpeg process \(process.processIdentifier) is still running after SIGKILL")
        }

        if let previewPath = singlePassPreviewPath {
            try? FileManager.default.removeItem(atPath: previewPath)
        }
        singlePassPreviewPath = nil

        if let recordLogPath = singlePassRecordLogPath {
            try? FileManager.default.removeItem(atPath: recordLogPath)
        }
        singlePassRecordLogPath = nil
        singlePassRelay?.stop()
        singlePassRelay = nil
    }

    private func waitForFFmpegProcessesToExit(_ processes: [Process], timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while processes.contains(where: \.isRunning) && Date() < deadline {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                    continuation.resume()
                }
            }
        }
    }

    private func loadSinglePassPreviewFrame() -> CGImage? {
        guard let path = singlePassPreviewPath, FileManager.default.fileExists(atPath: path),
              let image = NSImage(contentsOfFile: path) else {
            return nil
        }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private func saveSinglePassThumbnail(_ cgImage: CGImage) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let thumbnailsDir = appSupport.appendingPathComponent("ChaturbateDVR").appendingPathComponent("thumbnails")
        try? FileManager.default.createDirectory(at: thumbnailsDir, withIntermediateDirectories: true)

        let newThumbnailPath = thumbnailsDir.appendingPathComponent("\(config.username)_thumb.jpg").path
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let jpegData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.70]) else {
            return
        }
        if let oldPath = thumbnailPath, oldPath != newThumbnailPath {
            try? FileManager.default.removeItem(atPath: oldPath)
        }
        do {
            try jpegData.write(to: URL(fileURLWithPath: newThumbnailPath))
            thumbnailPath = newThumbnailPath
        } catch {
            addLog("Single-pass thumbnail write failed: \(error.localizedDescription)")
        }
    }

    private func watchSegments(playlist initialPlaylist: Playlist) async throws {
        var playlist = initialPlaylist
        var lastVideoSeq = -1
        var lastAudioSeq = -1
        let httpClient = mediaHTTPClient
        let recordingStartedAt = Date()
        let noSegmentTimeoutSeconds = 45.0 // Alert if no segments after 45 seconds
        var emptySegmentCount = 0
        var lastProgressAt = Date()
        var stallHealAttempts = 0
        var lastStallHealAt: Date?
        var streamAccessRefreshes = 0
        
        while !Task.isCancelled && (config.isAutoRecordEnabled || isManualRecordingRequest) && !shouldBlockRecordingThisSession && (appConfig.recordingEnabled || isManualRecordingRequest) {
            // Exit recording if break detection has been triggered (still frame, no person, etc)
            if breakEnforced {
                throw ChaturbateError.recordingBreakHold(
                    pendingBreakOfflineReason ?? "Break detection: automatic recording remains held"
                )
            }

            // A stalled playlist keeps answering without new segments, so nothing else ends the session.
            // Check status and refresh the playlist in place; the file stays open unless the channel went private or offline.
            if Date().timeIntervalSince(lastProgressAt) > Self.stallHealThresholdSeconds {
                if let lastHeal = lastStallHealAt, Date().timeIntervalSince(lastHeal) > Self.stallHealBudgetResetSeconds {
                    stallHealAttempts = 0
                }
                guard stallHealAttempts < Self.maxStallHealAttempts else {
                    addLog("Stream stalled and \(stallHealAttempts) in-place heal attempts failed; ending session to split the file")
                    throw ChaturbateError.networkError("Stream stalled without new segments")
                }
                stallHealAttempts += 1
                lastStallHealAt = Date()
                playlist = try await healStalledRecording(attempt: stallHealAttempts, previous: playlist)
                lastProgressAt = Date()
            }
            
            // A transient playlist timeout must not end the session; the file stays open.
            // Stall healing below still bounds how long we retry.
            let content: String
            do {
                content = try await withRequestSlot(priority: .high) {
                    try await httpClient.get(playlist.playlistURL)
                }
            } catch let error as ChaturbateError {
                switch error {
                case .privateStream, .channelAway, .channelHidden, .channelOffline:
                    // Short private/offline reports are often failed requests; keep the file open unless it persists.
                    playlist = try await awaitReturnFromPrivateOrOffline(after: error)
                    continue
                case .streamAccessExpired:
                    streamAccessRefreshes += 1
                    guard streamAccessRefreshes <= 3 else {
                        throw error
                    }
                    let delayNanoseconds = UInt64(2 << (streamAccessRefreshes - 1)) * 1_000_000_000
                    addLog("Stream access token expired; refreshing signed playlist after \(delayNanoseconds / 1_000_000_000)s (attempt \(streamAccessRefreshes)/3)")
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                    playlist = try await refreshExpiredStreamAccess()
                    continue
                case .sessionMissed:
                    // The session is gone; probe status once instead of repeating 403s.
                    streamAccessRefreshes += 1
                    guard streamAccessRefreshes <= 3 else {
                        throw error
                    }
                    addLog("Media server reported session_missed; checking channel status")
                    do {
                        playlist = try await refreshExpiredStreamAccess()
                    } catch let statusError as ChaturbateError {
                        switch statusError {
                        case .privateStream, .channelAway, .channelHidden, .channelOffline:
                            playlist = try await awaitReturnFromPrivateOrOffline(after: statusError)
                        default:
                            throw statusError
                        }
                    }
                    continue
                default:
                    addLog("Playlist fetch failed (\(error.localizedDescription)); retrying in place")
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
            } catch {
                addLog("Playlist fetch failed (\(error.localizedDescription)); retrying in place")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            try await refreshActiveInitSegment(
                mediaPlaylistContent: content,
                playlistURL: playlist.playlistURL,
                httpClient: httpClient,
                priority: .high
            )
            let segments = try M3U8Parser.parseMediaPlaylist(content)

            if lastVideoSeq == -1, let latestSequence = segments.last?.sequenceNumber {
                // On startup, begin from the latest published segment to avoid
                // failing on older entries that may already be expired.
                lastVideoSeq = max(-1, latestSequence - 1)
            }
            
            var processedAnySegment = false
            for segment in segments {
                if Task.isCancelled || (!config.isAutoRecordEnabled && !isManualRecordingRequest) || shouldBlockRecordingThisSession {
                    throw ChaturbateError.paused
                }
                if !appConfig.recordingEnabled && !isManualRecordingRequest {
                    break
                }
                
                let seq = segment.sequenceNumber
                if seq == -1 || seq <= lastVideoSeq {
                    continue
                }
                lastVideoSeq = seq
                processedAnySegment = true

                let segmentURL = resolveSegmentURL(segment.uri, playlistURL: playlist.playlistURL)
                
                // Download segment with retry
                do {
                    let segmentData = try await downloadSegmentWithRetry(
                        httpClient: httpClient,
                        url: segmentURL,
                        maxRetries: 3,
                        priority: .high
                    )
                    try await handleSegment(data: segmentData, duration: segment.duration)
                } catch {
                    // Segment-level offline/private/403 responses are treated like CDN expiry; the playlist
                    // fetch on the next loop still ends the session if the channel really went private or offline.
                    if Self.isSegmentUnavailableError(error) {
                        if let freshData = await refetchExpiredSegmentData(
                            sequenceNumber: seq,
                            playlistURL: playlist.playlistURL,
                            httpClient: httpClient
                        ) {
                            addLog("Segment #\(seq) recovered from a refreshed playlist entry")
                            try await handleSegment(data: freshData, duration: segment.duration)
                            continue
                        }
                        addLog("⚠️ Segment #\(seq) unavailable from CDN (\(error.localizedDescription)); skipping to maintain recording continuity")
                        recordSkippedVideoSegment(duration: segment.duration)
                        continue
                    }
                    // Check if this is a cache expiration error
                    let errorDesc = error.localizedDescription.lowercased()
                    if errorDesc.contains("cache_expired") || errorDesc.contains("w3:") {
                        // Expired signed URLs usually recover with a fresh playlist entry.
                        if let freshData = await refetchExpiredSegmentData(
                            sequenceNumber: seq,
                            playlistURL: playlist.playlistURL,
                            httpClient: httpClient
                        ) {
                            addLog("Segment #\(seq) recovered from a refreshed playlist entry")
                            try await handleSegment(data: freshData, duration: segment.duration)
                            continue
                        }
                        // Segment is unrecoverable; skip it and record the gap so its timeline jump is not treated as a discontinuity.
                        addLog("⚠️ Segment #\(seq) expired from CDN cache; skipping to maintain recording continuity")
                        recordSkippedVideoSegment(duration: segment.duration)
                        continue
                    }
                    // Persistent network failures after retries skip the segment with a gap instead of
                    // ending the session; the playlist fetch still detects real offline/private transitions.
                    if let freshData = await refetchExpiredSegmentData(
                        sequenceNumber: seq,
                        playlistURL: playlist.playlistURL,
                        httpClient: httpClient
                    ) {
                        addLog("Segment #\(seq) recovered from a refreshed playlist entry")
                        try await handleSegment(data: freshData, duration: segment.duration)
                        continue
                    }
                    addLog("⚠️ Segment #\(seq) failed after retries (\(error.localizedDescription)); skipping to keep the file open")
                    recordSkippedVideoSegment(duration: segment.duration)
                    continue
                }
            }

            if let audioPlaylistURL = activeAudioPlaylistURL {
                // An audio playlist failure must not end the session on its own; the video
                // playlist path owns the private/offline grace window. Skip this audio cycle instead.
                let audioContent: String
                do {
                    audioContent = try await withRequestSlot(priority: .high) {
                        try await httpClient.get(audioPlaylistURL)
                    }
                } catch {
                    if Task.isCancelled || (!config.isAutoRecordEnabled && !isManualRecordingRequest) || shouldBlockRecordingThisSession {
                        throw error
                    }
                    if let cbError = error as? ChaturbateError,
                       case .streamAccessExpired = cbError {
                        streamAccessRefreshes += 1
                        guard streamAccessRefreshes <= 3 else {
                            throw error
                        }
                        let delayNanoseconds = UInt64(2 << (streamAccessRefreshes - 1)) * 1_000_000_000
                        addLog("Audio stream access token expired; refreshing signed playlists after \(delayNanoseconds / 1_000_000_000)s (attempt \(streamAccessRefreshes)/3)")
                        try await Task.sleep(nanoseconds: delayNanoseconds)
                        playlist = try await refreshExpiredStreamAccess()
                        continue
                    }
                    addLog("Audio playlist fetch failed (\(error.localizedDescription)); retrying next cycle without ending the file")
                    audioContent = ""
                }
                let audioSegments: [MediaSegment]
                if audioContent.isEmpty {
                    audioSegments = []
                } else {
                    try await refreshActiveAudioInitSegment(
                        mediaPlaylistContent: audioContent,
                        playlistURL: audioPlaylistURL,
                        httpClient: httpClient,
                        priority: .high
                    )
                    audioSegments = try M3U8Parser.parseMediaPlaylist(audioContent)
                }

                if lastAudioSeq == -1, let latestAudioSequence = audioSegments.last?.sequenceNumber {
                    // Align startup behavior with video to avoid immediate stale-segment fetches.
                    lastAudioSeq = max(-1, latestAudioSequence - 1)
                }

                for segment in audioSegments {
                    if Task.isCancelled || (!config.isAutoRecordEnabled && !isManualRecordingRequest) || shouldBlockRecordingThisSession {
                        throw ChaturbateError.paused
                    }
                    if !appConfig.recordingEnabled && !isManualRecordingRequest {
                        break
                    }

                    let seq = segment.sequenceNumber
                    if seq == -1 || seq <= lastAudioSeq {
                        continue
                    }

                    let segmentURL = resolveSegmentURL(segment.uri, playlistURL: audioPlaylistURL)
                    
                    do {
                        let audioData = try await downloadSegmentWithRetry(
                            httpClient: httpClient,
                            url: segmentURL,
                            maxRetries: 2,
                            updateStreamHealth: false,
                            priority: .high
                        )

                        let appended = try await handleAudioSegment(data: audioData, duration: segment.duration)
                        if appended {
                            lastAudioSeq = seq
                        } else {
                            // Keep this segment for the next polling cycle so audio stays aligned with video.
                            break
                        }
                    } catch {
                        // Check if this is a cache expiration error
                        let errorDesc = error.localizedDescription.lowercased()
                        if errorDesc.contains("cache_expired") || errorDesc.contains("w3:") {
                            // Audio segment has expired from CDN cache; skip it and continue with next segment
                            addLog("⚠️ Audio segment #\(seq) expired from CDN cache; skipping")
                            continue
                        }
                        // Other audio errors should fail the recording
                        throw error
                    }
                }

            }
            
            // Detect if we're stuck with no segments (indicates potential stream issue)
            if !processedAnySegment {
                emptySegmentCount += 1
                let timeSinceStart = Date().timeIntervalSince(recordingStartedAt)
                
                if timeSinceStart > noSegmentTimeoutSeconds && emptySegmentCount > 5 {
                    addLog("⚠️ No segments downloaded after \(Int(timeSinceStart))s (\(emptySegmentCount) empty cycles); stream may have stalled")
                }
            } else {
                emptySegmentCount = 0
                lastProgressAt = Date()
            }
            
            // Periodic audio/video sync diagnostics (every 30 seconds)
            let now = Date()
            if now.timeIntervalSince(lastSyncDiagnosticLogAt) >= 30 {
                lastSyncDiagnosticLogAt = now
                if activeAudioPlaylistURL != nil {
                    let mediaVideo = duration + skippedVideoSecondsInFile
                    let audioLead = currentAudioDuration - mediaVideo
                    let syncStatus = audioLead > Self.maxAudioLeadSeconds ? "⚠️ DRIFT" : "✓"
                    addLog("[sync-diag] \(syncStatus) Video: \(String(format: "%.1f", mediaVideo))s (holes \(String(format: "%.1f", skippedVideoSecondsInFile))s), Audio: \(String(format: "%.1f", currentAudioDuration))s (dropped \(String(format: "%.1f", droppedAudioSecondsInFile))s), Lead: \(String(format: "%.2f", audioLead))s, Max: \(String(format: "%.2f", maxAudioLeadObserved))s, Drifts: \(audioVideoSyncDriftDetections)")
                }
            }
            
            streamAccessRefreshes = 0
            try await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
        }

        // Log sync drift summary if any drift was detected
        if audioVideoSyncDriftDetections > 0 {
            addLog("[AUDIO-SYNC-DRIFT] Detected \(audioVideoSyncDriftDetections) sync drift event(s) during this session; if file has audio/video sync issues, it may need manual remux with sync correction")
        }

        if !appConfig.recordingEnabled && !Task.isCancelled && config.isAutoRecordEnabled && !shouldBlockRecordingThisSession && !isManualRecordingRequest {
            addLog("Recording globally disabled, waiting for recording to be re-enabled")
        }
    }

    private func refreshExpiredStreamAccess() async throws -> Playlist {
        let stream = try await withRequestSlot(priority: .high) {
            try await client.getStream(username: config.username)
        }
        let refreshed = try await withRequestSlot(priority: .high) {
            try await client.getPlaylist(
                hlsSource: stream.hlsSource,
                resolution: config.resolution,
                framerate: config.framerate
            )
        }
        liveStreamURL = stream.hlsSource
        activeAudioPlaylistURL = refreshed.audioPlaylistURL
        addLog("Refreshed stream access and signed playlists")
        return refreshed
    }

    /// Re-checks channel status after a stall. Throws offline/private so the caller splits as before;
    /// otherwise returns a refreshed playlist and keeps the current file open.
    private func healStalledRecording(attempt: Int, previous: Playlist) async throws -> Playlist {
        addLog("⚠️ No new segments for \(Int(Self.stallHealThresholdSeconds)) s; checking channel status (attempt \(attempt)/\(Self.maxStallHealAttempts))")

        let stream: Stream
        do {
            stream = try await withRequestSlot(priority: .high) {
                try await client.getStream(username: config.username)
            }
        } catch let error as ChaturbateError {
            switch error {
            case .privateStream:
                addLog("Channel went private during stall; ending session")
                throw error
            case .channelAway:
                addLog("Performer went away during stall; ending session")
                throw error
            case .channelHidden:
                addLog("Channel became hidden during stall; ending session")
                throw error
            case .channelOffline:
                addLog("Channel went offline during stall; ending session")
                throw error
            default:
                addLog("Status check failed during stall (\(error.localizedDescription)); will retry")
                return previous
            }
        } catch {
            addLog("Status check failed during stall (\(error.localizedDescription)); will retry")
            return previous
        }

        liveStreamURL = stream.hlsSource
        markChannelValid()

        let refreshed = try await withRequestSlot(priority: .high) {
            try await client.getPlaylist(
                hlsSource: stream.hlsSource,
                resolution: config.resolution,
                framerate: config.framerate
            )
        }
        activeAudioPlaylistURL = refreshed.audioPlaylistURL
        addLog("Channel still online and public; resuming in the same file")
        return refreshed
    }

    private func awaitReturnFromPrivateOrOffline(after error: ChaturbateError) async throws -> Playlist {
        let deadline = Date().addingTimeInterval(Self.privateOfflineGraceSeconds)
        addLog("⚠️ \(error.localizedDescription) reported mid-recording; keeping the file open and rechecking every \(Int(Self.privateOfflineRecheckSeconds))s for up to \(Int(Self.privateOfflineGraceSeconds / 60)) min")
        while Date() < deadline {
            try await Task.sleep(nanoseconds: UInt64(Self.privateOfflineRecheckSeconds * 1_000_000_000))
            if Task.isCancelled || (!config.isAutoRecordEnabled && !isManualRecordingRequest) || shouldBlockRecordingThisSession {
                throw error
            }
            do {
                let stream = try await withRequestSlot(priority: .high) {
                    try await client.getStream(username: config.username)
                }
                liveStreamURL = stream.hlsSource
                markChannelValid()
                markChannelOnlineNow()
                let refreshed = try await withRequestSlot(priority: .high) {
                    try await client.getPlaylist(
                        hlsSource: stream.hlsSource,
                        resolution: config.resolution,
                        framerate: config.framerate
                    )
                }
                activeAudioPlaylistURL = refreshed.audioPlaylistURL
                addLog("Channel is back online and public; resuming in the same file")
                return refreshed
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                continue
            }
        }
        addLog("Channel still private or offline after \(Int(Self.privateOfflineGraceSeconds / 60)) min; ending session to split the file")
        throw error
    }

    private func resolveSegmentURL(_ uri: String, playlistURL: String) -> String {
        if uri.hasPrefix("http://") || uri.hasPrefix("https://") {
            return uri
        }

        guard let baseURL = URL(string: playlistURL),
              let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL else {
            return uri
        }

        return resolved.absoluteString
    }
    
    private func downloadSegmentWithRetry(
        httpClient: HTTPClient,
        url: String,
        maxRetries: Int,
        allowPaused: Bool = false,
        updateStreamHealth: Bool = true,
        priority: RequestPriority = .normal
    ) async throws -> Data {
        var lastError: Error?
        
        for attempt in 1...maxRetries {
            if Task.isCancelled || (!allowPaused && !isManualRecordingRequest && (!config.isAutoRecordEnabled || shouldBlockRecordingThisSession)) {
                throw ChaturbateError.paused
            }

            do {
                let data = try await withRequestSlot(priority: priority) {
                    try await httpClient.getData(url)
                }
                try validateDownloadedSegmentPayload(data, url: url)
                if updateStreamHealth, attempt > 1 {
                    segmentRetryCount += (attempt - 1)
                }
                if updateStreamHealth {
                    noteSuccessfulSegmentDownload(attempt: attempt)
                }
                return data
            } catch {
                if Task.isCancelled || (!allowPaused && !isManualRecordingRequest && (!config.isAutoRecordEnabled || shouldBlockRecordingThisSession)) {
                    throw ChaturbateError.paused
                }
                
                // Retries never recovered an expired segment in practice and each one
                // costs ~20s of falling further behind the live edge, so fail fast.
                // A 403 on a media segment usually means its signed URL expired, not that the
                // channel went private, so it is surfaced to the caller without retrying.
                if Self.isSegmentUnavailableError(error) {
                    throw error
                }
                let errorDesc = error.localizedDescription.lowercased()
                if errorDesc.contains("cache_expired") || errorDesc.contains("w3:") {
                    addLog("Segment expired from CDN cache; not retrying")
                    throw error
                }
                
                lastError = error
                if updateStreamHealth {
                    degradedRecoveryStartedAt = nil
                }
                if updateStreamHealth, attempt < maxRetries {
                    addLog("Segment download failed (attempt \(attempt)/\(maxRetries)); retrying")
                }
                
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
        }

        if updateStreamHealth {
            noteFailedSegmentDownload()
            addLog("Segment download failed after \(maxRetries) attempts")
        }
        
        throw lastError ?? ChaturbateError.networkError("Failed to download segment")
    }

    private func validateDownloadedSegmentPayload(_ data: Data, url: String) throws {
        guard !data.isEmpty else {
            throw ChaturbateError.parsingError("Empty segment payload")
        }

        if looksLikeTransportStreamPayload(data) || looksLikeFragmentedMP4Payload(data) {
            return
        }

        let hint = suspiciousPayloadHint(data)
        let reason = hint.map { "Invalid media payload (\($0))" } ?? "Invalid media payload"
        throw ChaturbateError.parsingError("\(reason) from \(url)")
    }

    private func looksLikeTransportStreamPayload(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(188 * 6))
        guard bytes.count >= 188 * 3 else {
            return false
        }

        let maxOffset = min(187, bytes.count - (188 * 3))
        for offset in 0...maxOffset {
            if bytes[offset] == 0x47,
               bytes[offset + 188] == 0x47,
               bytes[offset + (188 * 2)] == 0x47 {
                return true
            }
        }

        return false
    }

    private func looksLikeFragmentedMP4Payload(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(4096))
        guard bytes.count >= 8 else {
            return false
        }

        let allowedTypes: Set<String> = ["styp", "sidx", "moof", "mdat", "free", "skip", "prft", "emsg"]
        var offset = 0
        var sawFragmentBox = false
        var boxCount = 0

        while offset + 8 <= bytes.count && boxCount < 8 {
            let size32 = Int(readUInt32(bytes, at: offset))
            if size32 == 0 {
                break
            }

            var boxSize = size32
            var headerSize = 8
            if size32 == 1 {
                guard offset + 16 <= bytes.count else { return false }
                let size64 = Int(readUInt64(bytes, at: offset + 8))
                guard size64 >= 16 else { return false }
                boxSize = size64
                headerSize = 16
            }

            guard boxSize >= headerSize else { return false }

            let typeRange = (offset + 4)..<(offset + 8)
            let type = String(bytes: bytes[typeRange], encoding: .ascii) ?? ""
            guard allowedTypes.contains(type) else {
                return false
            }

            if type == "moof" || type == "mdat" {
                sawFragmentBox = true
            }

            boxCount += 1

            if offset + boxSize > bytes.count {
                return sawFragmentBox
            }

            offset += boxSize
        }

        return sawFragmentBox
    }

    private func suspiciousPayloadHint(_ data: Data) -> String? {
        let preview = String(decoding: data.suffix(256), as: UTF8.self)
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))

        guard !preview.isEmpty else {
            return nil
        }

        // Extract specific error codes (e.g., "w3: cache_expired", "1020", etc.)
        if let errorMatch = preview.range(of: "w3:\\s*\\w+", options: .regularExpression) {
            return String(preview[errorMatch])
        }
        
        if preview.localizedCaseInsensitiveContains("cache")
            || preview.localizedCaseInsensitiveContains("error")
            || preview.localizedCaseInsensitiveContains("html") {
            return preview.prefix(100).trimmingCharacters(in: .whitespaces)
        }

        return nil
    }

    private func markOfflineAndClearDegradedState() {
        let holdForBreak = Self.shouldHoldRecordingSessionAfterBreak(
            breakEnforced: breakEnforced,
            pendingReason: pendingBreakOfflineReason
        )
        recordingOfflineConfirmation.reset()
        markChannelOffline()
        liveStreamURL = nil
        preserveNoPersonStateAcrossTransientOffline()
        clearDegradedState()
        
        // Clean up manual recording state on offline transition
        if isUsingTemporarySlot {
            if let slotID = manualRecordingSlotID {
                Task {
                    await self.manualRecordingSlotManager.releaseSlot(slotID: slotID)
                }
                manualRecordingSlotID = nil
            }
            isUsingTemporarySlot = false
        }
        
        // Always clear manual recording request when channel goes offline.
        // Manual recordings are one-time per online session - once the channel goes offline,
        // the manual recording request is consumed and won't repeat when it comes back online.
        isManualRecordingRequest = false
        
        if holdForBreak {
            // No-person and break detection hold the session. Do not let auto-record
            // immediately restart when the stream is still in the same online session.
            shouldBlockRecordingThisSession = true
        } else {
            // Ordinary channel status transitions clear session blocks so auto-recording
            // can resume after the channel goes offline and comes back online.
            shouldBlockRecordingThisSession = false
        }
        
        // Also clear session limit pause so it can record fresh when it comes back
        if isPausedBySessionLimit && config.isAutoRecordEnabled {
            // Only clear if it's not manually disabled; manual disables take precedence
            isPausedBySessionLimit = false
            shouldBlockRecordingThisSession = false
            sessionDurationSeconds = 0
            sessionFilesizeBytes = 0
            sessionStartedAt = nil
            addLog("Channel went offline - session limit pause cleared, ready to record on next session")
        } else if isPausedBySessionLimit && !config.isAutoRecordEnabled {
            // Clear the session limit flag but keep the manual disable
            isPausedBySessionLimit = false
            shouldBlockRecordingThisSession = false
            sessionDurationSeconds = 0
            sessionFilesizeBytes = 0
            sessionStartedAt = nil
        }
    }

    private func markPrivateAndClearDegradedState() {
        markOfflineAndClearDegradedState()
        isPrivate = true
    }

    private func markAwayAndClearDegradedState() {
        markOfflineAndClearDegradedState()
        isAway = true
    }

    private func markHiddenAndClearDegradedState() {
        markOfflineAndClearDegradedState()
        isHidden = true
    }

    private func clearDegradedState() {
        consecutiveSegmentFailures = 0
        lastSegmentFailureAt = nil
        degradedRecoveryStartedAt = nil
    }

    private func clearActiveRecordingTransientFailureState() {
        activeRecordingTransientFailureCount = 0
        activeRecordingTransientFailureStartedAt = nil
    }

    private func shouldForceOfflineForActiveRecordingTransientFailure() -> Bool {
        let now = Date()
        let windowSeconds = activeRecordingTransientFailureStartedAt.map { now.timeIntervalSince($0) } ?? 0
        if activeRecordingTransientFailureStartedAt == nil || windowSeconds > Self.activeRecordingTransientFailureWindowSeconds {
            activeRecordingTransientFailureCount = 1
            activeRecordingTransientFailureStartedAt = now
        } else {
            activeRecordingTransientFailureCount += 1
        }

        let shouldForceOffline = Self.shouldTreatTransientRecordingFailureAsOffline(
            consecutiveFailures: activeRecordingTransientFailureCount,
            failureWindowSeconds: windowSeconds
        )

        if shouldForceOffline {
            clearActiveRecordingTransientFailureState()
        }
        return shouldForceOffline
    }

    static func shouldTreatTransientRecordingFailureAsOffline(consecutiveFailures: Int, failureWindowSeconds: TimeInterval) -> Bool {
        guard consecutiveFailures >= Self.activeRecordingTransientFailureThreshold else {
            return false
        }
        return failureWindowSeconds <= Self.activeRecordingTransientFailureWindowSeconds
    }

    private func noteFailedSegmentDownload() {
        consecutiveSegmentFailures += 1
        lastSegmentFailureAt = Date()
        degradedRecoveryStartedAt = nil
    }

    private func noteSuccessfulSegmentDownload(attempt: Int) {
        guard consecutiveSegmentFailures > 0 else {
            degradedRecoveryStartedAt = nil
            return
        }

        // Consider the stream healthy only when segments arrive without retries.
        guard attempt == 1 else {
            degradedRecoveryStartedAt = nil
            return
        }

        let now = Date()
        if let recoveryStart = degradedRecoveryStartedAt {
            if now.timeIntervalSince(recoveryStart) > Self.degradedRecoveryWindowSeconds {
                clearDegradedState()
                addLog("Cleared degraded status after 1 minute of stable segment downloads")
            }
            return
        }

        degradedRecoveryStartedAt = now
    }
    
    private func handleSegment(data: Data, duration: Double) async throws {
        if (!config.isAutoRecordEnabled && !isManualRecordingRequest) || shouldBlockRecordingThisSession {
            throw ChaturbateError.paused
        }
        try ensureRecordingStorageAvailable(force: false)

        let normalizedSegment = normalizeFragmentDecodeTimeIfNeeded(data)
        let normalizedSegmentData = normalizedSegment.data
        let hadPreviousDecodeStart = previousSegmentDecodeStartTime != nil
        let observedSegmentDuration = observedSegmentDurationFromDecodeStart(normalizedSegment.decodeStartTime)
        if activeInitSegmentData != nil,
           activeFragmentTimescale != nil,
           hadPreviousDecodeStart {
            if observedSegmentDuration == nil {
                consecutiveUnobservedFragmentTimings += 1
                if consecutiveUnobservedFragmentTimings >= 3 {
                    markCurrentRecordingTimingSuspect(reason: "fragment_timing_unobserved")
                }
            } else {
                consecutiveUnobservedFragmentTimings = 0
            }
        }
        let effectiveSegmentDuration = observedSegmentDuration ?? duration
        try validateSegmentTimeline(claimedDuration: duration, observedDuration: observedSegmentDuration)

        if pendingTimestampDiscontinuity && filesize > 0 {
            if Self.shouldRollToNewRecordingFileAfterStreamChange(filesizeBytes: filesize, durationSeconds: duration) {
                addLog("Timestamp discontinuity detected; dropping current segment and rolling to a new recording file")
                try await nextFile()
            } else {
                addLog("Timestamp discontinuity detected but current fragment is still too small; discarding the segment without creating a new file")
            }
            pendingTimestampDiscontinuity = false
            return
        }
        pendingTimestampDiscontinuity = false

        try await ensureCurrentFileOpenForWrite()

        guard let file = currentFile else {
            throw ChaturbateError.fileError("No file open")
        }

        if filesize == 0, let initData = activeInitSegmentData {
            try file.write(contentsOf: initData)
            filesize += initData.count
        }
        
        try file.write(contentsOf: normalizedSegmentData)

        let now = Date()
        
        filesize += normalizedSegmentData.count
        sessionFilesizeBytes += normalizedSegmentData.count
        self.duration += effectiveSegmentDuration
        sessionDurationSeconds += effectiveSegmentDuration
        appendSegmentToRecordingPreviewBuffer(data: normalizedSegmentData, duration: effectiveSegmentDuration)
        await persistRecordingProgressIfNeeded(force: false)
        
        if !isPausedBySessionLimit, let reason = Self.sessionLimitReason(
            durationSeconds: sessionDurationSeconds, filesizeBytes: sessionFilesizeBytes, config: config
        ) {
            pauseForSessionLimit(reason: reason)
            throw ChaturbateError.paused
        }
        
        // Generate thumbnail every 5 seconds
        if now.timeIntervalSince(lastThumbnailTime) >= 5.0 {
            lastThumbnailTime = now
            let thumbnailResult = await refreshLiveRecordingThumbnail()
            if thumbnailResult.success {
                await FileLogger.shared.logLiveThumbnailSuccess(channel: config.username)
            }
            if thumbnailResult.breakDetected {
                throw ChaturbateError.recordingBreakHold(
                    pendingBreakOfflineReason ?? "Break detection: automatic recording remains held"
                )
            }
        }
        
        addLog("Duration: \(formatDuration(self.duration)), Filesize: \(formatFilesize(filesize))")
        
        if shouldSwitchFile() {
            try await nextFile()
            addLog("Max filesize or duration exceeded, next file queued")
        }
    }

    private func recordSkippedVideoSegment(duration: Double) {
        pendingSkippedMediaSeconds += duration
        skippedVideoSecondsInFile += duration
        audioDropBudgetSeconds += duration
    }

    private func handleAudioSegment(data: Data, duration: Double) async throws -> Bool {
        guard activeAudioPlaylistURL != nil else {
            return false
        }

        try await ensureCurrentFileOpenForWrite()

        guard let audioFile = currentAudioFile else {
            return false
        }

        // The video timeline has a hole where segments were skipped. Drop the audio that covers the
        // same media time so audio stays aligned with the video that follows the hole.
        if audioDropBudgetSeconds > 0 {
            audioDropBudgetSeconds = max(0, audioDropBudgetSeconds - duration)
            currentAudioDuration += duration
            droppedAudioSecondsInFile += duration
            return true
        }

        // Compare against the media timeline (written video plus skipped holes), not just written video.
        let mediaVideoDuration = self.duration + skippedVideoSecondsInFile
        let projectedAudioDuration = currentAudioDuration + duration
        let videoWithLeadThreshold = mediaVideoDuration + Self.maxAudioLeadSeconds
        let audioLead = projectedAudioDuration - mediaVideoDuration
        
        if audioLead > maxAudioLeadObserved {
            maxAudioLeadObserved = audioLead
        }
        
        // A short lead is normal: the audio playlist can list a segment before the video playlist does.
        // Defer only briefly so video can catch up. A lead that persists past the cap is real drift,
        // so it is logged once and audio is written through rather than stalling the recording.
        if projectedAudioDuration > videoWithLeadThreshold {
            if audioVideoSyncSkippedSegments < Self.maxConsecutiveAudioDeferrals {
                audioVideoSyncSkippedSegments += 1
                if audioVideoSyncSkippedSegments == Self.maxConsecutiveAudioDeferrals {
                    audioVideoSyncDriftDetections += 1
                    addLog("[AUDIO-SYNC-DRIFT] Audio lead \(String(format: "%.2f", audioLead))s persisted for \(Self.maxConsecutiveAudioDeferrals) cycles; writing audio through")
                }
                return false
            }
        } else if audioVideoSyncSkippedSegments > 0 {
            audioVideoSyncSkippedSegments = 0
        }

        if currentAudioFilesize == 0, let initData = activeAudioInitSegmentData {
            try audioFile.write(contentsOf: initData)
            currentAudioFilesize += initData.count
        }

        try audioFile.write(contentsOf: data)
        currentAudioFilesize += data.count
        currentAudioDuration += duration
        return true
    }
    
    private func nextFile() async throws {
        closeCurrentFile(resetStats: true)
        pendingFilenameBase = try generateFilename()
        sequence += 1
    }

    private func ensureCurrentFileOpenForWrite() async throws {
        if currentFile != nil {
            return
        }

        if pendingFilenameBase == nil {
            pendingFilenameBase = try generateFilename()
            sequence += 1
        }

        guard let filenameBase = pendingFilenameBase else {
            throw ChaturbateError.fileError("No pending filename available")
        }

        let fileExtension = activeInitSegmentData == nil ? "ts" : "mp4"
        let isFirstFileInSession = (sequence == 1)
        try await createNewFile(filename: filenameBase, fileExtension: fileExtension)
        pendingFilenameBase = nil

        if isFirstFileInSession {
            addLog("Recording container selected: .\(fileExtension)")
        }
    }
    
    private func generateFilename() throws -> String {
        guard let streamedAt = streamedAt else {
            throw ChaturbateError.fileError("No stream start time")
        }
        
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy"
        let year = formatter.string(from: streamedAt)
        formatter.dateFormat = "MM"
        let month = formatter.string(from: streamedAt)
        formatter.dateFormat = "dd"
        let day = formatter.string(from: streamedAt)
        formatter.dateFormat = "HH"
        let hour = formatter.string(from: streamedAt)
        formatter.dateFormat = "mm"
        let minute = formatter.string(from: streamedAt)
        formatter.dateFormat = "ss"
        let second = formatter.string(from: streamedAt)
        
        var pattern = config.pattern
        pattern = pattern.replacingOccurrences(of: "{{.Username}}", with: config.username)
        pattern = pattern.replacingOccurrences(of: "{{.Year}}", with: year)
        pattern = pattern.replacingOccurrences(of: "{{.Month}}", with: month)
        pattern = pattern.replacingOccurrences(of: "{{.Day}}", with: day)
        pattern = pattern.replacingOccurrences(of: "{{.Hour}}", with: hour)
        pattern = pattern.replacingOccurrences(of: "{{.Minute}}", with: minute)
        pattern = pattern.replacingOccurrences(of: "{{.Second}}", with: second)
        
        if sequence == 0 {
            pattern = pattern.replacingOccurrences(of: "{{if .Sequence}}_{{.Sequence}}{{end}}", with: "")
        } else {
            pattern = pattern.replacingOccurrences(of: "{{if .Sequence}}_{{.Sequence}}{{end}}", with: "_\(sequence)")
        }
        pattern = pattern.replacingOccurrences(of: "{{.Sequence}}", with: "\(sequence)")
        
        // Strip any path components from the pattern - it should only be a filename
        let filename = (pattern as NSString).lastPathComponent
        
        // Get base output directory (app default or channel-specific override)
        let baseOutputDir = config.outputDirectory.isEmpty ? appConfig.getOutputPath() : config.outputDirectory
        
        // Add username as subfolder
        let outputDir = (baseOutputDir as NSString).appendingPathComponent(config.username)
        
        // Combine output directory with filename-only pattern
        let fullPath = (outputDir as NSString).appendingPathComponent(filename)
        
        return fullPath
    }
    
    private func createNewFile(filename: String, fileExtension: String, singlePass: Bool = false) async throws {
        let fileURL = URL(fileURLWithPath: (filename as NSString).expandingTildeInPath + ".\(fileExtension)")
        let workingURL = workingFileURL(for: fileURL)
        // Single-pass ffmpeg muxes audio itself, so no separate audio sidecar is written.
        let shouldRecordAudioSidecar = !singlePass && (fileExtension.lowercased() == "mp4" && activeAudioPlaylistURL != nil)
        let audioWorkingURL = shouldRecordAudioSidecar ? workingAudioFileURL(for: fileURL) : nil

        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try ensureRecordingStorageAvailable(at: directory, force: true)

        if FileManager.default.fileExists(atPath: workingURL.path) {
            try FileManager.default.removeItem(at: workingURL)
        }

        let created = FileManager.default.createFile(atPath: workingURL.path, contents: nil)
        guard created else {
            throw ChaturbateError.fileError("Could not create file: \(workingURL.path)")
        }

        if let audioWorkingURL {
            if FileManager.default.fileExists(atPath: audioWorkingURL.path) {
                try FileManager.default.removeItem(at: audioWorkingURL)
            }

            let audioCreated = FileManager.default.createFile(atPath: audioWorkingURL.path, contents: nil)
            guard audioCreated else {
                throw ChaturbateError.fileError("Could not create audio sidecar file: \(audioWorkingURL.path)")
            }
        }

        guard let fileHandle = FileHandle(forWritingAtPath: workingURL.path) else {
            throw ChaturbateError.fileError("Could not open file: \(workingURL.path)")
        }

        var audioHandle: FileHandle?
        if let audioWorkingURL {
            guard let opened = FileHandle(forWritingAtPath: audioWorkingURL.path) else {
                throw ChaturbateError.fileError("Could not open audio sidecar file: \(audioWorkingURL.path)")
            }
            audioHandle = opened
        }

        currentFile = fileHandle
        currentFilename = fileURL.path
        currentWorkingFilename = workingURL.path
        currentAudioFile = audioHandle
        currentAudioWorkingFilename = audioWorkingURL?.path
        currentAudioFilesize = 0

        let startedAt = Date()
        activeRecordingStartedAt = startedAt
        activeRecordingFirstPersonDetectedAt = nil
        currentRecordingTimingSuspect = false
        currentRecordingTimingIssueReasons.removeAll(keepingCapacity: false)
        
        // Reset audio/video sync diagnostics for new file
        audioVideoSyncDriftDetections = 0
        audioVideoSyncSkippedSegments = 0
        maxAudioLeadObserved = 0
        lastSyncDiagnosticLogAt = .distantPast
        
        lastRecordingProgressPersistAt = .distantPast
        registeredLivePaths = [fileURL.path, workingURL.path]
        LiveRecordingRegistry.shared.register(registeredLivePaths)
        activeRecordingID = await recordingLedger.startRecording(
            channelUsername: config.username,
            filePath: fileURL.path,
            workingFilePath: workingURL.path,
            container: fileExtension,
            startedAt: startedAt
        )
        if let activeRecordingID {
            await recordingLedger.appendEvent(
                recordingID: activeRecordingID,
                level: "INFO",
                eventType: "recording_started",
                message: "Recording file opened"
            )
            let waitingFor = singlePass ? "awaiting single-pass output" : "awaiting segments"
            addLog("Recording file created: \(fileExtension.uppercased()) (0 KB, \(waitingFor))")
        }
    }

    private func ensureRecordingStorageAvailable(at directory: URL? = nil, force: Bool) throws {
        guard appConfig.minimumFreeSpaceGB > 0 else { return }
        if !force, Date().timeIntervalSince(lastStorageCapacityCheckAt) < 10 {
            return
        }

        let outputDirectory: URL
        if let directory {
            outputDirectory = directory
        } else if let currentWorkingFilename {
            outputDirectory = URL(fileURLWithPath: currentWorkingFilename).deletingLastPathComponent()
        } else {
            let baseOutput = config.outputDirectory.isEmpty ? appConfig.getOutputPath() : config.outputDirectory
            outputDirectory = URL(fileURLWithPath: baseOutput)
        }

        let status: RecordingStoragePolicy.Status
        do {
            status = try RecordingStoragePolicy.check(
                outputDirectory: outputDirectory.path,
                minimumFreeSpaceGB: appConfig.minimumFreeSpaceGB
            )
        } catch {
            lastStorageCapacityCheckAt = Date()
            throw ChaturbateError.storageCapacityUnavailable(outputDirectory.path)
        }
        lastStorageCapacityCheckAt = Date()

        if status.isBlocked {
            throw ChaturbateError.storageLimitReached(
                availableBytes: status.availableBytes,
                minimumBytes: status.minimumBytes,
                path: outputDirectory.path
            )
        }
    }

    private func closeCurrentFile(resetStats: Bool) {
        let finalPath = currentFilename
        let workingPath = currentWorkingFilename
        let audioWorkingPath = currentAudioWorkingFilename
        let shouldFinalizeMP4 = (finalPath as NSString?)?.pathExtension.lowercased() == "mp4"
        let recordingID = activeRecordingID
        let durationSnapshot = duration
        let filesizeSnapshot = filesize
        let recordingTimingWasSuspect = currentRecordingTimingSuspect
        let recordingTimingIssueSummary = currentRecordingTimingIssueReasons.sorted().joined(separator: ",")
        let audioVideoDriftDetectionsSnapshot = audioVideoSyncDriftDetections
        let maxAudioLeadSnapshot = maxAudioLeadObserved
        let endedAt = Date()
        let recordingFinalizedCallback = self.onRecordingFinalized
        let terminationReason = currentRecordingTerminationReason()
        
        // Mark file for retiming if significant audio/video drift was detected
        let shouldRetimeForSyncIssues = audioVideoSyncDriftDetections > 0 && activeAudioPlaylistURL != nil

        if let file = currentFile {
            do {
                try file.synchronize()
                try file.close()
            } catch {
                addLog("Could not close recording file cleanly: \(error.localizedDescription)")
            }

            currentFile = nil
        }

        if let audioFile = currentAudioFile {
            do {
                try audioFile.synchronize()
                try audioFile.close()
            } catch {
                addLog("Could not close recording audio sidecar cleanly: \(error.localizedDescription)")
            }

            currentAudioFile = nil
        }

        let usableAudioWorkingPath: String? = {
            guard let audioWorkingPath,
                  FileManager.default.fileExists(atPath: audioWorkingPath) else {
                return nil
            }
            return audioWorkingPath
        }()

        // ffmpeg can exit before writing any media (e.g. a refused playlist). An empty MP4 cannot be
        // finalized, so drop it instead of leaving a 0 KB recording behind.
        let workingFileIsEmpty: Bool = {
            guard let workingPath, FileManager.default.fileExists(atPath: workingPath) else { return false }
            let size = (try? FileManager.default.attributesOfItem(atPath: workingPath))?[.size] as? NSNumber
            return size?.intValue == 0
        }()

        if workingFileIsEmpty || Self.shouldDiscardRecordingFragmentForTermination(
            durationSeconds: durationSnapshot,
            filesizeBytes: filesizeSnapshot,
            terminationReason: terminationReason
        ) {
            var discardFailed = false
            for path in [finalPath, workingPath, audioWorkingPath].compactMap({ $0 }) {
                if FileManager.default.fileExists(atPath: path) {
                    do {
                        try FileManager.default.removeItem(atPath: path)
                    } catch {
                        discardFailed = true
                        addLog("Could not discard recording file at \(path): \(error.localizedDescription)")
                    }
                }
            }
            if let recordingID {
                let recordingLedger = self.recordingLedger
                let resolvedPath = discardFailed
                    ? [finalPath, workingPath, audioWorkingPath].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) }
                    : nil
                Task {
                    await recordingLedger.finishRecording(
                        recordingID: recordingID,
                        endedAt: endedAt,
                        durationSeconds: durationSnapshot,
                        fileSizeBytes: Int64(filesizeSnapshot),
                        finalPath: resolvedPath ?? finalPath ?? workingPath ?? audioWorkingPath ?? "",
                        wasRemuxed: false,
                        status: discardFailed ? "completed_invalid" : "discarded"
                    )
                }
            }
            if discardFailed {
                addLog("Recording discard failed; retaining its record")
            } else if workingFileIsEmpty {
                addLog("Discarding empty recording file (ffmpeg wrote no media)")
            } else {
                addLog("Discarding short fragment after break detection (duration \(formatDuration(durationSnapshot)), size \(formatFilesize(filesizeSnapshot)))")
            }
        } else if shouldFinalizeMP4, let workingPath, let finalPath {
            let channelName = config.username
            let recordingLedger = self.recordingLedger
            
            // Log sync diagnostics before starting async work
            if audioVideoDriftDetectionsSnapshot > 0 {
                if shouldRetimeForSyncIssues {
                    addLog("⚠️ Recording flagged for retime due to audio/video sync drift (sync_drifts=\(audioVideoDriftDetectionsSnapshot),max_audio_lead=\(String(format: "%.2f", maxAudioLeadSnapshot))s)")
                } else {
                    addLog("ℹ️ Audio/video sync diagnostics: sync_drifts=\(audioVideoDriftDetectionsSnapshot),max_audio_lead=\(String(format: "%.2f", maxAudioLeadSnapshot))s")
                }
            }
            
            let setupTaskID = UUID()
            let setupTask = Task {
                if let recordingID {
                    await recordingLedger.markFinalizing(recordingID: recordingID)
                }

                let remuxAudioDelaySeconds: Double? = shouldRetimeForSyncIssues ? maxAudioLeadSnapshot : nil
                if let remuxAudioDelaySeconds, remuxAudioDelaySeconds > 0 {
                    addLog("[audio-sync-remux] detected audio lead: \(String(format: "%.3f", remuxAudioDelaySeconds))s; applying during retime repair")
                }

                await Self.mp4Finalizer.enqueue(
                    sourcePath: workingPath,
                    audioSourcePath: usableAudioWorkingPath,
                    destinationPath: finalPath,
                    channel: channelName,
                    preferRetimingOnFailure: recordingTimingWasSuspect || shouldRetimeForSyncIssues,
                    audioDelaySeconds: remuxAudioDelaySeconds
                ) { outcome in
                    guard let recordingID else { return }
                    let resolvedPath: String
                    if FileManager.default.fileExists(atPath: finalPath) {
                        resolvedPath = finalPath
                    } else if FileManager.default.fileExists(atPath: workingPath) {
                        do {
                            if FileManager.default.fileExists(atPath: finalPath) {
                                try FileManager.default.removeItem(atPath: finalPath)
                            }
                            try FileManager.default.moveItem(atPath: workingPath, toPath: finalPath)
                            resolvedPath = finalPath
                        } catch {
                            resolvedPath = workingPath
                        }
                    } else {
                        resolvedPath = workingPath
                    }

                    await self.appendRecordingHistoryIfPresent(path: resolvedPath)

                    let remuxed = outcome == .succeeded
                    let status: String
                    if remuxed {
                        status = "completed"
                    } else if recordingTimingWasSuspect {
                        status = "completed_invalid"
                    } else {
                        status = "completed_with_remux_warning"
                    }
                    await recordingLedger.finishRecording(
                        recordingID: recordingID,
                        endedAt: endedAt,
                        durationSeconds: durationSnapshot,
                        fileSizeBytes: Int64(filesizeSnapshot),
                        finalPath: resolvedPath,
                        wasRemuxed: remuxed,
                        status: status
                    )
                    if case .skipped(let reason) = outcome {
                        await recordingLedger.appendEvent(
                            recordingID: recordingID,
                            level: "WARN",
                            eventType: recordingTimingWasSuspect ? "recording_invalid" : "remux_skipped",
                            message: recordingTimingWasSuspect && !recordingTimingIssueSummary.isEmpty
                                ? "\(reason) [timing=\(recordingTimingIssueSummary)]"
                                : reason
                        )
                    } else if recordingTimingWasSuspect && !recordingTimingIssueSummary.isEmpty {
                        let canonicalSource = ChannelManager.canonicalRecordingPath(workingPath)
                        let reason = "Finalized, but timing issues were detected and a retime fallback was applied [timing=\(recordingTimingIssueSummary)]"
                        await MainActor.run {
                            MaintenanceTaskCenter.shared.flagWarning(path: canonicalSource, reason: reason)
                        }
                        await recordingLedger.appendEvent(
                            recordingID: recordingID,
                            level: "WARN",
                            eventType: "retime_repair_applied",
                            message: "Applied retime fallback after timing issues [timing=\(recordingTimingIssueSummary)]"
                        )
                    }

                    if audioVideoDriftDetectionsSnapshot > 0 {
                        let syncSummary = "sync_drifts=\(audioVideoDriftDetectionsSnapshot),max_audio_lead=\(String(format: "%.2f", maxAudioLeadSnapshot))s"
                        let level = audioVideoDriftDetectionsSnapshot > 2 ? "WARN" : "INFO"
                        await recordingLedger.appendEvent(
                            recordingID: recordingID,
                            level: level,
                            eventType: "audio_video_sync_diagnostics",
                            message: "[\(syncSummary)]"
                        )
                    }
                    recordingFinalizedCallback?(resolvedPath)
                }
                finalizationSetupFinished(setupTaskID)
            }
            pendingFinalizationSetupTasks[setupTaskID] = setupTask
        } else if let workingPath, let finalPath,
                  workingPath != finalPath,
                  FileManager.default.fileExists(atPath: workingPath) {
            do {
                if FileManager.default.fileExists(atPath: finalPath) {
                    try FileManager.default.removeItem(atPath: finalPath)
                }
                try FileManager.default.moveItem(atPath: workingPath, toPath: finalPath)
            } catch {
                addLog("Could not publish recording file cleanly: \(error.localizedDescription)")
            }

            if let usableAudioWorkingPath {
                try? FileManager.default.removeItem(atPath: usableAudioWorkingPath)
            }

            appendRecordingHistoryIfPresent(path: finalPath)

            if let recordingID {
                let recordingLedger = self.recordingLedger
                let resolvedFinalPath = FileManager.default.fileExists(atPath: finalPath) ? finalPath : workingPath
                Task {
                    await recordingLedger.finishRecording(
                        recordingID: recordingID,
                        endedAt: endedAt,
                        durationSeconds: durationSnapshot,
                        fileSizeBytes: Int64(filesizeSnapshot),
                        finalPath: resolvedFinalPath,
                        wasRemuxed: false,
                        status: "completed"
                    )
                }
            }
        } else if let finalPath, let recordingID {
            appendRecordingHistoryIfPresent(path: finalPath)

            let recordingLedger = self.recordingLedger
            Task {
                await recordingLedger.finishRecording(
                    recordingID: recordingID,
                    endedAt: endedAt,
                    durationSeconds: durationSnapshot,
                    fileSizeBytes: Int64(filesizeSnapshot),
                    finalPath: finalPath,
                    wasRemuxed: false,
                    status: "completed"
                )
            }
        }

        if resetStats {
            filesize = 0
            duration = 0
            activeRecordingID = nil
            LiveRecordingRegistry.shared.unregister(registeredLivePaths)
            registeredLivePaths = []
            activeRecordingStartedAt = nil
            activeRecordingFirstPersonDetectedAt = nil
            lastRecordingProgressPersistAt = .distantPast
            currentFilename = nil
            currentWorkingFilename = nil
            currentAudioWorkingFilename = nil
            currentAudioFilesize = 0
            currentAudioDuration = 0
            audioDropBudgetSeconds = 0
            skippedVideoSecondsInFile = 0
            droppedAudioSecondsInFile = 0
            currentRecordingTimingSuspect = false
            currentRecordingTimingIssueReasons.removeAll(keepingCapacity: false)
            pendingFilenameBase = nil
            currentFileDecodeTimeOffset = nil
            resetSegmentTimelineTracking()
            
            // Preserve break state when the session ends because of break detection.
            // Resetting it here would make the next monitoring pass look like a new
            // session and allow the recorder to start again before recovery.
            if !Self.shouldPreserveBreakStateAfterSessionClose(terminationReason: terminationReason) {
                resetBreakDetectionState()
            }
        }
    }

    private func currentRecordingTerminationReason() -> String? {
        guard breakEnforced else { return nil }
        guard let reason = pendingBreakOfflineReason else { return nil }
        return reason.contains("Break detection") ? "break_detection" : nil
    }

    nonisolated static func shouldPreserveBreakStateAfterSessionClose(terminationReason: String?) -> Bool {
        terminationReason == "break_detection"
    }

    nonisolated static func shouldHoldRecordingSessionAfterBreak(
        breakEnforced: Bool,
        pendingReason: String?
    ) -> Bool {
        breakEnforced
            || pendingReason?.contains("Break detection") == true
            || pendingReason?.contains("Break hold") == true
    }

    nonisolated static func shouldEnforceNoPersonBreak(
        noPersonNoMotionSeconds: TimeInterval,
        staticFrameSeconds: TimeInterval,
        noPersonThresholdSeconds: TimeInterval
    ) -> Bool {
        noPersonNoMotionSeconds >= noPersonThresholdSeconds
            && staticFrameSeconds >= 45
    }

    nonisolated static func shouldEnforceStaticBreak(
        staticFrameSeconds: TimeInterval,
        staticThresholdSeconds: TimeInterval,
        hasPerson: Bool
    ) -> Bool {
        !hasPerson
            && staticFrameSeconds >= staticThresholdSeconds
    }

    nonisolated static func shouldWakePausedStatusCheck(
        wasRecordingEnabled: Bool,
        isRecordingEnabled: Bool
    ) -> Bool {
        !wasRecordingEnabled && isRecordingEnabled
    }

    nonisolated static func shouldClearBreakRecovery(
        repeatedPersonSamples: Int,
        hasPerson: Bool,
        activeMotionSeconds: TimeInterval,
        staticFrameSeconds: TimeInterval,
        requiringRepeatedPersonEvidence: Bool,
        requiredPersonSamples: Int = 3
    ) -> Bool {
        let hasRepeatedEvidence = !requiringRepeatedPersonEvidence
            || repeatedPersonSamples >= max(1, requiredPersonSamples)
        return hasRepeatedEvidence
            && hasPerson
            && staticFrameSeconds == 0
    }

    nonisolated static func shouldDiscardRecordingFragmentForTermination(durationSeconds: Double, filesizeBytes: Int, terminationReason: String?) -> Bool {
        guard terminationReason == "break_detection" else { return false }

        return shouldRollToNewRecordingFileAfterStreamChange(filesizeBytes: filesizeBytes, durationSeconds: durationSeconds)
            ? false
            : true
    }

    nonisolated static func containsBreakScreenMessage(
        _ text: String,
        additionalKeywords: [String] = []
    ) -> Bool {
        let normalized = text
            .lowercased()
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let phrases = [
            "brb",
            "be right back",
            "back soon",
            "back later",
            "back in",
            "on break",
            "taking a break",
            "taking break",
            "break time",
            "show over",
            "show is over",
            "stream is over",
            "livestream ending",
            "live stream ending",
            "stream ending",
            "broadcast is over",
            "end of show",
            "end of stream",
            "livestream ended",
            "live stream ended",
            "stream ended",
            "thanks for watching",
            "thank you for watching",
            "see you next time",
            "see you tomorrow",
            "see you soon",
            "see you later",
            "goodnight",
            "good night",
            "signing off",
            "gone for the night",
            "going offline",
            "im offline",
            "i am offline",
            "offline for the night"
        ]

        let customPhrases = additionalKeywords.compactMap { keyword -> String? in
            let normalizedKeyword = keyword
                .lowercased()
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return normalizedKeyword.isEmpty ? nil : normalizedKeyword
        }

        let allPhrases = phrases + customPhrases
        return allPhrases.contains {
            normalized.contains($0)
                || ($0.count <= 4 && normalized.contains(spacedAcronym($0)))
                || correctedOCRText(normalized).contains($0)
                || containsFuzzyPhrase(normalized, phrase: $0)
        }
            || normalized.split(separator: " ").contains("break")
    }

    nonisolated private static func spacedAcronym(_ phrase: String) -> String {
        phrase.filter { !$0.isWhitespace }.map(String.init).joined(separator: " ")
    }

    nonisolated private static func correctedOCRText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "0", with: "o")
            .replacingOccurrences(of: "1", with: "i")
            .replacingOccurrences(of: "5", with: "s")
            .replacingOccurrences(of: "8", with: "b")
    }

    nonisolated private static func containsFuzzyPhrase(_ text: String, phrase: String) -> Bool {
        guard phrase.count >= 6, text.count >= phrase.count - 1 else { return false }
        let textCharacters = Array(text)
        let target = Array(correctedOCRText(phrase))
        for length in max(1, target.count - 1)...(target.count + 1) where length <= textCharacters.count {
            for start in 0...(textCharacters.count - length) {
                let candidate = String(textCharacters[start..<(start + length)])
                if editDistance(candidate, correctedOCRText(phrase)) <= 1 {
                    return true
                }
            }
        }
        return false
    }

    nonisolated static func editDistance(_ lhs: String, _ rhs: String) -> Int {
        let left = Array(lhs)
        let right = Array(rhs)
        var previous = Array(0...right.count)
        var current = [Int](repeating: 0, count: right.count + 1)
        for leftIndex in left.indices {
            current[0] = leftIndex + 1
            for rightIndex in right.indices {
                let substitution = previous[rightIndex] + (left[leftIndex] == right[rightIndex] ? 0 : 1)
                current[rightIndex + 1] = min(
                    previous[rightIndex + 1] + 1,
                    current[rightIndex] + 1,
                    substitution
                )
            }
            swap(&previous, &current)
        }
        return previous[right.count]
    }

    nonisolated static func shouldRollToNewRecordingFileAfterStreamChange(filesizeBytes: Int, durationSeconds: Double) -> Bool {
        let minDurationSeconds = Self.minRolloverFragmentDurationSeconds
        let minFilesizeBytes = Self.minRolloverFragmentSizeBytes
        return durationSeconds >= minDurationSeconds || filesizeBytes >= minFilesizeBytes
    }

    private func appendRecordingHistoryIfPresent(path: String) {
        guard FileManager.default.fileExists(atPath: path) else {
            return
        }

        config.recordingHistory.append(path)
        if config.recordingHistory.count > 200 {
            config.recordingHistory.removeFirst(config.recordingHistory.count - 200)
        }
    }

    private func workingFileURL(for visibleFileURL: URL) -> URL {
        let hiddenName = "\(Self.workingFilePrefix)\(visibleFileURL.lastPathComponent)"
        return visibleFileURL.deletingLastPathComponent().appendingPathComponent(hiddenName)
    }

    private func workingAudioFileURL(for visibleFileURL: URL) -> URL {
        let baseName = visibleFileURL.deletingPathExtension().lastPathComponent
        let hiddenName = "\(Self.workingFilePrefix)\(baseName)_audio.m4a"
        return visibleFileURL.deletingLastPathComponent().appendingPathComponent(hiddenName)
    }

    private func normalizeFragmentDecodeTimeIfNeeded(_ data: Data) -> (data: Data, decodeStartTime: UInt64?) {
        guard activeInitSegmentData != nil else {
            return (data, nil)
        }

        guard let rawDecodeStartTime = extractFirstTFDTDecodeTime(from: data) else {
            return (data, nil)
        }

        // Detect timeline rewinds using the segment-level decode start before
        // any normalization. This preserves original fragment timestamps while
        // still forcing file rollover on discontinuities.
        if let previousRaw = previousRawSegmentDecodeStartTime,
           rawDecodeStartTime < previousRaw {
            pendingTimestampDiscontinuity = true
            previousSegmentDecodeStartTime = nil
            markCurrentRecordingTimingSuspect(reason: "decode_timeline_rewind")
            addLog("fMP4 decode timeline rewind detected (raw tfdt \(rawDecodeStartTime) < \(previousRaw)); rolling to a new recording file")
        } else if let previousRaw = previousRawSegmentDecodeStartTime,
                  isForwardDecodeTimeJump(rawDecodeStartTime, previousRawDecodeStartTime: previousRaw),
                  isForwardJumpExplainedBySkippedSegments() {
            if let timescale = activeFragmentTimescale, timescale > 0 {
                let deltaSeconds = Double(rawDecodeStartTime - previousRaw) / Double(timescale)
                addLog(
                    "fMP4 decode gap (+\(String(format: "%.2f", deltaSeconds))s) matches \(String(format: "%.2f", pendingSkippedMediaSeconds))s of skipped segments; keeping current file"
                )
            }
        } else if let previousRaw = previousRawSegmentDecodeStartTime,
                  isForwardDecodeTimeJump(rawDecodeStartTime, previousRawDecodeStartTime: previousRaw) {
            pendingTimestampDiscontinuity = true
            previousSegmentDecodeStartTime = nil
            markCurrentRecordingTimingSuspect(reason: "decode_timeline_jump")

            if let timescale = activeFragmentTimescale, timescale > 0 {
                let deltaSeconds = Double(rawDecodeStartTime - previousRaw) / Double(timescale)
                addLog(
                    "fMP4 decode timeline jump detected (+\(String(format: "%.2f", deltaSeconds))s raw tfdt \(previousRaw) -> \(rawDecodeStartTime)); rolling to a new recording file"
                )
            } else {
                addLog(
                    "fMP4 decode timeline jump detected (raw tfdt \(previousRaw) -> \(rawDecodeStartTime)); rolling to a new recording file"
                )
            }
        }

        pendingSkippedMediaSeconds = 0
        previousRawSegmentDecodeStartTime = rawDecodeStartTime

        // Preserve original fragment timestamps; mutating tfdt in-place can
        // corrupt long-session playback timing.
        return (data, rawDecodeStartTime)
    }

    // Any forward jump after skipped segments is treated as a gap, not a discontinuity. The
    // jump can exceed the skipped segment durations because time spent retrying those segments
    // also advances the timeline.
    private func isForwardJumpExplainedBySkippedSegments() -> Bool {
        pendingSkippedMediaSeconds > 0
    }

    private static func isSegmentUnavailableError(_ error: Error) -> Bool {
        guard let cbError = error as? ChaturbateError else { return false }
        switch cbError {
        case .privateStream, .channelAway, .channelHidden, .channelOffline, .authenticationRequired:
            return true
        default:
            return false
        }
    }

    private func refetchExpiredSegmentData(
        sequenceNumber: Int,
        playlistURL: String,
        httpClient: HTTPClient
    ) async -> Data? {
        guard let content = try? await withRequestSlot(priority: .high, {
                  try await httpClient.get(playlistURL)
              }),
              let segments = try? M3U8Parser.parseMediaPlaylist(content),
              let fresh = segments.first(where: { $0.sequenceNumber == sequenceNumber }) else {
            return nil
        }

        let freshURL = resolveSegmentURL(fresh.uri, playlistURL: playlistURL)
        return try? await downloadSegmentWithRetry(
            httpClient: httpClient,
            url: freshURL,
            maxRetries: 1,
            updateStreamHealth: false,
            priority: .high
        )
    }

    private func isForwardDecodeTimeJump(_ rawDecodeStartTime: UInt64, previousRawDecodeStartTime: UInt64) -> Bool {
        guard rawDecodeStartTime > previousRawDecodeStartTime,
              let timescale = activeFragmentTimescale,
              timescale > 0 else {
            return false
        }

        let deltaSeconds = Double(rawDecodeStartTime - previousRawDecodeStartTime) / Double(timescale)
        guard deltaSeconds.isFinite else {
            return false
        }

        return deltaSeconds > Self.fmp4ForwardDecodeJumpThresholdSeconds
    }

    private func extractFirstTFDTDecodeTime(from data: Data) -> UInt64? {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return nil }
        guard let location = findFirstTFDTLocation(in: bytes, range: 0..<bytes.count) else {
            return nil
        }

        if location.version == 1 {
            guard location.valueOffset + 8 <= location.payloadEnd else {
                return nil
            }
            return readUInt64(bytes, at: location.valueOffset)
        }

        guard location.valueOffset + 4 <= location.payloadEnd else {
            return nil
        }
        return UInt64(readUInt32(bytes, at: location.valueOffset))
    }

    private func findFirstTFDTLocation(in bytes: [UInt8], range: Range<Int>) -> (version: UInt8, valueOffset: Int, payloadEnd: Int)? {
        var cursor = range.lowerBound

        while cursor + 8 <= range.upperBound {
            let size32 = readUInt32(bytes, at: cursor)
            if size32 == 0 {
                break
            }

            var boxSize = Int(size32)
            var headerSize = 8

            if size32 == 1 {
                guard cursor + 16 <= range.upperBound else { break }
                let size64 = readUInt64(bytes, at: cursor + 8)
                guard size64 >= 16, size64 <= UInt64(range.upperBound - cursor) else { break }
                boxSize = Int(size64)
                headerSize = 16
            } else {
                guard boxSize >= 8, cursor + boxSize <= range.upperBound else { break }
            }

            let type = String(bytes: bytes[(cursor + 4)..<(cursor + 8)], encoding: .ascii) ?? ""
            let payloadStart = cursor + headerSize
            let payloadEnd = cursor + boxSize

            if type == "tfdt" {
                guard payloadStart + 4 <= payloadEnd else {
                    cursor += boxSize
                    continue
                }

                let version = bytes[payloadStart]
                let valueOffset = payloadStart + 4

                guard version == 0 || version == 1 else {
                    cursor += boxSize
                    continue
                }

                return (version, valueOffset, payloadEnd)
            }

            if isContainerBox(type), payloadStart < payloadEnd,
               let nestedLocation = findFirstTFDTLocation(in: bytes, range: payloadStart..<payloadEnd) {
                return nestedLocation
            }

            cursor += boxSize
        }

        return nil
    }

    private func rewriteFirstTFDTDecodeTime(in data: Data, to decodeTime: UInt64) -> Data? {
        var bytes = [UInt8](data)
        guard let location = findFirstTFDTLocation(in: bytes, range: 0..<bytes.count) else {
            return nil
        }

        if location.version == 1 {
            guard location.valueOffset + 8 <= location.payloadEnd else {
                return nil
            }
            writeUInt64(decodeTime, to: &bytes, at: location.valueOffset)
            return Data(bytes)
        }

        guard decodeTime <= UInt64(UInt32.max),
              location.valueOffset + 4 <= location.payloadEnd else {
            return nil
        }
        writeUInt32(UInt32(decodeTime), to: &bytes, at: location.valueOffset)
        return Data(bytes)
    }

    private func isContainerBox(_ type: String) -> Bool {
        switch type {
        case "moov", "moof", "traf", "trak", "mdia", "minf", "stbl", "edts", "dinf", "mvex", "meta", "udta", "mfra", "skip", "ilst":
            return true
        default:
            return false
        }
    }

    private func readUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        return (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private func readUInt64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        return (UInt64(bytes[offset]) << 56)
            | (UInt64(bytes[offset + 1]) << 48)
            | (UInt64(bytes[offset + 2]) << 40)
            | (UInt64(bytes[offset + 3]) << 32)
            | (UInt64(bytes[offset + 4]) << 24)
            | (UInt64(bytes[offset + 5]) << 16)
            | (UInt64(bytes[offset + 6]) << 8)
            | UInt64(bytes[offset + 7])
    }

    private func writeUInt32(_ value: UInt32, to bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8((value >> 24) & 0xFF)
        bytes[offset + 1] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 3] = UInt8(value & 0xFF)
    }

    private func writeUInt64(_ value: UInt64, to bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8((value >> 56) & 0xFF)
        bytes[offset + 1] = UInt8((value >> 48) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 40) & 0xFF)
        bytes[offset + 3] = UInt8((value >> 32) & 0xFF)
        bytes[offset + 4] = UInt8((value >> 24) & 0xFF)
        bytes[offset + 5] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 6] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 7] = UInt8(value & 0xFF)
    }

    private func appendSegmentToRecordingPreviewBuffer(data: Data, duration: Double) {
        recentPreviewSegments.append(PreviewSegmentChunk(data: data, duration: duration))
        recentPreviewDuration += duration
        recentPreviewBytes += data.count

        while recentPreviewSegments.count > 1,
              (recentPreviewDuration > Self.recordingPreviewWindowSeconds || recentPreviewBytes > Self.recordingPreviewMaxBytes) {
            let removed = recentPreviewSegments.removeFirst()
            recentPreviewDuration = max(0, recentPreviewDuration - removed.duration)
            recentPreviewBytes = max(0, recentPreviewBytes - removed.data.count)
        }
    }

    private func recordingPreviewTempFilePath() -> String {
        let preferredExtension = activeInitSegmentData == nil ? "ts" : "mp4"

        if let existing = recordingPreviewTempPath,
           (existing as NSString).pathExtension == preferredExtension {
            return existing
        }

        if let stalePath = recordingPreviewTempPath {
            try? FileManager.default.removeItem(atPath: stalePath)
            recordingPreviewTempPath = nil
        }

        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let previewsDir = tempRoot
            .appendingPathComponent("ChaturbateDVR")
            .appendingPathComponent("recording_previews")
        do {
            try FileManager.default.createDirectory(at: previewsDir, withIntermediateDirectories: true)
        } catch {
            logPreviewFailureIfNeeded("Could not create recording preview temp directory: \(error.localizedDescription)")
        }

        let path = previewsDir.appendingPathComponent("\(config.username)_preview.\(preferredExtension)").path
        recordingPreviewTempPath = path
        return path
    }

    private func writeRecordingPreviewTempFileIfNeeded() -> String? {
        guard !recentPreviewSegments.isEmpty else { return nil }

        let path = recordingPreviewTempFilePath()
        let url = URL(fileURLWithPath: path)

        do {
            var merged = Data()
            merged.reserveCapacity(recentPreviewBytes + (activeInitSegmentData?.count ?? 0))

            if let initData = activeInitSegmentData {
                merged.append(initData)
            }

            for chunk in recentPreviewSegments {
                merged.append(chunk.data)
            }
            try merged.write(to: url, options: .atomic)
            return path
        } catch {
            logPreviewFailureIfNeeded("Could not write recording preview temp file: \(error.localizedDescription)")
            return nil
        }
    }

    private func logPreviewFailureIfNeeded(_ message: String) {
        let now = Date()
        guard now.timeIntervalSince(lastPreviewFailureLogAt) >= 30 else { return }
        lastPreviewFailureLogAt = now
        addLog(message)
    }

    private func refreshLiveRecordingThumbnail() async -> ThumbnailGenerationResult {
        if let previewPath = writeRecordingPreviewTempFileIfNeeded() {
            let previewResult = await generateThumbnailDetailed(from: previewPath, analyzeForBreak: true)
            if previewResult.breakDetected {
                return previewResult
            }
            if previewResult.success {
                return previewResult
            }
        }

        guard let filename = currentFilename else {
            return ThumbnailGenerationResult(success: false, breakDetected: false)
        }
        return await generateThumbnailDetailed(from: currentWorkingFilename ?? filename, analyzeForBreak: true)
    }

    private func clearRecordingPreviewState(removeTempFile: Bool) {
        recentPreviewSegments.removeAll(keepingCapacity: false)
        recentPreviewDuration = 0
        recentPreviewBytes = 0
        activeInitSegmentURI = nil
        activeInitSegmentData = nil
        activeAudioPlaylistURL = nil
        activeAudioInitSegmentURI = nil
        activeAudioInitSegmentData = nil
        activeFragmentTimescale = nil
        resetSegmentTimelineTracking()

        if removeTempFile, let path = recordingPreviewTempPath {
            try? FileManager.default.removeItem(atPath: path)
            recordingPreviewTempPath = nil
        }
    }

    private func refreshActiveInitSegment(mediaPlaylistContent: String, playlistURL: String, httpClient: HTTPClient, priority: RequestPriority = .normal) async throws {
        guard let initURI = M3U8Parser.parseInitSegmentURI(mediaPlaylistContent), !initURI.isEmpty else {
            if ingestContainerMode != .transportStream {
                ingestContainerMode = .transportStream
                addLog("Stream ingest mode: MPEG-TS segments (no #EXT-X-MAP)")
            }
            activeInitSegmentURI = nil
            activeInitSegmentData = nil
            activeAudioInitSegmentURI = nil
            activeAudioInitSegmentData = nil
            activeFragmentTimescale = nil
            resetSegmentTimelineTracking()
            return
        }

        if ingestContainerMode != .fragmentedMP4 {
            ingestContainerMode = .fragmentedMP4
            addLog("Stream ingest mode: fragmented MP4 via #EXT-X-MAP")
        }

        if activeInitSegmentURI == initURI, activeInitSegmentData != nil {
            return
        }

        if let previousInit = activeInitSegmentURI,
           previousInit != initURI,
           currentFile != nil,
           filesize > 0 {
            if Self.shouldRollToNewRecordingFileAfterStreamChange(filesizeBytes: filesize, durationSeconds: duration) {
                addLog("Init segment changed, rolling to a new recording file")
                try await nextFile()
            } else {
                addLog("Init segment changed but current fragment is still too small; keeping the current recording file")
            }
        }

        let resolvedInitURL = resolveSegmentURL(initURI, playlistURL: playlistURL)
        let initData = try await withRequestSlot(priority: priority) {
            try await httpClient.getData(resolvedInitURL)
        }
        activeInitSegmentURI = initURI
        activeInitSegmentData = initData
        activeFragmentTimescale = extractMDHDTimescale(from: initData)

        if activeFragmentTimescale == nil {
            markCurrentRecordingTimingSuspect(reason: "missing_fragment_timescale")
            addLog("Could not read fMP4 timescale from init segment; duration guard disabled for this stream")
        }
    }

    private func markCurrentRecordingTimingSuspect(reason: String) {
        currentRecordingTimingSuspect = true
        currentRecordingTimingIssueReasons.insert(reason)
    }

    private func refreshActiveAudioInitSegment(mediaPlaylistContent: String, playlistURL: String, httpClient: HTTPClient, priority: RequestPriority = .normal) async throws {
        guard let initURI = M3U8Parser.parseInitSegmentURI(mediaPlaylistContent), !initURI.isEmpty else {
            activeAudioInitSegmentURI = nil
            activeAudioInitSegmentData = nil
            return
        }

        if activeAudioInitSegmentURI == initURI, activeAudioInitSegmentData != nil {
            return
        }

        let resolvedInitURL = resolveSegmentURL(initURI, playlistURL: playlistURL)
        let initData = try await withRequestSlot(priority: priority) {
            try await httpClient.getData(resolvedInitURL)
        }
        activeAudioInitSegmentURI = initURI
        activeAudioInitSegmentData = initData
    }

    private func resetSegmentTimelineTracking() {
        previousRawSegmentDecodeStartTime = nil
        previousSegmentDecodeStartTime = nil
        pendingSkippedMediaSeconds = 0
        cumulativeClaimedSegmentDuration = 0
        cumulativeObservedSegmentDuration = 0
        segmentTimelineMismatchEvents = 0
        consecutiveUnobservedFragmentTimings = 0
    }

    private func observedSegmentDurationFromDecodeStart(_ decodeStartTime: UInt64?) -> Double? {
        guard let decodeStartTime,
              let timescale = activeFragmentTimescale,
              timescale > 0 else {
            return nil
        }

        defer {
            previousSegmentDecodeStartTime = decodeStartTime
        }

        guard let previousStart = previousSegmentDecodeStartTime,
              decodeStartTime > previousStart else {
            return nil
        }

        let observedSeconds = Double(decodeStartTime - previousStart) / Double(timescale)

        // Ignore clearly invalid deltas from malformed fragments.
        guard observedSeconds.isFinite,
              observedSeconds > 0,
              observedSeconds < 30 else {
            return nil
        }

        return observedSeconds
    }

    private func validateSegmentTimeline(claimedDuration: Double, observedDuration: Double?) throws {
        guard let observedDuration else {
            return
        }

        cumulativeClaimedSegmentDuration += max(0, claimedDuration)
        cumulativeObservedSegmentDuration += observedDuration

        guard cumulativeClaimedSegmentDuration >= Self.segmentTimelineMismatchMinClaimedSeconds,
              cumulativeObservedSegmentDuration > 0 else {
            return
        }

        let ratio = cumulativeClaimedSegmentDuration / cumulativeObservedSegmentDuration
        guard ratio.isFinite else {
            return
        }

        if ratio > Self.segmentTimelineMismatchMaxRatio {
            segmentTimelineMismatchEvents += 1

            if segmentTimelineMismatchEvents >= Self.segmentTimelineMismatchRequiredEvents {
                let claimed = formatDuration(cumulativeClaimedSegmentDuration)
                let observed = formatDuration(cumulativeObservedSegmentDuration)
                timelineMismatchCount += 1
                lastTimelineMismatchAt = Date()
                markCurrentRecordingTimingSuspect(reason: "timeline_mismatch")
                addLog("Timeline mismatch guard triggered (claimed \(claimed) vs media \(observed)); restarting stream capture")
                throw ChaturbateError.parsingError("Segment timeline mismatch")
            }
        } else {
            segmentTimelineMismatchEvents = 0
        }
    }

    private func extractMDHDTimescale(from data: Data) -> UInt32? {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else {
            return nil
        }
        return findMDHDTimescale(in: bytes, range: 0..<bytes.count)
    }

    private func findMDHDTimescale(in bytes: [UInt8], range: Range<Int>) -> UInt32? {
        var cursor = range.lowerBound

        while cursor + 8 <= range.upperBound {
            let size32 = readUInt32(bytes, at: cursor)
            if size32 == 0 {
                break
            }

            var boxSize = Int(size32)
            var headerSize = 8

            if size32 == 1 {
                guard cursor + 16 <= range.upperBound else { break }
                let size64 = readUInt64(bytes, at: cursor + 8)
                guard size64 >= 16, size64 <= UInt64(range.upperBound - cursor) else { break }
                boxSize = Int(size64)
                headerSize = 16
            } else {
                guard boxSize >= 8, cursor + boxSize <= range.upperBound else { break }
            }

            let type = String(bytes: bytes[(cursor + 4)..<(cursor + 8)], encoding: .ascii) ?? ""
            let payloadStart = cursor + headerSize
            let payloadEnd = cursor + boxSize

            if type == "mdhd" {
                guard payloadStart + 4 <= payloadEnd else {
                    cursor += boxSize
                    continue
                }

                let version = bytes[payloadStart]
                if version == 1 {
                    guard payloadStart + 24 <= payloadEnd else {
                        cursor += boxSize
                        continue
                    }
                    let timescale = readUInt32(bytes, at: payloadStart + 20)
                    if timescale > 0 {
                        return timescale
                    }
                } else {
                    guard payloadStart + 16 <= payloadEnd else {
                        cursor += boxSize
                        continue
                    }
                    let timescale = readUInt32(bytes, at: payloadStart + 12)
                    if timescale > 0 {
                        return timescale
                    }
                }
            } else if isContainerBox(type), payloadStart < payloadEnd,
                      let nestedTimescale = findMDHDTimescale(in: bytes, range: payloadStart..<payloadEnd) {
                return nestedTimescale
            }

            cursor += boxSize
        }

        return nil
    }

    private func loadInitSegmentDataIfPresent(mediaPlaylistContent: String, playlistURL: String, httpClient: HTTPClient) async throws -> Data? {
        guard let initURI = M3U8Parser.parseInitSegmentURI(mediaPlaylistContent), !initURI.isEmpty else {
            return nil
        }

        let resolvedInitURL = resolveSegmentURL(initURI, playlistURL: playlistURL)
        return try await withRequestSlot(priority: .low) {
            try await httpClient.getData(resolvedInitURL)
        }
    }
    
    private func cleanupThumbnail() {
        if let path = thumbnailPath {
            try? FileManager.default.removeItem(atPath: path)
            thumbnailPath = nil
        }
    }
    
    private func calculateExponentialBackoff(baseInterval: Int, blockCount: Int) -> Int {
        // Exponential backoff: base * 2^(blockCount-1), capped at 30 minutes
        let multiplier = min(pow(2.0, Double(blockCount - 1)), 30.0)
        return min(Int(Double(baseInterval) * multiplier), 30 * 60)
    }
    
    private func formatWaitTime(_ seconds: Int) -> String {
        if seconds < 60 {
            return "\(seconds)s"
        } else {
            let minutes = seconds / 60
            let remainingSeconds = seconds % 60
            if remainingSeconds == 0 {
                return "\(minutes)m"
            }
            return "\(minutes)m \(remainingSeconds)s"
        }
    }
    
    static func sessionLimitReason(durationSeconds: TimeInterval, filesizeBytes: Int, config: ChannelConfig) -> String? {
        if config.maxSessionDuration > 0 && durationSeconds >= TimeInterval(config.maxSessionDuration * 60) {
            return "\(config.maxSessionDuration) minutes"
        }
        if config.maxSessionFilesize > 0 && filesizeBytes >= config.maxSessionFilesize * 1024 * 1024 {
            return "\(config.maxSessionFilesize) MB"
        }
        return nil
    }

    private func shouldSwitchFile() -> Bool {
        let maxFilesizeBytes = config.maxFilesize * 1024 * 1024
        let maxDurationSeconds = config.maxDuration * 60
        
        return (duration >= Double(maxDurationSeconds) && config.maxDuration > 0) ||
               (filesize >= maxFilesizeBytes && config.maxFilesize > 0)
    }

    private func persistRecordingProgressIfNeeded(force: Bool) async {
        guard let activeRecordingID else { return }

        let now = Date()
        if !force, now.timeIntervalSince(lastRecordingProgressPersistAt) < 5 {
            return
        }

        lastRecordingProgressPersistAt = now
        await recordingLedger.updateRecordingProgress(
            recordingID: activeRecordingID,
            durationSeconds: duration,
            fileSizeBytes: Int64(filesize),
            noPersonDurationSeconds: max(0, Int(noPersonStreakSeconds.rounded())),
            segmentRetryCount: segmentRetryCount,
            consecutiveSegmentFailures: consecutiveSegmentFailures,
            cloudflareBlockCount: cloudflareBlockCount,
            timelineMismatchCount: timelineMismatchCount
        )
    }

    private func notePersonDetectionForActiveRecording(at date: Date) {
        guard let activeRecordingID else { return }
        if activeRecordingFirstPersonDetectedAt == nil {
            activeRecordingFirstPersonDetectedAt = date
        }

        let recordingLedger = self.recordingLedger
        Task {
            await recordingLedger.markPersonDetected(recordingID: activeRecordingID, detectedAt: date)
        }
    }
    
    private func addLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let timestamp = formatter.string(from: Date())
        let logMessage = "\(timestamp) [INFO] \(message)"
        logs.append(logMessage)
        if logs.count > 100 {
            logs.removeFirst()
        }

        // Persist every channel log entry for post-mortem debugging.
        let channelName = config.username
        Task {
            await FileLogger.shared.log(message, channel: channelName)
        }

        if let activeRecordingID {
            let recordingLedger = self.recordingLedger
            Task {
                await recordingLedger.appendEvent(
                    recordingID: activeRecordingID,
                    level: "INFO",
                    eventType: "channel_log",
                    message: message
                )
            }
        }
    }
    
    private func formatDuration(_ seconds: Double) -> String {
        let hours = Int(seconds) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        let secs = Int(seconds) % 60
        
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else {
            return String(format: "%d:%02d", minutes, secs)
        }
    }

    private func finalizationSetupFinished(_ id: UUID) {
        pendingFinalizationSetupTasks.removeValue(forKey: id)
    }
    
    private func formatFilesize(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    private func markChannelOnlineNow(updateLastOnline: Bool = true) {
        recordingOfflineConfirmation.reset()
        isPrivate = false
        isAway = false
        isHidden = false
        let now = Int64(Date().timeIntervalSince1970)
        if !isOnline {
            onlineSinceAt = now
        }
        isOnline = true
        if updateLastOnline {
            config.lastOnlineAt = now
        }
    }

    private func markChannelOffline() {
        isOnline = false
        isPrivate = false
        isAway = false
        isHidden = false
        onlineSinceAt = nil
    }

    private func markChannelPrivate() {
        markChannelOffline()
        isPrivate = true
        liveStreamURL = nil
    }

    private func markChannelAway() {
        markChannelOffline()
        isAway = true
        liveStreamURL = nil
    }

    private func markChannelHidden() {
        markChannelOffline()
        isHidden = true
        liveStreamURL = nil
    }

    private func markChannelInvalid(reason: ChannelInvalidReason) {
        isPrivate = false
        isAway = false
        isHidden = false
        isInvalid = true
        invalidReason = reason
        config.isInvalid = true
        config.invalidReason = reason
        liveStreamURL = nil
    }

    private func markChannelValid() {
        if isInvalid {
            addLog("Channel recovered from invalid state")
        }
        isInvalid = false
        invalidReason = nil
        config.isInvalid = false
        config.invalidReason = nil
    }

    private func recordingsDirectoryPath() -> String {
        if let currentFilename {
            return (currentFilename as NSString).deletingLastPathComponent
        }

        for recording in config.recordingHistory.reversed() {
            let normalized = (recording as NSString).expandingTildeInPath
            let parent = (normalized as NSString).deletingLastPathComponent
            if FileManager.default.fileExists(atPath: parent) {
                return parent
            }
        }

        // Get base output directory (app default or channel-specific override)
        let baseOutputDir = config.outputDirectory.isEmpty ? appConfig.getOutputPath() : config.outputDirectory
        
        // Add username as subfolder
        return (baseOutputDir as NSString).appendingPathComponent(config.username)
    }

    private func generateThumbnailFromExistingVideoIfNeeded() async -> OfflineThumbnailBackfillResult {
        guard thumbnailPath == nil else { return .skipped }

        let candidate = latestVideoCandidateForThumbnail()
        guard let candidate else {
            await FileLogger.shared.logNoVideosFound(channel: config.username)
            addLog("Background: checking for videos to thumbnail... none found yet")
            return .noVideoCandidate
        }

        let fileName = (candidate as NSString).lastPathComponent
        let fileSizeBytes = (try? FileManager.default.attributesOfItem(atPath: candidate)[.size] as? NSNumber)?.intValue ?? 0
        let fileSize = formatFilesize(fileSizeBytes)
        
        await FileLogger.shared.logBackfillAttempt(channel: config.username, videoPath: fileName, fileSize: fileSize)
        addLog("Background: attempting to generate thumbnail from: \(fileName) (\(fileSize))")
        
        let success = await generateThumbnail(from: candidate)
        if success {
            await FileLogger.shared.logBackfillSuccess(channel: config.username)
            return .generated
        } else {
            await FileLogger.shared.logBackfillFailure(channel: config.username, error: "frame extraction failed")
            return .generationFailed
        }
    }

    private func latestVideoCandidateForThumbnail() -> String? {
        var candidates = Set<String>()
        var directoryCandidates = Set<String>()

        directoryCandidates.insert((recordingsDirectoryPath() as NSString).expandingTildeInPath)

        let baseOutputDir = config.outputDirectory.isEmpty ? appConfig.getOutputPath() : config.outputDirectory
        let configuredChannelDir = ((baseOutputDir as NSString).appendingPathComponent(config.username) as NSString).expandingTildeInPath
        directoryCandidates.insert(configuredChannelDir)

        for recording in config.recordingHistory {
            let normalized = (recording as NSString).expandingTildeInPath
            guard !RecordingFileClassifier.isTemporaryFileName(URL(fileURLWithPath: normalized).lastPathComponent) else {
                continue
            }
            directoryCandidates.insert((normalized as NSString).deletingLastPathComponent)
            if FileManager.default.fileExists(atPath: normalized) {
                candidates.insert(normalized)
            }
        }

        for directoryPath in directoryCandidates where FileManager.default.fileExists(atPath: directoryPath) {
            if let fileNames = try? FileManager.default.contentsOfDirectory(atPath: directoryPath) {
                for fileName in fileNames {
                    guard !RecordingFileClassifier.isTemporaryFileName(fileName) else {
                        continue
                    }
                    let lower = fileName.lowercased()
                    guard lower.hasSuffix(".ts")
                        || lower.hasSuffix(".mp4")
                        || lower.hasSuffix(".mkv")
                        || lower.hasSuffix(".mov")
                        || lower.hasSuffix(".m4v") else {
                        continue
                    }
                    let fullPath = (directoryPath as NSString).appendingPathComponent(fileName)
                    if FileManager.default.fileExists(atPath: fullPath) {
                        candidates.insert(fullPath)
                    }
                }
            }
        }

        let sorted = candidates.sorted { lhs, rhs in
            let lhsDate = (try? FileManager.default.attributesOfItem(atPath: lhs)[.modificationDate] as? Date) ?? Date.distantPast
            let rhsDate = (try? FileManager.default.attributesOfItem(atPath: rhs)[.modificationDate] as? Date) ?? Date.distantPast
            return lhsDate > rhsDate
        }

        for path in sorted {
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
            if size > 2 * 1024 * 1024 {
                return path
            }
        }

        return sorted.first
    }

    private func consumePendingBreakOfflineReason() -> String? {
        let reason = pendingBreakOfflineReason
        pendingBreakOfflineReason = nil
        return reason
    }

    private func resetBreakDetectionState(clearPendingReason: Bool = true) {
        lastBreakAnalysisAt = nil
        lastBreakLumaFrame = nil
        latestPersonDetected = nil
        lastPersonSeenAt = nil
        noPersonSince = nil
        isNoPersonLikely = false
        noPersonStreakSeconds = 0
        noPersonCarryExpiryAt = nil
        noPersonEvidenceExpiryAt = nil
        activePersonMotionSeconds = 0
        breakRecoveryPersonSamples = 0
        breakScreenOCRMatches.reset()
        breakScreenVisualSamples = 0
        breakScreenOCRTask?.cancel()
        breakScreenOCRTask = nil
        breakScreenOCRGeneration &+= 1
        isBreakScreenOCRRunning = false
        breakEnforced = false
        breakEnforcedAt = nil
        staticFrameStreakSeconds = 0
        noPersonNoMotionStreakSeconds = 0
        if clearPendingReason {
            pendingBreakOfflineReason = nil
        }
    }

    private func preserveNoPersonStateAcrossTransientOffline() {
        lastBreakAnalysisAt = nil
        lastBreakLumaFrame = nil
        pendingBreakOfflineReason = nil

        if noPersonStreakSeconds > 0 || isNoPersonLikely || noPersonNoMotionStreakSeconds > 0 || noPersonEvidenceExpiryAt != nil {
            noPersonCarryExpiryAt = Date().addingTimeInterval(Self.noPersonOfflineCarryWindowSeconds)
        } else {
            noPersonCarryExpiryAt = nil
        }

        if noPersonEvidenceExpiryAt != nil {
            noPersonEvidenceExpiryAt = Date().addingTimeInterval(Self.noPersonOfflineCarryWindowSeconds)
        }
    }

    private func prepareForRecordingAttempt() {
        let now = Date()

        if manualBreakOverrideActive {
            addLog("Manual break override applied for this check cycle")
        }

        if let carryExpiry = noPersonCarryExpiryAt, now > carryExpiry {
            noPersonStreakSeconds = 0
            noPersonNoMotionStreakSeconds = 0
            isNoPersonLikely = false
            latestPersonDetected = nil
            lastPersonSeenAt = nil
            noPersonEvidenceExpiryAt = nil
            activePersonMotionSeconds = 0
        }

        if let noPersonEvidenceExpiryAt, now > noPersonEvidenceExpiryAt {
            self.noPersonEvidenceExpiryAt = nil
            activePersonMotionSeconds = 0
        }

        noPersonCarryExpiryAt = nil
        lastBreakAnalysisAt = nil
        // DO NOT reset lastBreakLumaFrame here - we need to preserve motion tracking
        // across preflight samples to detect static content (which is a stronger signal than person detection)
        if !breakEnforced {
            pendingBreakOfflineReason = nil
        }
    }

    private func shouldRemainOnBreakBeforeRecording(hlsSource: String) async -> Bool {
        guard breakEnforced else { return false }

        if Self.shouldWaitForBreakScreenToDisappear(reason: pendingBreakOfflineReason) {
            return await shouldRemainOnVisualBreakBeforeRecording(hlsSource: hlsSource)
        }

        let isNoPersonBreak = pendingBreakOfflineReason?.localizedCaseInsensitiveContains("no person") == true
            || pendingBreakOfflineReason?.localizedCaseInsensitiveContains("no-person") == true
            || pendingBreakOfflineReason?.localizedCaseInsensitiveContains("minimal motion") == true

        let sampleCount = isNoPersonBreak ? 3 : 1
        var consecutivePersonSamples = 0
        staticFrameStreakSeconds = 0
        activePersonMotionSeconds = 0

        for index in 0..<sampleCount {
            do {
                lastBreakAnalysisAt = nil
                let checkResult = try await runPreflightFrameAnalysis(
                    hlsSource: hlsSource,
                    purpose: "break_recheck_\(index)",
                    analyzeForBreak: false
                )
                if checkResult.breakDetected {
                    breakRecoveryPersonSamples = 0
                    return true
                }

                if lastRawPersonDetection == true {
                    consecutivePersonSamples += 1
                    breakRecoveryPersonSamples = consecutivePersonSamples
                } else {
                    consecutivePersonSamples = 0
                    breakRecoveryPersonSamples = 0
                }
            } catch {
                // Fail closed while break is enforced to avoid short record/rehold
                // flaps when recheck probes are transiently failing.
                breakRecoveryPersonSamples = 0
                addLog("Break hold: recheck failed (\(error.localizedDescription)); keeping automatic recording paused")
                return true
            }

            if index < sampleCount - 1 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        if hasRecoveredFromBreak(requiringRepeatedPersonEvidence: isNoPersonBreak) {
            clearBreakEnforcement()
            addLog("Break cleared after sustained person+motion recovery")
            return false
        }

        pendingBreakOfflineReason = "Break hold: still waiting for clear person+motion recovery"
        return true
    }

    private func shouldRemainOnVisualBreakBeforeRecording(hlsSource: String) async -> Bool {
        let playlist: Playlist
        do {
            playlist = try await withRequestSlot(priority: .high) {
                try await client.getPlaylist(
                    hlsSource: hlsSource,
                    resolution: config.resolution,
                    framerate: config.framerate
                )
            }
        } catch is CancellationError {
            return true
        } catch {
            addLog("Break hold: visual recheck failed (\(error.localizedDescription)); keeping automatic recording paused")
            return true
        }

        for sample in 0..<2 {
            do {
                let stillVisible = try await inspectLatestStreamFrame(playlist: playlist) { [self] frame in
                    await matchesKnownBreakScreen(frame)
                }
                if stillVisible { return true }
            } catch is CancellationError {
                return true
            } catch {
                addLog("Break hold: visual recheck failed (\(error.localizedDescription)); keeping automatic recording paused")
                return true
            }

            if sample == 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        clearBreakEnforcement()
        addLog("Break screen cleared; automatic recording may resume")
        return false
    }

    nonisolated static func shouldCheckKnownBreakScreenBeforeRecording(isManual: Bool) -> Bool {
        !isManual
    }

    nonisolated static func shouldWaitForBreakScreenToDisappear(reason: String?) -> Bool {
        guard let reason else { return false }
        return reason.localizedCaseInsensitiveContains("known screen")
            || reason.localizedCaseInsensitiveContains("saved screen matched")
            || reason.localizedCaseInsensitiveContains("break/end message")
    }

    private func knownBreakScreenIsVisible(playlist: Playlist) async throws -> Bool {
        guard config.breakScreenTemplate != nil || appConfig.breakScreenOCREnabled else { return false }
        do {
            for sample in 0..<2 {
                try Task.checkCancellation()
                let matched = try await inspectLatestStreamFrame(playlist: playlist) { [self] frame in
                    await matchesKnownBreakScreen(frame)
                }
                try Task.checkCancellation()
                if !matched { return false }
                if sample == 0 { try await Task.sleep(nanoseconds: 1_000_000_000) }
            }
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            persistOCRDiagnostic("preflight-template unavailable error=\(error.localizedDescription)")
            addLog("Break preflight unavailable; automatic recording will continue (\(error.localizedDescription))")
            return false
        }
    }

    private func matchesKnownBreakScreen(_ frame: CGImage) async -> Bool {
        var templateMatches = false
        if let template = config.breakScreenTemplate,
           let signature = Self.breakScreenSignature(
               from: frame,
               width: Self.breakScreenSignatureWidth,
               height: Self.breakScreenSignatureHeight
           ) {
            let difference = Self.breakScreenDifference(signature, template.signature)
            persistOCRDiagnostic(
                "preflight-template difference=\(String(format: "%.4f", difference)) "
                    + "source=\(template.source.rawValue)"
            )
            templateMatches = difference <= Self.breakScreenMatchThreshold
        }
        if templateMatches { return true }

        guard appConfig.breakScreenOCREnabled, Date() >= breakScreenOCRCircuitOpenUntil else { return false }
        let timeout = TimeInterval(max(1, min(15, appConfig.breakScreenOCRTimeoutSeconds)))
        let keywords = appConfig.breakScreenOCRKeywords
        let requestID = UUID()
        let started = ProcessInfo.processInfo.systemUptime
        let cpuStart = OCRDiagnostics.cpuSnapshot()
        let username = config.username
        let circuitFailures = max(1, min(20, appConfig.breakScreenOCRCircuitFailures))
        let circuitCooldownSeconds = max(1, min(180, appConfig.breakScreenOCRCircuitCooldownMinutes)) * 60
        persistOCRDiagnostic("preflight-ocr queued request=\(requestID.uuidString)")
        do {
            let result = try await withAsyncDeadline(seconds: timeout, cancelOperation: {}) {
                guard let work = await OCRDiagnostics.enqueue(
                    key: self.ocrWorkID,
                    requestID: requestID,
                    channel: username,
                    source: "preflight",
                    operation: {
                        let result = Self.recognizeBreakScreenText(frame, keywords: keywords)
                        return (result.succeeded, result)
                    }
                ) else {
                    throw CancellationError()
                }
                let contentionMilliseconds = OCRDiagnostics.milliseconds(
                    ProcessInfo.processInfo.systemUptime - started
                )
                await self.persistOCRDiagnostic(
                    "preflight-ocr started request=\(requestID.uuidString) timeout_ms=\(Int(timeout * 1_000)) "
                        + "contention_ms=\(contentionMilliseconds) "
                        + "circuit_failures=\(circuitFailures) "
                        + "circuit_cooldown_s=\(circuitCooldownSeconds) "
                        + "build=\(AppBuildInfo.diagnosticLabel)"
                )
                return await work.value
            }
            persistOCRDiagnostic(
                "preflight-ocr completed request=\(requestID.uuidString) matched=\(result.matched) observations=\(result.observationCount) "
                    + "max_confidence=\(String(format: "%.3f", result.maximumConfidence)) "
                    + "accurate_fallback=\(result.usedAccurateFallback)"
            )
            if !result.succeeded {
                recordBreakScreenOCRFailure("failed", generation: breakScreenOCRGeneration)
                return false
            }
            breakScreenOCRConsecutiveFailures = 0
            return result.matched
        } catch {
            if Task.isCancelled {
                persistOCRDiagnostic("preflight-ocr cancelled request=\(requestID.uuidString)")
                return false
            }
            let elapsed = OCRDiagnostics.milliseconds(ProcessInfo.processInfo.systemUptime - started)
            let load = OCRDiagnostics.processLoad(since: cpuStart, end: OCRDiagnostics.cpuSnapshot())
            await logOCRTimeoutContext(requestID: requestID, source: "preflight", elapsed: elapsed, timeout: timeout, load: load)
            recordBreakScreenOCRFailure("timed out", generation: breakScreenOCRGeneration)
            return false
        }
    }

    private func inspectLatestStreamFrame<T>(
        playlist: Playlist,
        _ inspect: @escaping (CGImage) async -> T
    ) async throws -> T {
        let mediaHTTPClient = self.mediaHTTPClient
        let mediaPlaylistContent = try await withRequestSlot(priority: .high) {
            try await mediaHTTPClient.get(playlist.playlistURL)
        }
        let segments = try M3U8Parser.parseMediaPlaylist(mediaPlaylistContent)
        guard let latestSegment = segments.last else {
            throw ChaturbateError.parsingError("No media segment available for preflight break-screen check")
        }

        let segmentURL = resolveSegmentURL(latestSegment.uri, playlistURL: playlist.playlistURL)
        let segmentData = try await downloadSegmentWithRetry(
            httpClient: mediaHTTPClient,
            url: segmentURL,
            maxRetries: 1,
            allowPaused: true,
            updateStreamHealth: false
        )
        guard segmentData.count <= Self.pausedPreviewFallbackMaxSegmentBytes else {
            throw ChaturbateError.parsingError("Preflight break-screen segment too large")
        }

        let initData = try await loadInitSegmentDataIfPresent(
            mediaPlaylistContent: mediaPlaylistContent,
            playlistURL: playlist.playlistURL,
            httpClient: mediaHTTPClient
        )
        var previewData = Data()
        if let initData { previewData.append(initData) }
        previewData.append(segmentData)
        let fileExtension = initData == nil ? "ts" : "mp4"
        let previewURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("\(config.username)_break_template_\(UUID().uuidString).\(fileExtension)")
        try previewData.write(to: previewURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: previewURL) }

        let asset = AVURLAsset(url: previewURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 540)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let image = try await withAsyncDeadline(seconds: 4, cancelOperation: {}) {
            try await generator.image(at: .zero).image
        }
        return await inspect(image)
    }

    private func runPreflightFrameAnalysis(
        hlsSource: String,
        purpose: String,
        analyzeForBreak: Bool
    ) async throws -> ThumbnailGenerationResult {
        let playlist = try await withRequestSlot(priority: .high) {
            try await client.getPlaylist(
                hlsSource: hlsSource,
                resolution: config.resolution,
                framerate: config.framerate
            )
        }

        let httpClient = mediaHTTPClient
        let mediaPlaylistContent = try await withRequestSlot(priority: .high) {
            try await httpClient.get(playlist.playlistURL)
        }
        let segments = try M3U8Parser.parseMediaPlaylist(mediaPlaylistContent)

        guard let latestSegment = segments.last else {
            throw ChaturbateError.parsingError("No media segments available for preflight analysis")
        }

        let segmentURL = resolveSegmentURL(latestSegment.uri, playlistURL: playlist.playlistURL)
        let segmentData = try await downloadSegmentWithRetry(
            httpClient: httpClient,
            url: segmentURL,
            maxRetries: 2,
            allowPaused: true,
            updateStreamHealth: false
        )

        guard segmentData.count <= Self.pausedPreviewMaxSegmentBytes else {
            throw ChaturbateError.parsingError("Preflight segment too large")
        }

        let tempDir = NSTemporaryDirectory()
        let initData = try await loadInitSegmentDataIfPresent(
            mediaPlaylistContent: mediaPlaylistContent,
            playlistURL: playlist.playlistURL,
            httpClient: httpClient
        )
        let tempExtension = initData == nil ? "ts" : "mp4"
        let tempSegmentPath = (tempDir as NSString).appendingPathComponent("\(config.username)_\(purpose).\(tempExtension)")
        let tempSegmentURL = URL(fileURLWithPath: tempSegmentPath)

        var previewData = Data()
        if let initData {
            previewData.append(initData)
        }
        previewData.append(segmentData)
        try previewData.write(to: tempSegmentURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempSegmentURL) }

        if !analyzeForBreak {
            guard let personDetected = await detectHumanPresence(inVideoAtPath: tempSegmentPath) else {
                throw ChaturbateError.parsingError("Person analysis unavailable for break recheck")
            }
            lastRawPersonDetection = personDetected
            latestPersonDetected = personDetected
            lastPersonSeenAt = personDetected ? Date() : nil
        }

        return await generateThumbnailDetailed(from: tempSegmentPath, analyzeForBreak: analyzeForBreak)
    }

    private func hasRecoveredFromBreak(requiringRepeatedPersonEvidence: Bool) -> Bool {
        return Self.shouldClearBreakRecovery(
            repeatedPersonSamples: breakRecoveryPersonSamples,
            hasPerson: latestPersonDetected == true,
            activeMotionSeconds: activePersonMotionSeconds,
            staticFrameSeconds: staticFrameStreakSeconds,
            requiringRepeatedPersonEvidence: requiringRepeatedPersonEvidence
        )
    }

    private func clearBreakEnforcement() {
        breakEnforced = false
        breakEnforcedAt = nil
        noPersonEvidenceExpiryAt = nil
        noPersonNoMotionStreakSeconds = 0
        noPersonStreakSeconds = 0
        noPersonSince = nil
        isNoPersonLikely = false
        noPersonCarryExpiryAt = nil
        pendingBreakOfflineReason = nil
        breakRecoveryPersonSamples = 0
    }

    private func analyzeBreakFrameAndEvaluate(_ frameImage: CGImage) async -> Bool {
        if evaluateBreakScreenTemplate(frameImage) {
            scheduleBreakScreenOCR(frameImage, urgently: false)
            return true
        }
        guard let hasPerson = await analyzePersonInFrame(frameImage) else {
            // Skipped sample: keep accumulated state; don't treat it as evidence either way.
            scheduleBreakScreenOCR(
                frameImage,
                urgently: latestPersonDetected == false || isNoPersonLikely || staticFrameStreakSeconds > 0
            )
            return false
        }
        let breakDetected = evaluateBreakSignalIfNeeded(
            frameImage: frameImage,
            visionResult: BreakFrameVisionResult(hasPerson: hasPerson)
        )
        scheduleBreakScreenOCR(
            frameImage,
            urgently: !hasPerson || isNoPersonLikely || staticFrameStreakSeconds > 0
        )
        return breakDetected
    }

    func captureBreakScreenTemplate(from frameImage: CGImage) -> Bool {
        learnBreakScreenTemplate(from: frameImage, source: .manual)
    }

    func setBreakScreenTemplate(
        signature: [UInt8],
        source: BreakScreenTemplateSource,
        capturedAt: Date
    ) {
        config.breakScreenTemplate = BreakScreenTemplate(
            signature: signature,
            source: source,
            capturedAt: Int64(capturedAt.timeIntervalSince1970)
        )
        breakScreenVisualSamples = 0
        addLog("Break-screen template imported from review")
        onBreakScreenTemplateChanged?()
    }

    @discardableResult
    private func learnBreakScreenTemplate(
        from frameImage: CGImage,
        source: BreakScreenTemplateSource
    ) -> Bool {
        if source == .ocr, config.breakScreenTemplate?.source == .manual {
            return false
        }
        guard let signature = Self.breakScreenSignature(
            from: frameImage,
            width: Self.breakScreenSignatureWidth,
            height: Self.breakScreenSignatureHeight
        ) else {
            return false
        }

        config.breakScreenTemplate = BreakScreenTemplate(
            signature: signature,
            source: source,
            capturedAt: Int64(Date().timeIntervalSince1970)
        )
        breakScreenVisualSamples = 0
        let sourceLabel = source == .manual ? "manually" : "from OCR"
        addLog("Break-screen template saved \(sourceLabel) for this channel")
        persistOCRDiagnostic("template-saved source=\(source.rawValue) signature_bytes=\(signature.count)")
        onBreakScreenTemplateChanged?()
        return true
    }

    private func evaluateBreakScreenTemplate(_ frameImage: CGImage) -> Bool {
        guard let template = config.breakScreenTemplate,
              let signature = Self.breakScreenSignature(
                from: frameImage,
                width: Self.breakScreenSignatureWidth,
                height: Self.breakScreenSignatureHeight
              ) else {
            breakScreenVisualSamples = 0
            return false
        }

        let difference = Self.breakScreenDifference(signature, template.signature)
        if difference <= Self.breakScreenMatchThreshold {
            breakScreenVisualSamples += 1
            persistOCRDiagnostic(
                "template-match difference=\(String(format: "%.4f", difference)) "
                    + "samples=\(breakScreenVisualSamples) source=\(template.source.rawValue)"
            )
        } else {
            breakScreenVisualSamples = 0
        }

        guard breakScreenVisualSamples >= Self.breakScreenRequiredMatches else { return false }
        breakScreenVisualSamples = 0
        if !breakEnforced {
            breakEnforced = true
            breakEnforcedAt = Date()
            pendingBreakOfflineReason = "Break detection: saved screen matched"
            addLog("Break detection: saved \(config.username) screen matched")
        }
        return true
    }

    private func analyzePersonInFrame(_ image: CGImage) async -> Bool? {
        guard !Task.isCancelled, Date() >= visionBackoffUntil else { return nil }
        guard let work = VisionWorkLimiter.shared.start(key: visionWorkID, operation: {
            Self.detectHumanPresenceInImage(image)
        }) else {
            visionBackoffUntil = Date().addingTimeInterval(15)
            let state = VisionWorkLimiter.shared.snapshot(key: visionWorkID)
            if state.keyIsActive {
                logVisionFailure("Break person analysis skipped: this channel's previous Vision analysis is still running (\(state.active)/\(state.limit) Vision slots in use app-wide)")
            } else {
                logVisionFailure("Break person analysis skipped: all \(state.limit) app-wide Vision slots are busy with other channels")
            }
            return nil
        }
        do {
            return try await withAsyncDeadline(seconds: 8.0, cancelOperation: {}) {
                await work.value
            }
        } catch is AsyncDeadlineExceeded {
            visionBackoffUntil = Date().addingTimeInterval(30)
            logVisionFailure("Break person analysis (Vision, not OCR) exceeded 8s; skipping this sample. Its Vision worker slot remains in use until the analysis finishes")
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled {
                return nil
            }
            visionBackoffUntil = Date().addingTimeInterval(30)
            logVisionFailure("Break person analysis (Vision, not OCR) could not be completed; skipping this sample")
            return nil
        }
    }

    private func scheduleBreakScreenOCR(_ frameImage: CGImage, urgently: Bool) {
        let now = Date()
        let configuredInterval = TimeInterval(max(5, min(300, appConfig.breakScreenOCRIntervalSeconds)))
        let effectiveInterval = urgently
            ? min(configuredInterval, 5.0)
            : configuredInterval + breakScreenOCRJitterSeconds
        guard !Task.isCancelled,
              appConfig.breakScreenOCREnabled,
              !isBreakScreenOCRRunning,
              now >= breakScreenOCRCircuitOpenUntil,
              now.timeIntervalSince(lastBreakScreenOCRAttemptAt) >= effectiveInterval else {
            return
        }

        let keywords = appConfig.breakScreenOCRKeywords
        let requestID = UUID()
        let startedUptime = ProcessInfo.processInfo.systemUptime
        let cpuStart = OCRDiagnostics.cpuSnapshot()
        let username = config.username
        lastBreakScreenOCRAttemptAt = now
        isBreakScreenOCRRunning = true
        let timeout = TimeInterval(max(1, min(15, appConfig.breakScreenOCRTimeoutSeconds)))
        let intervalSeconds = max(5, min(300, appConfig.breakScreenOCRIntervalSeconds))
        let requiredMatches = max(1, min(10, appConfig.breakScreenOCRRequiredMatches))
        let circuitFailures = max(1, min(20, appConfig.breakScreenOCRCircuitFailures))
        let circuitCooldownSeconds = max(1, min(180, appConfig.breakScreenOCRCircuitCooldownMinutes)) * 60
        let generation = breakScreenOCRGeneration
        let ocrWorkID = ocrWorkID
        persistOCRDiagnostic(
            "queued request=\(requestID.uuidString) source=live urgent=\(urgently) "
                + "effective_interval_s=\(Int(effectiveInterval.rounded()))"
        )
        breakScreenOCRTask?.cancel()
        breakScreenOCRTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                let result = try await withAsyncDeadline(seconds: timeout, cancelOperation: {}) {
                    guard let work = await OCRDiagnostics.enqueue(
                        key: ocrWorkID,
                        requestID: requestID,
                        channel: username,
                        source: "live",
                        operation: {
                            let result = Self.recognizeBreakScreenText(frameImage, keywords: keywords)
                            return (result.succeeded, result)
                        }
                    ) else {
                        throw CancellationError()
                    }
                    let contentionMilliseconds = OCRDiagnostics.milliseconds(
                        ProcessInfo.processInfo.systemUptime - startedUptime
                    )
                    await self.persistOCRDiagnostic(
                        "started request=\(requestID.uuidString) source=live timeout_ms=\(Int(timeout * 1_000)) "
                            + "interval_s=\(intervalSeconds) "
                            + "required_matches=\(requiredMatches) "
                            + "circuit_failures=\(circuitFailures) "
                            + "circuit_cooldown_s=\(circuitCooldownSeconds) "
                            + "contention_ms=\(contentionMilliseconds) build=\(AppBuildInfo.diagnosticLabel)"
                    )
                    return await work.value
                }
                let elapsedMilliseconds = OCRDiagnostics.milliseconds(ProcessInfo.processInfo.systemUptime - startedUptime)
                await self.applyBreakScreenOCRResult(
                    result,
                    elapsedMilliseconds: elapsedMilliseconds,
                    generation: generation,
                    frameImage: frameImage,
                    requestID: requestID
                )
            } catch is CancellationError {
                await self.finishBreakScreenOCRCancellation(generation: generation)
            } catch {
                let elapsedMilliseconds = OCRDiagnostics.milliseconds(ProcessInfo.processInfo.systemUptime - startedUptime)
                let load = OCRDiagnostics.processLoad(since: cpuStart, end: OCRDiagnostics.cpuSnapshot())
                await self.logOCRTimeoutContext(requestID: requestID, source: "live", elapsed: elapsedMilliseconds, timeout: timeout, load: load)
                await self.recordBreakScreenOCRFailure(
                    "timed out",
                    generation: generation,
                    elapsedMilliseconds: elapsedMilliseconds,
                    configuredTimeoutMilliseconds: Int(timeout * 1_000)
                )
            }
        }
    }

    private var breakScreenOCRJitterSeconds: TimeInterval {
        let hash = config.username.unicodeScalars.reduce(17) {
            ($0 &* 31 &+ Int($1.value)) & 0x7fffffff
        }
        return TimeInterval(hash % 5)
    }

    private func applyBreakScreenOCRResult(
        _ result: BreakScreenOCRResult,
        elapsedMilliseconds: Int,
        generation: UInt64,
        frameImage: CGImage,
        requestID: UUID
    ) {
        guard generation == breakScreenOCRGeneration else {
            persistOCRDiagnostic("discarded reason=stale-request elapsed_ms=\(elapsedMilliseconds)")
            return
        }
        isBreakScreenOCRRunning = false
        breakScreenOCRTask = nil
        guard appConfig.breakScreenOCREnabled else {
            persistOCRDiagnostic("discarded reason=disabled-after-start elapsed_ms=\(elapsedMilliseconds)")
            return
        }

        guard result.succeeded else {
            breakScreenOCRMatches.reset()
            let failure = result.failureDescription ?? "unknown Vision error"
            persistOCRDiagnostic("failed request=\(requestID.uuidString) elapsed_ms=\(elapsedMilliseconds) observations=\(result.observationCount) error=\(failure)")
            recordBreakScreenOCRFailure("failed", generation: generation)
            return
        }
        breakScreenOCRConsecutiveFailures = 0

        let currentSignature = result.matched
            ? Self.breakScreenSignature(
                from: frameImage,
                width: Self.breakScreenSignatureWidth,
                height: Self.breakScreenSignatureHeight
            )
            : nil
        let stableMatchedFrame = breakScreenOCRMatches.record(
            matched: result.matched, signature: currentSignature, threshold: Self.breakScreenMatchThreshold
        )

        let requiredMatches = max(1, min(10, appConfig.breakScreenOCRRequiredMatches))
        let confidence = String(format: "%.3f", result.maximumConfidence)
        persistOCRDiagnostic(
            "completed request=\(requestID.uuidString) elapsed_ms=\(elapsedMilliseconds) observations=\(result.observationCount) "
                + "max_confidence=\(confidence) "
                + "accurate_fallback=\(result.usedAccurateFallback) matched=\(result.matched) "
                + "consecutive_matches=\(breakScreenOCRMatches.count) required_matches=\(requiredMatches)"
        )
        guard breakScreenOCRMatches.count >= requiredMatches else { return }

        breakScreenOCRMatches.reset()
        if stableMatchedFrame { learnBreakScreenTemplate(from: frameImage, source: .ocr) }
        guard !breakEnforced else { return }
        breakEnforced = true
        breakEnforcedAt = Date()
        pendingBreakOfflineReason = "Break detection: break/end message detected on stream"
        let preview = String(result.text.prefix(120)).trimmingCharacters(in: .whitespacesAndNewlines)
        addLog(preview.isEmpty
            ? pendingBreakOfflineReason!
            : "\(pendingBreakOfflineReason!) (\(preview))")
    }

    private func recordBreakScreenOCRFailure(
        _ reason: String,
        generation: UInt64,
        elapsedMilliseconds: Int? = nil,
        configuredTimeoutMilliseconds: Int? = nil
    ) {
        guard generation == breakScreenOCRGeneration else { return }
        isBreakScreenOCRRunning = false
        breakScreenOCRTask = nil
        breakScreenOCRMatches.reset()
        breakScreenOCRConsecutiveFailures += 1
        if let elapsedMilliseconds, let configuredTimeoutMilliseconds {
            persistOCRDiagnostic(
                "timeout elapsed_ms=\(elapsedMilliseconds) configured_timeout_ms=\(configuredTimeoutMilliseconds)"
            )
        }

        let failureLimit = max(1, min(20, appConfig.breakScreenOCRCircuitFailures))
        let cooldownMinutes = max(1, min(180, appConfig.breakScreenOCRCircuitCooldownMinutes))
        if breakScreenOCRConsecutiveFailures >= failureLimit {
            breakScreenOCRCircuitOpenUntil = Date().addingTimeInterval(TimeInterval(cooldownMinutes * 60))
            persistOCRDiagnostic("circuit-open reason=\(reason) failures=\(breakScreenOCRConsecutiveFailures) cooldown_s=\(cooldownMinutes * 60)")
            logOCRFailure("Break-screen OCR paused for \(cooldownMinutes)m after \(failureLimit) consecutive \(reason) samples")
        } else {
            persistOCRDiagnostic("failure reason=\(reason) consecutive_failures=\(breakScreenOCRConsecutiveFailures) limit=\(failureLimit)")
            logOCRFailure("Break-screen OCR \(reason); failure \(breakScreenOCRConsecutiveFailures)/\(failureLimit)")
        }
    }

    private func finishBreakScreenOCRCancellation(generation: UInt64) {
        guard generation == breakScreenOCRGeneration else { return }
        isBreakScreenOCRRunning = false
        breakScreenOCRTask = nil
        breakScreenOCRMatches.reset()
        persistOCRDiagnostic("cancelled reason=channel-or-session-state-reset")
    }

    private func logOCRTimeoutContext(requestID: UUID, source: String, elapsed: Int, timeout: TimeInterval, load: String) async {
        let automatic = await recordingCoordinator.getStats().activeRecordings
        let manual = await manualRecordingSlotManager.getActiveSlotCount()
        persistOCRDiagnostic("timeout-context request=\(requestID.uuidString) source=\(source) elapsed_ms=\(elapsed) configured_timeout_ms=\(Int(timeout * 1_000)) handler_delay_ms=\(max(0, elapsed - Int(timeout * 1_000))) automatic_slots=\(automatic) manual_slots=\(manual) \(load)")
    }

    private func logOCRFailure(_ message: String) {
        guard Date().timeIntervalSince(lastOCRFailureLogAt) >= 60 else { return }
        lastOCRFailureLogAt = Date()
        addLog(message)
    }

    private func persistOCRDiagnostic(_ message: String) {
        let channel = config.username
        Task {
            await FileLogger.shared.logOCRDiagnostic(message, channel: channel)
        }
    }

    private func logVisionFailure(_ message: String) {
        guard Date().timeIntervalSince(lastVisionFailureLogAt) >= 60 else { return }
        lastVisionFailureLogAt = Date()
        addLog(message)
    }

    private func evaluateBreakSignalIfNeeded(
        frameImage: CGImage,
        visionResult: BreakFrameVisionResult
    ) -> Bool {
        if manualBreakOverrideActive {
            if !breakEnforced {
                breakEnforced = true
                breakEnforcedAt = Date()
                pendingBreakOfflineReason = "Manual break override: channel marked as on break"
            }
            return true
        }

        let analysisIntervalSeconds = TimeInterval(max(5, min(60, appConfig.breakAnalysisIntervalSeconds)))
        // Break analysis currently runs via thumbnail refresh (~5s cadence).
        // Cap the effective interval to this cadence to avoid extra lag.
        let effectiveAnalysisIntervalSeconds = min(analysisIntervalSeconds, 5.0)
        let staticThresholdSeconds = TimeInterval(max(1, min(180, appConfig.breakStaticThresholdMinutes))) * 60
        let noPersonThresholdSeconds = TimeInterval(max(1, min(60, appConfig.breakNoPersonNoMotionThresholdMinutes))) * 60
        let noPersonBadgeThresholdSeconds = min(90.0, max(20.0, noPersonThresholdSeconds / 3.0))
        let sustainedNoPersonEvidenceThresholdSeconds = min(noPersonThresholdSeconds, max(120.0, noPersonBadgeThresholdSeconds * 2.0))
        let personDetectionGraceSeconds = max(30.0, effectiveAnalysisIntervalSeconds * 6.0)

        let now = Date()
        if let carryExpiry = noPersonCarryExpiryAt, now > carryExpiry {
            noPersonStreakSeconds = 0
            noPersonNoMotionStreakSeconds = 0
            isNoPersonLikely = false
            latestPersonDetected = nil
            lastPersonSeenAt = nil
            noPersonEvidenceExpiryAt = nil
            activePersonMotionSeconds = 0
            noPersonCarryExpiryAt = nil
        }

        if let noPersonEvidenceExpiryAt, now > noPersonEvidenceExpiryAt {
            self.noPersonEvidenceExpiryAt = nil
            activePersonMotionSeconds = 0
        }

        if let last = lastBreakAnalysisAt,
           now.timeIntervalSince(last) < effectiveAnalysisIntervalSeconds {
            return false
        }

        let elapsed = max(
            effectiveAnalysisIntervalSeconds,
            lastBreakAnalysisAt.map { now.timeIntervalSince($0) } ?? effectiveAnalysisIntervalSeconds
        )
        lastBreakAnalysisAt = now

        guard let currentLuma = lumaFrame(from: frameImage, size: Self.breakAnalysisImageSize) else {
            resetBreakDetectionState()
            return false
        }

        let motionScore: Double?
        if let previousLuma = lastBreakLumaFrame, previousLuma.count == currentLuma.count {
            motionScore = meanAbsoluteDifference(previousLuma, currentLuma)
        } else {
            motionScore = nil
        }
        lastBreakLumaFrame = currentLuma

        let hasPerson = visionResult.hasPerson
        lastRawPersonDetection = hasPerson
        if hasPerson {
            latestPersonDetected = true
            lastPersonSeenAt = now
            if activeRecordingFirstPersonDetectedAt == nil {
                activeRecordingFirstPersonDetectedAt = now
            }
            notePersonDetectionForActiveRecording(at: now)
        } else if let lastSeenAt = lastPersonSeenAt,
                  now.timeIntervalSince(lastSeenAt) <= personDetectionGraceSeconds {
            latestPersonDetected = true
        } else {
            latestPersonDetected = false
        }
        let effectivePersonDetected = latestPersonDetected ?? hasPerson
        if !effectivePersonDetected {
            if noPersonSince == nil {
                noPersonSince = now
                addLog("No person detected in stream; no-person timer started")
            }
        } else if let since = noPersonSince {
            addLog("Person detected again after \(Int(now.timeIntervalSince(since)))s without a person")
            noPersonSince = nil
        }
        let isStaticFrame = (motionScore ?? 1.0) <= Self.breakStaticMotionThreshold
        let isLowMotion = (motionScore ?? 1.0) <= Self.breakLowMotionThreshold

        if !effectivePersonDetected {
            noPersonStreakSeconds += elapsed
        } else {
            noPersonStreakSeconds = 0
        }

        if motionScore != nil, isStaticFrame, !effectivePersonDetected {
            staticFrameStreakSeconds += elapsed
        } else {
            staticFrameStreakSeconds = 0
        }

        if motionScore != nil, !effectivePersonDetected, isLowMotion {
            noPersonNoMotionStreakSeconds += elapsed
        } else {
            noPersonNoMotionStreakSeconds = 0
        }
        isNoPersonLikely = noPersonNoMotionStreakSeconds >= noPersonBadgeThresholdSeconds

        if noPersonNoMotionStreakSeconds >= sustainedNoPersonEvidenceThresholdSeconds {
            noPersonEvidenceExpiryAt = now.addingTimeInterval(Self.noPersonOfflineCarryWindowSeconds)
        }

        if effectivePersonDetected && !isLowMotion {
            activePersonMotionSeconds += elapsed
        } else {
            activePersonMotionSeconds = 0
        }

        if activePersonMotionSeconds >= 120 {
            noPersonEvidenceExpiryAt = nil
        }

        let hasSustainedNoPersonEvidence = noPersonEvidenceExpiryAt.map { now <= $0 } ?? false

        if hasSustainedNoPersonEvidence,
           staticFrameStreakSeconds >= Self.noPersonThenStaticConfirmSeconds {
            breakEnforced = true
            breakEnforcedAt = now
            pendingBreakOfflineReason = "Break detection: sustained no-person period followed by confirmed static image"
            addLog(pendingBreakOfflineReason ?? "Break detection: no-person + static image")
            return true
        }

        if Self.shouldEnforceStaticBreak(
            staticFrameSeconds: staticFrameStreakSeconds,
            staticThresholdSeconds: staticThresholdSeconds,
            hasPerson: effectivePersonDetected
        ) {
            breakEnforced = true
            breakEnforcedAt = now
            pendingBreakOfflineReason = "Break detection: stream has looked static for \(Int(staticFrameStreakSeconds))s"
            addLog(pendingBreakOfflineReason ?? "Break detection: static stream")
            return true
        }

        if Self.shouldEnforceNoPersonBreak(
            noPersonNoMotionSeconds: noPersonNoMotionStreakSeconds,
            staticFrameSeconds: staticFrameStreakSeconds,
            noPersonThresholdSeconds: noPersonThresholdSeconds
        ) {
            breakEnforced = true
            breakEnforcedAt = now
            pendingBreakOfflineReason = "Break detection: no person + minimal motion for \(Int(noPersonNoMotionStreakSeconds))s"
            addLog(pendingBreakOfflineReason ?? "Break detection: no person + no motion")
            return true
        }

        return false
    }

    private func lumaFrame(from image: CGImage, size: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: size * size)
        guard let context = CGContext(
            data: &pixels,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return pixels
    }

    nonisolated static func breakScreenSignature(
        from image: CGImage,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let count = Double(max(1, pixels.count))
        let mean = pixels.reduce(0.0) { $0 + Double($1) } / count
        let variance = pixels.reduce(0.0) {
            let delta = Double($1) - mean
            return $0 + delta * delta
        } / count
        let standardDeviation = max(24.0, sqrt(variance))

        return pixels.map { pixel in
            let normalized = 128.0 + (Double(pixel) - mean) * 48.0 / standardDeviation
            return UInt8(max(0.0, min(255.0, normalized)))
        }
    }

    nonisolated static func breakScreenDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 1.0 }
        let total = zip(lhs, rhs).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(total) / Double(lhs.count * 255)
    }

    private func meanAbsoluteDifference(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 1.0 }

        var totalDifference: Int = 0
        for index in lhs.indices {
            totalDifference += abs(Int(lhs[index]) - Int(rhs[index]))
        }

        return Double(totalDifference) / Double(lhs.count * 255)
    }

    nonisolated private static func recognizeBreakScreenText(
        _ image: CGImage,
        keywords: [String]
    ) -> BreakScreenOCRResult {
        struct Recognition: Sendable {
            let matched: Bool
            let text: String
            let observationCount: Int
            let maximumConfidence: Float
        }

        func recognize(_ level: VNRequestTextRecognitionLevel) throws -> Recognition {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = level
            request.revision = VNRecognizeTextRequestRevision3
            request.recognitionLanguages = ["en-US"]
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            let candidates = (request.results ?? []).compactMap { $0.topCandidates(1).first }
            let recognizedLines = candidates.compactMap { candidate -> String? in
                candidate.confidence >= 0.30 ? candidate.string : nil
            }
            let text = recognizedLines.joined(separator: "\n")
            return Recognition(
                matched: containsBreakScreenMessage(text, additionalKeywords: keywords),
                text: text,
                observationCount: recognizedLines.count,
                maximumConfidence: candidates.map(\.confidence).max() ?? 0
            )
        }

        do {
            let fast = try recognize(.fast)
            guard !fast.matched,
                  fast.observationCount == 0 || fast.maximumConfidence < 0.80 else {
                return BreakScreenOCRResult(
                    succeeded: true,
                    matched: fast.matched,
                    text: fast.text,
                    observationCount: fast.observationCount,
                    maximumConfidence: fast.maximumConfidence,
                    usedAccurateFallback: false,
                    failureDescription: nil
                )
            }
            guard let accurate = try? recognize(.accurate),
                  accurate.matched || accurate.maximumConfidence >= fast.maximumConfidence else {
                return BreakScreenOCRResult(
                    succeeded: true,
                    matched: false,
                    text: fast.text,
                    observationCount: fast.observationCount,
                    maximumConfidence: fast.maximumConfidence,
                    usedAccurateFallback: false,
                    failureDescription: nil
                )
            }
            return BreakScreenOCRResult(
                succeeded: true,
                matched: accurate.matched,
                text: accurate.text,
                observationCount: accurate.observationCount,
                maximumConfidence: accurate.maximumConfidence,
                usedAccurateFallback: true,
                failureDescription: nil
            )
        } catch {
            return BreakScreenOCRResult(
                succeeded: false,
                matched: false,
                text: "",
                observationCount: 0,
                maximumConfidence: 0,
                usedAccurateFallback: false,
                failureDescription: error.localizedDescription
            )
        }
    }

    nonisolated private static func detectHumanPresenceInImage(_ image: CGImage) -> Bool {
        let faceRequest = VNDetectFaceRectanglesRequest()
        let fullBodyRequest = VNDetectHumanRectanglesRequest()
        fullBodyRequest.upperBodyOnly = false
        let upperBodyRequest = VNDetectHumanRectanglesRequest()
        upperBodyRequest.upperBodyOnly = true

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([faceRequest, fullBodyRequest, upperBodyRequest])
            let hasFace = !(faceRequest.results?.isEmpty ?? true)
            let hasFullBody = !(fullBodyRequest.results?.isEmpty ?? true)
            let hasUpperBody = !(upperBodyRequest.results?.isEmpty ?? true)
            return hasFace || hasFullBody || hasUpperBody
        } catch {
            // Fail open to avoid false positives if Vision cannot analyze the frame.
            return true
        }
    }

    private func detectHumanPresence(inVideoAtPath videoPath: String) async -> Bool? {
        guard FileManager.default.fileExists(atPath: videoPath) else {
            return true
        }

        let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true
        imageGenerator.maximumSize = CGSize(width: 960, height: 540)
        imageGenerator.requestedTimeToleranceBefore = CMTime(seconds: 0.8, preferredTimescale: 600)
        imageGenerator.requestedTimeToleranceAfter = CMTime(seconds: 0.8, preferredTimescale: 600)

        let duration: CMTime
        do {
            duration = try await withAsyncDeadline(seconds: 4.0, cancelOperation: {}) {
                try await asset.load(.duration)
            }
        } catch {
            duration = CMTime(seconds: 3.0, preferredTimescale: 600)
        }

        let durationSeconds = max(0.0, duration.seconds.isFinite ? duration.seconds : 0.0)
        let candidateSeconds: [Double]
        if durationSeconds > 0 {
            candidateSeconds = [
                min(0.5, durationSeconds),
                min(1.4, durationSeconds),
                max(0.0, durationSeconds * 0.5),
                max(0.0, durationSeconds - 0.35)
            ]
        } else {
            candidateSeconds = [0.0, 0.6, 1.2]
        }

        var analyzedFrame = false
        var visitedTimes = Set<Int>()
        for seconds in candidateSeconds {
            let key = Int((seconds * 10.0).rounded())
            if visitedTimes.contains(key) {
                continue
            }
            visitedTimes.insert(key)

            let targetTime = CMTime(seconds: seconds, preferredTimescale: 600)
            guard let cgImage = try? await imageGenerator.image(at: targetTime).image else {
                continue
            }

            analyzedFrame = true
            guard let hasPerson = await analyzePersonInFrame(cgImage) else {
                return nil
            }
            if hasPerson {
                return true
            }
        }

        // If we couldn't decode any frame, fail open rather than block recording start.
        return analyzedFrame ? false : true
    }
    
    private func generateThumbnail(from videoPath: String) async -> Bool {
        let result = await generateThumbnailDetailed(from: videoPath, analyzeForBreak: false)
        return result.success
    }

    private func generateThumbnailDetailed(from videoPath: String, analyzeForBreak: Bool) async -> ThumbnailGenerationResult {
        guard FileManager.default.fileExists(atPath: videoPath) else {
            return ThumbnailGenerationResult(success: false, breakDetected: false)
        }
        
        let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true
        imageGenerator.maximumSize = CGSize(width: 960, height: 540)
        
        do {
            // For large files, loading duration can be slow. Use a timeout.
            let duration: CMTime
            do {
                duration = try await withAsyncDeadline(
                    seconds: 10.0,
                    cancelOperation: { asset.cancelLoading() }
                ) {
                    try await asset.load(.duration)
                }
            } catch is AsyncDeadlineExceeded {
                addLog("Thumbnail metadata load exceeded 10s; trying with a fixed 10s frame time")
                duration = CMTime(seconds: 10.0, preferredTimescale: 600)
            } catch is CancellationError {
                return ThumbnailGenerationResult(success: false, breakDetected: false)
            } catch {
                if Task.isCancelled {
                    return ThumbnailGenerationResult(success: false, breakDetected: false)
                }
                // A newly created or still-growing file may not expose duration yet.
                duration = CMTime(seconds: 10.0, preferredTimescale: 600)
            }
            
            // For very large files, extract frame from early in the video (10 sec)
            // For smaller files, prefer near the end (2 sec before end)
            let targetTime: CMTime
            if duration.seconds > 600 { // > 10 minutes
                // Large file: use frame from 10 seconds in
                targetTime = CMTime(seconds: 10.0, preferredTimescale: 600)
            } else {
                // Normal file: use frame from 2 seconds before end
                targetTime = CMTime(seconds: max(0, duration.seconds - 2.0), preferredTimescale: 600)
            }
            
            let cgImage = try await imageGenerator.image(at: targetTime).image
            let breakDetected = analyzeForBreak ? await analyzeBreakFrameAndEvaluate(cgImage) : false
            
            // Save thumbnail to persistent app support directory
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let appFolder = appSupport.appendingPathComponent("ChaturbateDVR")
            let thumbnailsDir = appFolder.appendingPathComponent("thumbnails")
            try? FileManager.default.createDirectory(at: thumbnailsDir, withIntermediateDirectories: true)
            
            let newThumbnailPath = thumbnailsDir.appendingPathComponent("\(config.username)_thumb.jpg").path
            let thumbnailURL = URL(fileURLWithPath: newThumbnailPath)
            
            // Delete old thumbnail if it exists
            if let oldPath = thumbnailPath, FileManager.default.fileExists(atPath: oldPath) {
                try? FileManager.default.removeItem(atPath: oldPath)
            }
            
            let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            if let tiffData = image.tiffRepresentation,
               let bitmapImage = NSBitmapImageRep(data: tiffData),
                    let jpegData = bitmapImage.representation(using: .jpeg, properties: [.compressionFactor: 0.70]) {
                try jpegData.write(to: thumbnailURL)
                thumbnailPath = newThumbnailPath
                addLog("✓ Thumbnail generated successfully")
                return ThumbnailGenerationResult(success: true, breakDetected: breakDetected)
            }
            return ThumbnailGenerationResult(success: false, breakDetected: breakDetected)
        } catch {
            // Silently fail on most errors - thumbnails are nice-to-have
            addLog("Thumbnail generation failed: \(error.localizedDescription)")
            return ThumbnailGenerationResult(success: false, breakDetected: false)
        }
    }
}

struct BreakScreenOCRMatchTracker {
    private(set) var count = 0
    private var previousSignature: [UInt8]?

    mutating func record(matched: Bool, signature: [UInt8]?, threshold: Double) -> Bool {
        guard matched else {
            reset()
            return false
        }
        count += 1
        let stable = signature.flatMap { current in
            previousSignature.map { Channel.breakScreenDifference($0, current) <= threshold }
        } ?? false
        previousSignature = signature
        return stable
    }

    mutating func reset() {
        count = 0
        previousSignature = nil
    }
}
