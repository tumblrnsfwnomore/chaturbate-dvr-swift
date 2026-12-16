import Foundation
import Combine
import AppKit
import AVFoundation
import Darwin

struct FollowedImportPreview {
    let found: [String]
    let existing: [String]
    let toAdd: [String]
}

struct BioBackfillProgress {
    let completed: Int
    let total: Int
    let currentChannel: String
}

enum RecordingEditError: LocalizedError {
    case invalidTrimRange
    case invalidSplitPoints
    case invalidSelection
    case recordingMissing
    case recordingStillActive
    case ffmpegUnavailable
    case ffmpegFailed(String)
    case outputMissing

    var errorDescription: String? {
        switch self {
        case .invalidTrimRange:
            return "Trim range is invalid. End time must be greater than start time."
        case .invalidSplitPoints:
            return "Split points must be unique and between the start and end of the recording."
        case .invalidSelection:
            return "Selection is invalid for this edit operation. Select at least two recordings to combine."
        case .recordingMissing:
            return "Recording file is missing from disk."
        case .recordingStillActive:
            return "Recording is still active/finalizing and cannot be trimmed yet."
        case .ffmpegUnavailable:
            return "ffmpeg is required for editing but was not found on this Mac."
        case .ffmpegFailed(let details):
            return "ffmpeg edit failed: \(details)"
        case .outputMissing:
            return "Edit output was not created."
        }
    }
}

enum RecordingOptimizationCodec: String, CaseIterable, Identifiable, Sendable {
    case h264 = "H.264"
    case hevc = "H.265 / HEVC"

    var id: String { rawValue }
}

struct RecordingOptimizationOptions: Sendable {
    let codec: RecordingOptimizationCodec
    let crf: Int
    let replaceOriginal: Bool

    init(codec: RecordingOptimizationCodec, crf: Int, replaceOriginal: Bool = false) {
        self.codec = codec
        self.crf = crf
        self.replaceOriginal = replaceOriginal
    }
}

struct RecordingBulkTrashResult {
    let movedPaths: [String]
    let failures: [String: String]
}

private final class OptimizationProcessRegistry: @unchecked Sendable {
    static let shared = OptimizationProcessRegistry()
    private let lock = NSLock()
    private var processes: [String: Process] = [:]

    func register(_ id: String, process: Process) {
        lock.lock()
        processes[id] = process
        lock.unlock()
    }

    func unregister(_ id: String) {
        lock.lock()
        processes.removeValue(forKey: id)
        lock.unlock()
    }

    func cancel(_ id: String) {
        lock.lock()
        let process = processes[id]
        lock.unlock()
        guard let process, process.isRunning else { return }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
            if process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
            }
        }
    }
}

enum RecordingRepairState: Equatable {
    case pendingScan
    case scanning
    case good
    case needsRemux
    case queued
    case remuxing
    case repaired
    case failed(String)
    case unsupported
}

struct RecordingRepairSummary: Equatable {
    let pendingScan: Int
    let scanning: Int
    let good: Int
    let needsRemux: Int
    let queued: Int
    let remuxing: Int
    let repaired: Int
    let failed: Int

    static let empty = RecordingRepairSummary(
        pendingScan: 0,
        scanning: 0,
        good: 0,
        needsRemux: 0,
        queued: 0,
        remuxing: 0,
        repaired: 0,
        failed: 0
    )
}

enum RequestPriority {
    case high    // Active recording segment/playlist fetches, init segment refreshes
    case normal  // Status checks, playback URL refreshes
    case low     // Thumbnails, bio fetches, preview generation
    
    var sortOrder: Int {
        switch self {
        case .high:   return 0
        case .normal: return 1
        case .low:    return 2
        }
    }
}

actor RequestCoordinator {
    struct Stats {
        let activeRequests: Int
        let queuedRequests: Int
        let maxConcurrent: Int
        let saturationEvents: Int
        let averageWaitMs: Int
        let maxWaitMs: Int
        let stalledTasks: Int  // Tasks waiting > 30 seconds
    }

    private struct PrioritizedTask {
        let priority: RequestPriority
        let continuation: CheckedContinuation<Void, Never>
        let startTime: Date
    }

    private var activeRequests: Int = 0
    private var maxConcurrent: Int
    private var waitingTasks: [PrioritizedTask] = []
    private var saturationEvents: Int = 0
    private var totalWaitMs: Int = 0
    private var waitSamples: Int = 0
    private var maxObservedWaitMs: Int = 0
    
    init(maxConcurrent: Int) {
        self.maxConcurrent = maxConcurrent
    }
    
    func updateMaxConcurrent(_ max: Int) {
        maxConcurrent = max
        // Resume waiting tasks (they're already sorted by priority during insertion)
        while activeRequests < maxConcurrent && !waitingTasks.isEmpty {
            let task = waitingTasks.removeFirst()
            activeRequests += 1
            task.continuation.resume()
        }
    }
    
    func acquireSlot(priority: RequestPriority = .normal) async {
        if activeRequests < maxConcurrent {
            activeRequests += 1
            return
        }

        saturationEvents += 1
        let waitStart = Date()
        
        await withCheckedContinuation { continuation in
            let task = PrioritizedTask(priority: priority, continuation: continuation, startTime: waitStart)
            // Insert task in priority order (high priority first)
            var insertIndex = waitingTasks.count
            for (index, existingTask) in waitingTasks.enumerated() {
                if priority.sortOrder < existingTask.priority.sortOrder {
                    insertIndex = index
                    break
                }
            }
            waitingTasks.insert(task, at: insertIndex)
        }

        let waitedMs = max(0, Int(Date().timeIntervalSince(waitStart) * 1000))
        totalWaitMs += waitedMs
        waitSamples += 1
        maxObservedWaitMs = max(maxObservedWaitMs, waitedMs)
    }
    
    func releaseSlot(priority: RequestPriority = .normal) {
        activeRequests -= 1
        // Ensure we don't go negative (should never happen, but guards against bugs)
        if activeRequests < 0 {
            activeRequests = 0
        }
        
        // Resume the next waiting task (tasks are kept in priority order during insertion)
        if !waitingTasks.isEmpty && activeRequests < maxConcurrent {
            let task = waitingTasks.removeFirst()
            activeRequests += 1
            task.continuation.resume()
        }
    }

    func getStats() -> Stats {
        let average = waitSamples > 0 ? (totalWaitMs / waitSamples) : 0
        let now = Date()
        let stalledCount = waitingTasks.filter { now.timeIntervalSince($0.startTime) > 30 }.count
        return Stats(
            activeRequests: activeRequests,
            queuedRequests: waitingTasks.count,
            maxConcurrent: maxConcurrent,
            saturationEvents: saturationEvents,
            averageWaitMs: average,
            maxWaitMs: maxObservedWaitMs,
            stalledTasks: stalledCount
        )
    }
}

func runPacedStatusChecks<Item: Sendable>(
    _ items: [Item],
    maxConcurrent: Int,
    spacingNanoseconds: UInt64,
    check: @escaping @Sendable (Item) async -> Void
) async {
    guard maxConcurrent > 0 else { return }
    await withTaskGroup(of: Void.self) { group in
        var inFlight = 0
        for (index, item) in items.enumerated() {
            guard !Task.isCancelled else { break }
            if inFlight == maxConcurrent {
                await group.next()
                inFlight -= 1
            }
            guard !Task.isCancelled else { break }
            group.addTask { await check(item) }
            inFlight += 1
            if index + 1 < items.count && spacingNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: spacingNanoseconds)
                } catch {
                    break
                }
            }
        }
    }
}

func pausedStatusCheckPrecedes(
    _ lhs: (username: String, lastOnlineAt: Int64?),
    _ rhs: (username: String, lastOnlineAt: Int64?)
) -> Bool {
    let lhsLastOnline = lhs.lastOnlineAt ?? 0
    let rhsLastOnline = rhs.lastOnlineAt ?? 0
    if lhsLastOnline != rhsLastOnline {
        return lhsLastOnline > rhsLastOnline
    }
    return lhs.username.lowercased() < rhs.username.lowercased()
}

/// Manages recording slots exclusively for manual "Record Now" requests.
/// Manual recordings ALWAYS get their own slot immediately with no waiting.
/// The slot is automatically retired when the recording finishes.
actor ManualRecordingSlotManager {
    private struct ActiveSlot {
        let username: String
        let slotID: UUID
    }

    private var activeSlots: [ActiveSlot] = []

    /// Request a new slot for a manual recording.
    /// Always succeeds immediately and returns a slot ID.
    func acquireSlot(for username: String) -> UUID {
        let slotID = UUID()
        activeSlots.append(ActiveSlot(username: username, slotID: slotID))
        return slotID
    }

    /// Release a manual recording slot.
    func releaseSlot(slotID: UUID) {
        activeSlots.removeAll { $0.slotID == slotID }
    }

    /// Get count of active manual recording slots.
    func getActiveSlotCount() -> Int {
        activeSlots.count
    }

    /// Get usernames currently recording manually.
    func getActiveUsernames() -> [String] {
        activeSlots.map { $0.username }
    }
}

actor RecordingCoordinator {
    struct Stats {
        let activeRecordings: Int
        let queuedRecordings: Int
        let maxConcurrent: Int
    }

    struct QueueSnapshot: Encodable {
        let activeUsernames: [String]
        let waitingUsernames: [String]
        let maxConcurrent: Int
        let recordingEnabled: Bool
        let isManualHoldEnabled: Bool
    }

    private struct WaitingTask {
        let id: UUID
        let username: String
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var activeRecordings: Int = 0
    private var activeCountsByUsername: [String: Int] = [:]
    private var maxConcurrent: Int
    private var recordingEnabled: Bool = true
    private var isManualHoldEnabled: Bool = false
    private var waitingTasks: [WaitingTask] = []
    private let staleWaitTimeoutSeconds: TimeInterval?

    init(maxConcurrent: Int, staleWaitTimeoutSeconds: TimeInterval? = nil) {
        self.maxConcurrent = maxConcurrent
        self.staleWaitTimeoutSeconds = staleWaitTimeoutSeconds
    }

    private var isUnlimited: Bool {
        maxConcurrent <= 0
    }

    private func reconcileActiveRecordingCount() {
        let derivedActiveCount = activeCountsByUsername.values.reduce(0, +)
        if derivedActiveCount != activeRecordings {
            activeRecordings = max(derivedActiveCount, 0)
        }
    }

    private func resumeWaitingTasksIfPossible() {
        guard recordingEnabled, !isManualHoldEnabled else { return }

        // Keep totals consistent so stale counters cannot block queue wake-ups.
        reconcileActiveRecordingCount()

        if isUnlimited {
            while !waitingTasks.isEmpty {
                let waitingTask = waitingTasks.removeFirst()
                activeRecordings += 1
                activeCountsByUsername[waitingTask.username, default: 0] += 1
                waitingTask.continuation.resume(returning: true)
            }
            return
        }

        while activeRecordings < maxConcurrent && !waitingTasks.isEmpty {
            let waitingTask = waitingTasks.removeFirst()
            activeRecordings += 1
            activeCountsByUsername[waitingTask.username, default: 0] += 1
            waitingTask.continuation.resume(returning: true)
        }
    }

    func updateMaxConcurrent(_ max: Int) {
        maxConcurrent = max
        resumeWaitingTasksIfPossible()
    }

    func setRecordingEnabled(_ enabled: Bool) {
        recordingEnabled = enabled
        resumeWaitingTasksIfPossible()
    }

    func setManualQueueHold(_ enabled: Bool) {
        isManualHoldEnabled = enabled
        resumeWaitingTasksIfPossible()
    }

    func acquireSlot(for username: String, forManualRecording: Bool = false) async -> Bool {
        if (recordingEnabled || forManualRecording) && !isManualHoldEnabled && (isUnlimited || activeRecordings < maxConcurrent) {
            activeRecordings += 1
            activeCountsByUsername[username, default: 0] += 1
            return true
        }

        let waitingTaskID = UUID()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                waitingTasks.append(WaitingTask(id: waitingTaskID, username: username, continuation: continuation))

                if let timeout = staleWaitTimeoutSeconds, timeout > 0 {
                    Task { [weak self] in
                        guard let self else { return }
                        try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                        await self.removeWaitingTask(withID: waitingTaskID, resumeWith: false)
                    }
                }
            }
        }, onCancel: {
            Task { [weak self] in
                guard let self else { return }
                await self.removeWaitingTask(withID: waitingTaskID, resumeWith: false)
            }
        })
    }

    private func removeWaitingTask(withID id: UUID, resumeWith result: Bool) {
        guard let index = waitingTasks.firstIndex(where: { $0.id == id }) else { return }
        let waitingTask = waitingTasks.remove(at: index)
        waitingTask.continuation.resume(returning: result)
    }

    func cancelPendingSlotRequest(for username: String) {
        guard !waitingTasks.isEmpty else { return }

        let matchingTasks = waitingTasks.filter { $0.username == username }
        for waitingTask in matchingTasks {
            waitingTask.continuation.resume(returning: false)
        }

        waitingTasks.removeAll { $0.username == username }
    }

    func releaseSlot(for username: String) {
        if activeRecordings > 0 {
            activeRecordings -= 1
        }
        if let count = activeCountsByUsername[username] {
            if count <= 1 {
                activeCountsByUsername.removeValue(forKey: username)
            } else {
                activeCountsByUsername[username] = count - 1
            }
        }
        resumeWaitingTasksIfPossible()
    }

    func reorderWaitingQueue(usernames: [String]) {
        guard waitingTasks.count > 1 else { return }

        var remaining = waitingTasks
        var reordered: [WaitingTask] = []

        for username in usernames {
            if let index = remaining.firstIndex(where: { $0.username == username }) {
                reordered.append(remaining.remove(at: index))
            }
        }

        if !remaining.isEmpty {
            reordered.append(contentsOf: remaining)
        }

        waitingTasks = reordered
    }

    func getQueueSnapshot() -> QueueSnapshot {
        reconcileActiveRecordingCount()
        return QueueSnapshot(
            activeUsernames: activeCountsByUsername
                .sorted { $0.key < $1.key }
                .map(\.key),
            waitingUsernames: waitingTasks.map { $0.username },
            maxConcurrent: maxConcurrent,
            recordingEnabled: recordingEnabled,
            isManualHoldEnabled: isManualHoldEnabled
        )
    }

    func getStats() -> Stats {
        reconcileActiveRecordingCount()
        return Stats(
            activeRecordings: activeRecordings,
            queuedRecordings: waitingTasks.count,
            maxConcurrent: maxConcurrent
        )
    }
}

@MainActor
class ChannelManager: ObservableObject {
    private enum SessionValidation {
        case valid
        case invalid
        case unavailable
        case notConfigured
    }
    nonisolated private static let visibleWorkingFilePrefix = "cbdvr_inprogress_"

    /// Fixed once per process so recovery cutoffs never drift forward past live recordings.
    private static let processLaunchUnix = Int64(Date().timeIntervalSince1970)
    private static var startupRecoveryClaimed = false

    /// Returns true only for the first manager created in this process.
    private static func claimStartupRecovery() -> Bool {
        guard !startupRecoveryClaimed else { return false }
        startupRecoveryClaimed = true
        return true
    }

    /// Files modified within this window, or held by a live recorder, are never repaired.
    nonisolated private static let abandonedRecordingQuietSeconds: TimeInterval = 10 * 60

    /// True only when no live recorder owns the file and neither the final file nor its
    /// in-progress/hidden working copies have been written recently.
    nonisolated static func isClearlyAbandonedRecording(path: String) -> Bool {
        if LiveRecordingRegistry.shared.contains(path) {
            return false
        }
        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let candidates = [
            url.path,
            directory.appendingPathComponent(visibleWorkingFilePrefix + name).path,
            directory.appendingPathComponent("." + name).path,
        ]
        let now = Date()
        for candidate in candidates {
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: candidate))?[.modificationDate] as? Date else {
                continue
            }
            if now.timeIntervalSince(modified) < abandonedRecordingQuietSeconds {
                return false
            }
        }
        return true
    }

    private static let thumbnailBackfillNoVideoCooldownSeconds: TimeInterval = 10 * 60

    private struct MP4RepairCandidate {
        let path: String
        let channelName: String
        let modifiedAt: Date
        let sizeBytes: Int64
    }

    private enum RecordingRepairAuditDecision {
        case good
        case optionalRemux
        case needsRemux
    }

    private struct RecordingAuditMetrics {
        /// nil means ffprobe was not available; duration-based checks are skipped.
        let formatDuration: Double?
        /// nil means ffprobe was not available or stream duration was unavailable.
        let videoDuration: Double?
        let fileSize: Int64
        let moovInHead: Bool
        let moofInHead: Bool
        let malformedBoxes: Bool
    }

    private struct HeadBoxFlags {
        let moovInHead: Bool
        let moofInHead: Bool
    }

    private struct RepairedRecordingIndexEntry: Codable {
        let sizeBytes: Int64
        let modifiedAtUnix: TimeInterval
    }

    private enum BackgroundWorker: String, CaseIterable {
        case pausedStatus = "Paused status checks"
        case thumbnailBackfill = "Offline thumbnail backfill"
        case ledgerMaintenance = "Recording ledger maintenance"

        var staleThresholdSeconds: TimeInterval {
            switch self {
            case .pausedStatus:
                return 120
            case .thumbnailBackfill:
                return 120
            case .ledgerMaintenance:
                return 8 * 60
            }
        }
    }

    private enum RecordingAuditCacheDecision: String, Codable {
        case good
        case optionalRemux
        case needsRemux
    }

    private struct RecordingAuditCacheEntry: Codable {
        let sizeBytes: Int64
        let modifiedAtUnix: TimeInterval
        let decision: RecordingAuditCacheDecision
    }

    @Published var channels: [String: Channel] = [:]
    private var deletedChannelConfigs: [String: ChannelConfig] = [:]
    /// Source channel username -> existing channel its page redirects to. In-memory; rebuilt by periodic checks.
    @Published private(set) var mergeSuggestions: [String: String] = [:]
    @Published var appConfig = AppConfig()
    @Published var runtimeDiagnostics: RuntimeDiagnostics = .empty
    @Published private(set) var streamSessionDiagnosticMode: StreamSessionDiagnosticMode = .off
    @Published var networkNotice: String?
    @Published var isHydratingChannels: Bool = true
    @Published var recordingRepairStates: [String: RecordingRepairState] = [:]
    @Published var recordingRepairSummary: RecordingRepairSummary = .empty
    @Published var isRepairingFlaggedRecordings: Bool = false
    @Published var isRecordingRepairScanActive: Bool = false
    @Published var recordingRepairScanDetail: String?
    @Published var backgroundWorkerWarnings: [String] = []
    
    var channelCount: Int {
        channels.count
    }
    
    private let configURL: URL
    private let appConfigURL: URL
    private let applicationFolder: URL
    private let appConfigSaveQueue = DispatchQueue(label: "ChaturbateDVR.appConfigSave", qos: .utility)
    private let repairIndexURL: URL
    private let auditCacheURL: URL
    private let recordingLedgerBackfillMarkerURL: URL
    private var repairedRecordingIndex: [String: RepairedRecordingIndexEntry] = [:]
    private var auditCache: [String: RecordingAuditCacheEntry] = [:]
    private var pausedStatusCheckTask: Task<Void, Never>?
    private var redirectCheckTask: Task<Void, Never>?
    private var offlineThumbnailBackfillTask: Task<Void, Never>?
    private var recordingLedgerMaintenanceTask: Task<Void, Never>?
    private var scheduledFollowedImportTask: Task<Void, Never>?
    private var retentionSweepTask: Task<Void, Never>?
    private var authenticationValidationTask: Task<Void, Never>?
    private var mp4RepairTask: Task<Void, Never>?
    private var recordingRepairRunTask: Task<Void, Never>?
    private var backgroundWorkerWatchdogTask: Task<Void, Never>?
    private var sleepTimerTask: Task<Void, Never>?
    private var recordingRepairRootPath: String?
    private var recordingRepairCurrentPath: String?
    private var recordingRepairStopAfterCurrentItem = false
    private var thumbnailBackfillIndex: Int = 0
    private var thumbnailBackfillCooldownUntil: [String: Date] = [:]
    private var lastFilesystemReconciliationAt: Date = .distantPast
    private let filesystemReconciliationInterval: TimeInterval = 5 * 60  // Reconcile every 5 minutes minimum
    private var newlyImportedChannels: Set<String> = []
    private let requestCoordinator: RequestCoordinator
    private let recordingRequestCoordinator: RequestCoordinator
    private let recordingCoordinator: RecordingCoordinator
    private let manualRecordingSlotManager: ManualRecordingSlotManager
    private let recordingLedger: RecordingLedger
    
    private var backgroundWorkerLastHeartbeat: [BackgroundWorker: Date] = [:]
    private var activeBackgroundWorkerAlerts: Set<BackgroundWorker> = []
    private var webServer: WebServer?
    private var webServerActivePort: Int = 0
    private var isShuttingDown = false

    var isAuthenticated: Bool {
        appConfig.isAuthenticated()
    }

    /// Compute segment download slots based on concurrent recordings limit
    /// If unlimited (0), allow up to 32 slots. Otherwise, use ~1.5x the recording limit to allow
    /// multiple segments per channel to download concurrently
    private func computeRecordingRequestSlots(for maxRecordings: Int) -> Int {
        if maxRecordings == 0 {
            return 32 // unlimited recordings, allow generous segment download parallelism
        }
        return max(8, min(50, maxRecordings * 2)) // 2x slots, capped at 50
    }

    static func makeApplicationManager() -> ChannelManager {
        ChannelManager(isolatedAppFolder: nil)
    }

    convenience init(testingAppFolder: URL) {
        self.init(isolatedAppFolder: testingAppFolder)
    }

    private init(isolatedAppFolder: URL?) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let appFolder = isolatedAppFolder ?? appSupport.appendingPathComponent("ChaturbateDVR")
        applicationFolder = appFolder
        try? FileManager.default.createDirectory(at: appFolder, withIntermediateDirectories: true)
        configURL = appFolder.appendingPathComponent("channels.json")
        appConfigURL = appFolder.appendingPathComponent("appconfig.json")
        repairIndexURL = appFolder.appendingPathComponent("recording-repair-index.json")
        auditCacheURL = appFolder.appendingPathComponent("recording-audit-cache.json")
        recordingLedgerBackfillMarkerURL = appFolder.appendingPathComponent("recording-ledger-backfill.done")
        
        // Initialize with defaults, will update after loading config
        requestCoordinator = RequestCoordinator(maxConcurrent: 4)
        // Recording requests get a dedicated pool so active recordings
        // never compete for slots with status checks and thumbnails
        recordingRequestCoordinator = RequestCoordinator(maxConcurrent: 8)
        recordingCoordinator = RecordingCoordinator(maxConcurrent: 0, staleWaitTimeoutSeconds: 90)
        manualRecordingSlotManager = ManualRecordingSlotManager()
        recordingLedger = isolatedAppFolder.map { RecordingLedger(appFolder: $0) } ?? RecordingLedger.shared

        if isolatedAppFolder != nil {
            if FileManager.default.fileExists(atPath: appConfigURL.path) {
                loadAppConfig()
            }
            if appConfig.outputDirectory.isEmpty {
                appConfig.outputDirectory = appFolder.appendingPathComponent("recordings").path
            }
            restoreDeletedChannelConfigsFromDisk()
            restoreStreamSessionDiagnosticMode()
            isHydratingChannels = false
            return
        }

        let ledgerForRepairs = recordingLedger
        RepairOutcomeObserver.shared.setHandler { [weak self] path, failureReason in
            await ledgerForRepairs.markAutoRepairOutcome(filePath: path, failureReason: failureReason)
            await self?.applyRepairOutcome(path: path, failureReason: failureReason)
        }

        Task { await FileLogger.shared.log("[app] launched \(AppBuildInfo.label)") }
        let launchUnix = Self.processLaunchUnix
        let shouldRunStartupRecovery = Self.claimStartupRecovery()

        Task {
            await recordingLedger.initialize()

            guard shouldRunStartupRecovery else { return }
            let recovered = await recordingLedger.recoverAbandonedActiveRecordings(activeBefore: launchUnix)
            if recovered.checked > 0 {
                await FileLogger.shared.log(
                    "[manager] recovered stale active/finalizing recordings on startup: checked=\(recovered.checked), finalized=\(recovered.finalizedWithWarning), missing=\(recovered.markedMissing)",
                    level: "WARN"
                )
            }

            if !recovered.autoRepairCandidates.isEmpty {
                await FileLogger.shared.log(
                    "[manager] starting automatic startup repair for \(recovered.autoRepairCandidates.count) recovered stale mp4 recording(s)",
                    level: "WARN"
                )

                var repairedCount = 0
                var failedCount = 0
                for candidate in recovered.autoRepairCandidates {
                    let failure = await Channel.repairExistingMP4(path: candidate.path, channel: candidate.channelUsername)
                    await recordingLedger.markAutoRepairOutcome(filePath: candidate.path, failureReason: failure)
                    if failure == nil {
                        repairedCount += 1
                        self.markRecordingAsRepaired(path: candidate.path)
                        self.setRecordingRepairState(.repaired, for: candidate.path)
                    } else {
                        failedCount += 1
                    }
                }

                await FileLogger.shared.log(
                    "[manager] automatic startup repair complete: repaired=\(repairedCount), failed=\(failedCount)",
                    level: failedCount > 0 ? "WARN" : "INFO"
                )
            }
        }
        
        loadAppConfig()
        restoreStreamSessionDiagnosticMode()
        HTTPClient.setOfflineMode(appConfig.offlineMode)
        HTTPClient.setAutomaticOfflineHandler { [weak self] failureRounds in
            Task { @MainActor [weak self] in
                guard let self, !self.appConfig.offlineMode else { return }
                self.networkNotice = "Network automatically paused after \(failureRounds) consecutive CDN backoff rounds. Go Online to retry."
                await self.setOfflineMode(true)
            }
        }
        loadRepairIndex()
        loadAuditCache()

        // Update with actual config values
        Task {
            await requestCoordinator.updateMaxConcurrent(appConfig.maxConcurrentRequests)
            let recordingSlots = computeRecordingRequestSlots(for: appConfig.maxConcurrentRecordings)
            await recordingRequestCoordinator.updateMaxConcurrent(recordingSlots)
            await recordingCoordinator.updateMaxConcurrent(appConfig.maxConcurrentRecordings)
            await recordingCoordinator.setRecordingEnabled(appConfig.recordingEnabled)
            await Channel.updateMaxConcurrentFinalizations(appConfig.maxConcurrentFinalizations)
        }
        
        loadConfig()
        if !appConfig.offlineMode {
            startPausedStatusChecks()
            startRedirectChecks()
            startOfflineThumbnailBackfill()
            startScheduledFollowedImport()
        }

        startRecordingLedgerMaintenance()
        startBackgroundWorkerWatchdog()
        startRetentionSweep(performImmediately: false)
        startSleepModeMonitor()
        startAuthenticationValidation()
        ensureRecordingRepairMaintenanceRunning()
        startRepairForFlaggedRecordings()
        // Bio backfill is manual via on-demand refresh controls in Add Channel and Settings
        // startBioBackfill()

        if appConfig.webServerEnabled {
            startWebServer()
        }

        Task {
            await FileLogger.shared.log("[manager] initialized")
        }
    }

    deinit {
        HTTPClient.setAutomaticOfflineHandler(nil)
        pausedStatusCheckTask?.cancel()
        redirectCheckTask?.cancel()
        recordingLedgerMaintenanceTask?.cancel()
        scheduledFollowedImportTask?.cancel()
        retentionSweepTask?.cancel()
        authenticationValidationTask?.cancel()
        mp4RepairTask?.cancel()
        recordingRepairRunTask?.cancel()
        backgroundWorkerWatchdogTask?.cancel()
        webServer?.stop()
    }

    func setAutoSleepQueueHold(_ enabled: Bool) async {
        await recordingCoordinator.setManualQueueHold(enabled)
        await FileLogger.shared.log("[manager] auto-sleep queue hold: \(enabled ? "enabled" : "disabled")")
    }

    func cancelPendingWorkForTermination() async {
        await FileLogger.shared.log(
            "[manager] shutdown deadline reached; cancelling pending finalizations",
            level: "WARN"
        )
        await Channel.cancelPendingFinalizationsForTermination()
        await MediaTLSProxy.shared.stop()
        await saveConfig()
        await waitForAppConfigSave()
    }

    func shutdownForTermination() async {
        if isShuttingDown { return }
        isShuttingDown = true

        await FileLogger.shared.log("[manager] graceful shutdown started")

        pausedStatusCheckTask?.cancel()
        pausedStatusCheckTask = nil
        offlineThumbnailBackfillTask?.cancel()
        offlineThumbnailBackfillTask = nil
        recordingLedgerMaintenanceTask?.cancel()
        recordingLedgerMaintenanceTask = nil
        scheduledFollowedImportTask?.cancel()
        scheduledFollowedImportTask = nil
        retentionSweepTask?.cancel()
        retentionSweepTask = nil
        authenticationValidationTask?.cancel()
        authenticationValidationTask = nil
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        backgroundWorkerWatchdogTask?.cancel()
        backgroundWorkerWatchdogTask = nil
        mp4RepairTask?.cancel()
        mp4RepairTask = nil
        recordingRepairRunTask?.cancel()
        recordingRepairRunTask = nil
        await MediaTLSProxy.shared.stop()

        stopWebServer()

        let channelsToStop = Array(channels.values)
        await withTaskGroup(of: Void.self) { group in
            for channel in channelsToStop {
                group.addTask {
                    await channel.shutdownForTermination()
                }
            }
            await group.waitForAll()
        }

        await FileLogger.shared.log("[manager] waiting for mp4 finalization jobs")
        var lastShutdownBlockReason = ""
        var lastShutdownBlockLogAt = Date.distantPast

        while true {
            let status = await Channel.terminationProgressStatus()
            if status.blockingCount == 0 {
                break
            }

            let now = Date()
            let shouldLogReason = status.reason != lastShutdownBlockReason
                || now.timeIntervalSince(lastShutdownBlockLogAt) >= 10
            if shouldLogReason {
                await FileLogger.shared.log("[manager] quit blocked: \(status.reason)", level: "WARN")
                lastShutdownBlockReason = status.reason
                lastShutdownBlockLogAt = now
            }

            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        await saveConfig()
        await waitForAppConfigSave()
        await FileLogger.shared.log("[manager] graceful shutdown complete")
    }
    
    private func loadAppConfig() {
        if let data = try? Data(contentsOf: appConfigURL),
           let config = try? JSONDecoder().decode(AppConfig.self, from: data) {
            appConfig = config
            Task {
                await FileLogger.shared.log("[manager] loaded app config")
                await FileLogger.shared.pruneOldLogs(keepingDays: config.logRetentionDays)
            }
        } else {
            Task {
                await FileLogger.shared.log("[manager] using default app config (no saved config found)")
                await FileLogger.shared.pruneOldLogs(keepingDays: AppConfig().logRetentionDays)
            }
        }
    }

    private func loadRepairIndex() {
        guard let data = try? Data(contentsOf: repairIndexURL),
              let decoded = try? JSONDecoder().decode([String: RepairedRecordingIndexEntry].self, from: data) else {
            repairedRecordingIndex = [:]
            return
        }
        repairedRecordingIndex = decoded
    }

    private func saveRepairIndex() {
        let snapshot = repairedRecordingIndex
        let destination = repairIndexURL
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: destination, options: .atomic)
            }
        }
    }

    private func loadAuditCache() {
        guard let data = try? Data(contentsOf: auditCacheURL),
              let decoded = try? JSONDecoder().decode([String: RecordingAuditCacheEntry].self, from: data) else {
            auditCache = [:]
            return
        }
        auditCache = decoded
    }

    private func saveAuditCache() {
        let snapshot = auditCache
        let destination = auditCacheURL
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: destination, options: .atomic)
            }
        }
    }

    func shouldStartRecordingRepairMaintenance(for rootPath: String, forceRescan: Bool) -> Bool {
        if forceRescan {
            return true
        }

        if mp4RepairTask != nil {
            return false
        }

        if recordingRepairRootPath != rootPath {
            return true
        }

        if recordingRepairStates.isEmpty {
            return true
        }

        return recordingRepairStates.values.contains { state in
            switch state {
            case .pendingScan, .scanning, .queued, .remuxing:
                return true
            default:
                return false
            }
        }
    }

    /// Returns a cached decision if the file's size and modification date match the stored fingerprint.
    private func cachedAuditDecision(for candidate: MP4RepairCandidate) -> RecordingRepairAuditDecision? {
        guard let entry = auditCache[candidate.path] else { return nil }
        guard entry.sizeBytes == candidate.sizeBytes,
                            abs(candidate.modifiedAt.timeIntervalSince1970 - entry.modifiedAtUnix) < 2.0 else {
            return nil
        }
        switch entry.decision {
        case .good: return .good
        case .optionalRemux: return .optionalRemux
        case .needsRemux: return .needsRemux
        }
    }

    /// Stores an audit decision for a candidate so future scans can skip re-auditing.
    private func storeAuditDecision(_ decision: RecordingRepairAuditDecision, for candidate: MP4RepairCandidate) {
        let cacheDecision: RecordingAuditCacheDecision
        switch decision {
        case .good: cacheDecision = .good
        case .optionalRemux: cacheDecision = .optionalRemux
        case .needsRemux: cacheDecision = .needsRemux
        }
        auditCache[candidate.path] = RecordingAuditCacheEntry(
            sizeBytes: candidate.sizeBytes,
            modifiedAtUnix: candidate.modifiedAt.timeIntervalSince1970,
            decision: cacheDecision
        )

        // Persist incrementally so long-running scans survive relaunches.
        saveAuditCache()
    }

    func ensureRecordingRepairMaintenanceRunning(forceRescan: Bool = false) {
        let rootPath = appConfig.getOutputPath()

        guard shouldStartRecordingRepairMaintenance(for: rootPath, forceRescan: forceRescan) else {
            return
        }

        mp4RepairTask?.cancel()
        recordingRepairRootPath = rootPath
        recordingRepairCurrentPath = nil
        recordingRepairStopAfterCurrentItem = false
        
        // Preserve .failed states so files that already failed repair don't get re-queued
        let preservedFailedStates = recordingRepairStates.filter { _, state in
            if case .failed = state { return true }
            return false
        }
        
        recordingRepairStates.removeAll(keepingCapacity: false)
        recordingRepairSummary = .empty
        isRecordingRepairScanActive = true
        recordingRepairScanDetail = nil

        mp4RepairTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }

            let candidates = await Self.findAllMP4RepairCandidates(rootPath: rootPath)
            await self.prepareRecordingRepairState(candidates: candidates, preservedFailedStates: preservedFailedStates)

            guard !Task.isCancelled else {
                await self.finishRecordingRepairMaintenance()
                return
            }

            if candidates.isEmpty {
                await FileLogger.shared.log("[manager] no mp4 recordings found for repair maintenance")
                await self.finishRecordingRepairMaintenance()
                return
            }

            await FileLogger.shared.log("[manager] starting recording repair maintenance for \(candidates.count) mp4 file(s)")

            var remaining = candidates.count
            for candidate in candidates {
                let shouldStop = await self.shouldStopRecordingRepairAfterCurrentItem()
                if Task.isCancelled || shouldStop {
                    break
                }

                let canonicalPath = Self.canonicalRecordingPath(candidate.path)
                let existingState = await self.recordingRepairStateRaw(for: canonicalPath)
                if existingState != .pendingScan {
                    remaining -= 1
                    continue
                }

                await self.setRecordingRepairScanDetail(canonicalPath)

                var didAuditOnDisk = false

                if await self.isAlreadyRepaired(path: canonicalPath) {
                    await self.setRecordingRepairState(.good, for: canonicalPath)
                    remaining -= 1
                    continue
                }

                // Use persistent audit cache to avoid re-probing unchanged files.
                if let cached = await self.cachedAuditDecision(for: candidate) {
                    switch cached {
                    case .good:
                        await self.setRecordingRepairState(.good, for: canonicalPath)
                    case .optionalRemux, .needsRemux:
                        await self.setRecordingRepairState(.needsRemux, for: canonicalPath)
                    }
                    remaining -= 1
                    continue
                }

                await self.setRecordingRepairState(.scanning, for: canonicalPath)
                let auditDecision = await Self.auditRecordingRepairCandidate(path: canonicalPath)
                await self.storeAuditDecision(auditDecision, for: candidate)
                didAuditOnDisk = true

                switch auditDecision {
                case .good:
                    await self.setRecordingRepairState(.good, for: canonicalPath)
                case .optionalRemux:
                    // Mirror audit-remux-candidates.sh semantics: fragmented head alone
                    // is optional, so surface it as a candidate but do not auto-remux.
                    await self.setRecordingRepairState(.needsRemux, for: canonicalPath)
                case .needsRemux:
                    await self.setRecordingRepairState(.needsRemux, for: canonicalPath)
                }

                remaining -= 1
                if didAuditOnDisk && remaining > 0 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }

            await self.finishRecordingRepairMaintenance()
            await self.saveAuditCache()
        }
    }

    nonisolated static func canonicalRecordingPath(_ path: String) -> String {
        let expandedPath = (path as NSString).expandingTildeInPath
        let standardizedURL = URL(fileURLWithPath: expandedPath).standardizedFileURL
        let resolvedURL = standardizedURL.resolvingSymlinksInPath()
        return resolvedURL.path
    }

    func hasExplicitRecordingRepairState(for path: String) -> Bool {
        let canonicalPath = Self.canonicalRecordingPath(path)
        if recordingRepairStates[canonicalPath] != nil { return true }
        // Also check the real filesystem path for case-insensitive volume mismatches.
        let resolvedPath = URL(fileURLWithPath: canonicalPath).resolvingSymlinksInPath().path
        return resolvedPath != canonicalPath && recordingRepairStates[resolvedPath] != nil
    }

    func startRepairForFlaggedRecordings() {
        guard !isShuttingDown, recordingRepairRunTask == nil else { return }

        // Failed repairs are not retried automatically: a deterministic failure
        // (e.g. "moov atom not found" on a tiny fragment) would otherwise re-run
        // on every pass forever. Users can retry explicitly via retryFailedRepair.
        let flaggedPaths = recordingRepairStates
            .filter { _, state in
                if case .needsRemux = state { return true }
                return false
            }
            .map(\.key)
            .filter { !LiveRecordingRegistry.shared.contains($0) }

        guard !flaggedPaths.isEmpty else { return }

        let sortedPaths = flaggedPaths.sorted { lhs, rhs in
            let lhsDate = (try? URL(fileURLWithPath: lhs).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            let rhsDate = (try? URL(fileURLWithPath: rhs).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            if lhsDate == rhsDate {
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
            return lhsDate > rhsDate
        }

        recordingRepairStopAfterCurrentItem = false
        isRepairingFlaggedRecordings = true

        recordingRepairRunTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }

            for path in sortedPaths {
                let shouldStop = await self.shouldStopRecordingRepairAfterCurrentItem()
                if Task.isCancelled || shouldStop {
                    break
                }

                let currentState = await self.recordingRepairStateRaw(for: path)
                guard currentState == .needsRemux else {
                    continue
                }

                await self.setRecordingRepairState(.queued, for: path)
                _ = await self.performRecordingRepair(path: path)
            }

            await self.finishRecordingRepairRun()
        }
    }

    func repairRecordings(paths: [String]) async -> [String: String] {
        var failures: [String: String] = [:]
        var repairedPaths = Set<String>()

        for path in paths {
            let canonicalPath = Self.canonicalRecordingPath(path)
            guard repairedPaths.insert(canonicalPath).inserted else { continue }
            guard FileManager.default.fileExists(atPath: canonicalPath) else {
                failures[path] = "The recording file is missing."
                continue
            }
            guard Self.isClearlyAbandonedRecording(path: canonicalPath) else {
                failures[path] = "The recording is active, finalizing, or was modified recently."
                continue
            }
            if let failure = await performRecordingRepair(path: canonicalPath) {
                failures[path] = failure
            }
        }

        return failures
    }

    /// Shared repair path for Repair Flagged and per-recording Repair.
    /// Returns the failure reason, or nil when the recording was repaired.
    func performRecordingRepair(path: String) async -> String? {
        let canonicalPath = Self.canonicalRecordingPath(path)
        let channelName = URL(fileURLWithPath: canonicalPath)
            .deletingLastPathComponent()
            .lastPathComponent

        setRecordingRepairCurrentPath(path)
        setRecordingRepairState(.remuxing, for: path)
        let repairFailure = await Channel.repairExistingMP4(path: canonicalPath, channel: channelName)
        setRecordingRepairCurrentPath(nil)

        if let repairFailure {
            setRecordingRepairState(.failed(repairFailure), for: path)
            await recordingLedger.markAutoRepairOutcome(
                filePath: path,
                failureReason: repairFailure
            )
            return repairFailure
        }
        markRecordingAsRepaired(path: path)
        // Persist success so the ledger no longer reports "completed_invalid" on restart.
        await recordingLedger.markAutoRepairOutcome(filePath: path, failureReason: nil)
        setRecordingRepairState(.repaired, for: path)
        return nil
    }

    private func applyRepairOutcome(path: String, failureReason: String?) {
        if let failureReason {
            setRecordingRepairState(.failed(failureReason), for: path)
        } else {
            markRecordingAsRepaired(path: path)
            setRecordingRepairState(.repaired, for: path)
        }
    }

    /// Allows manual retry of a failed repair by resetting its state back to .needsRemux.
    /// This is useful if a repair failed but the user believes it might succeed on retry
    /// (e.g., after system resources became available).
    func retryFailedRepair(path: String) {
        guard Self.isClearlyAbandonedRecording(path: path) else {
            Task { await FileLogger.shared.log("[manager] repair skipped: \(URL(fileURLWithPath: path).lastPathComponent) may still be recording", level: "WARN") }
            return
        }
        let currentState = recordingRepairStateRaw(for: path)
        if case .failed = currentState {
            setRecordingRepairState(.needsRemux, for: path)
        }
        let recordingLedger = self.recordingLedger
        Task { [weak self] in
            await recordingLedger.requeueInvalidForRepair(filePath: path)
            await FileLogger.shared.log("[manager] manually retrying failed repair for \(URL(fileURLWithPath: path).lastPathComponent)")
            self?.startRepairForFlaggedRecordings()
        }
    }

    private static func findAllMP4RepairCandidates(rootPath: String) async -> [MP4RepairCandidate] {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let normalizedRoot = (rootPath as NSString).expandingTildeInPath
            let rootURL = URL(fileURLWithPath: normalizedRoot, isDirectory: true)

            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return []
            }

            let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                return []
            }

            var candidates: [MP4RepairCandidate] = []

            while let fileURL = enumerator.nextObject() as? URL {
                if let values = try? fileURL.resourceValues(forKeys: resourceKeys),
                   values.isDirectory == true,
                   fileURL.lastPathComponent.lowercased().hasPrefix("remux-test") {
                    enumerator.skipDescendants()
                    continue
                }

                if RecordingFileClassifier.isTemporaryFileName(fileURL.lastPathComponent) {
                    continue
                }

                guard fileURL.pathExtension.lowercased() == "mp4" else { continue }

                guard let values = try? fileURL.resourceValues(forKeys: resourceKeys),
                      values.isRegularFile == true else {
                    continue
                }

                let modifiedAt = values.contentModificationDate ?? Date.distantPast

                let sizeBytes = Int64(values.fileSize ?? 0)
                guard sizeBytes > 0 else { continue }

                let canonicalPath = Self.canonicalRecordingPath(fileURL.path)
                let channelName = fileURL.deletingLastPathComponent().lastPathComponent
                candidates.append(MP4RepairCandidate(path: canonicalPath, channelName: channelName, modifiedAt: modifiedAt, sizeBytes: sizeBytes))
            }

            candidates.sort { lhs, rhs in
                if lhs.modifiedAt == rhs.modifiedAt {
                    return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
                }
                return lhs.modifiedAt > rhs.modifiedAt
            }
            return candidates
        }.value
    }

    private static func auditRecordingRepairCandidate(path: String) async -> RecordingRepairAuditDecision {
        await Task.detached(priority: .utility) {
            let fileURL = URL(fileURLWithPath: path)
            let fm = FileManager.default
            guard fm.fileExists(atPath: fileURL.path) else {
                return .good
            }

            let fileSize = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard fileSize > 0 else {
                return .good
            }

            do {
                let metrics = try collectRecordingAuditMetrics(fileURL: fileURL, fileSize: fileSize)

                // Duration checks are skipped entirely when ffprobe is unavailable
                // (nil means we couldn't run ffprobe, not that the file is broken).
                let durationMetadataMismatch: Bool
                switch (metrics.formatDuration, metrics.videoDuration) {
                case let (fd?, vd?):
                    durationMetadataMismatch =
                        (fd <= 0.1 && metrics.fileSize > 100 * 1024 * 1024)
                        || (vd <= 0.1 && metrics.fileSize > 100 * 1024 * 1024)
                        || (fd > 0 && vd > 0 && abs(fd - vd) > 15)
                case let (fd?, nil):
                    durationMetadataMismatch = fd <= 0.1 && metrics.fileSize > 100 * 1024 * 1024
                case let (nil, vd?):
                    durationMetadataMismatch = vd <= 0.1 && metrics.fileSize > 100 * 1024 * 1024
                case (nil, nil):
                    // ffprobe not available; skip duration checks
                    durationMetadataMismatch = false
                }

                let shortForSize: Bool
                if let fd = metrics.formatDuration {
                    shortForSize = fd > 0 && fd < 180 && metrics.fileSize > 800 * 1024 * 1024
                } else {
                    shortForSize = false
                }

                if metrics.malformedBoxes || durationMetadataMismatch || shortForSize {
                    return .needsRemux
                }

                if metrics.moofInHead {
                    return .optionalRemux
                }

                return .good
            } catch {
                // Propagate only genuine I/O failures as good (unknown), not needsRemux.
                // A catch here means collectRecordingAuditMetrics itself threw, which
                // currently does not happen; leave as good to avoid false positives.
                return .good
            }
        }.value
    }

    /// Resolves the ffprobe binary from well-known install locations.
    /// GUI apps do not inherit the shell PATH, so /usr/bin/env cannot find Homebrew tools.
    private nonisolated static func resolveFFProbePath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffprobe",   // Apple Silicon Homebrew
            "/usr/local/bin/ffprobe",       // Intel Homebrew / MacPorts
            "/usr/bin/ffprobe",             // system install
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private nonisolated static func collectRecordingAuditMetrics(fileURL: URL, fileSize: Int64) throws -> RecordingAuditMetrics {
        // Resolve ffprobe once; if unavailable, duration fields remain nil and
        // duration-based checks are skipped to avoid false positives.
        let ffprobePath = resolveFFProbePath()

        let formatDuration: Double? = ffprobePath.flatMap { path in
            runFFProbeDuration(ffprobePath: path, arguments: ["-show_entries", "format=duration"], fileURL: fileURL)
        }
        let videoDuration: Double? = ffprobePath.flatMap { path in
            runFFProbeDuration(ffprobePath: path, arguments: ["-select_streams", "v:0", "-show_entries", "stream=duration"], fileURL: fileURL)
        }

        let headFlags = parseHeadBoxFlags(fileURL: fileURL, fileSize: fileSize, maxBytes: 12 * 1024 * 1024)
        let malformedBoxes = hasMalformedTopLevelBoxes(fileURL: fileURL, fileSize: fileSize)

        return RecordingAuditMetrics(
            formatDuration: formatDuration,
            videoDuration: videoDuration,
            fileSize: fileSize,
            moovInHead: headFlags.moovInHead,
            moofInHead: headFlags.moofInHead,
            malformedBoxes: malformedBoxes
        )
    }

    private nonisolated static func runFFProbeDuration(ffprobePath: String, arguments: [String], fileURL: URL) -> Double? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffprobePath)
        process.arguments = ["-v", "error"]
            + arguments
            + ["-of", "default=nokey=1:noprint_wrappers=1", fileURL.path]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            let raw = String(decoding: data, as: UTF8.self)
                .split(whereSeparator: \ .isNewline)
                .first
                .map(String.init)
            guard let raw else { return nil }
            return Double(raw)
        } catch {
            return nil
        }
    }

    private nonisolated static func parseHeadBoxFlags(fileURL: URL, fileSize: Int64, maxBytes: Int) -> HeadBoxFlags {
        let readLimit = min(UInt64(maxBytes), UInt64(max(fileSize, 0)))
        guard readLimit >= 8 else {
            return HeadBoxFlags(moovInHead: false, moofInHead: false)
        }

        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }

            var offset: UInt64 = 0
            var moov = false
            var moof = false

            while offset + 8 <= readLimit {
                try handle.seek(toOffset: offset)
                guard let header = try handle.read(upToCount: 8), header.count == 8 else { break }

                let size32 = Int(header.prefix(4).reduce(0) { ($0 << 8) | Int($1) })
                let type = String(decoding: header.suffix(4), as: UTF8.self)
                var boxSize = UInt64(size32)
                var headerSize: UInt64 = 8

                if size32 == 0 {
                    boxSize = UInt64(fileSize) - offset
                } else if size32 == 1 {
                    guard let ext = try handle.read(upToCount: 8), ext.count == 8 else { break }
                    boxSize = UInt64(ext.reduce(0) { ($0 << 8) | UInt64($1) })
                    headerSize = 16
                }

                if boxSize < headerSize {
                    break
                }

                if type == "moov" { moov = true }
                if type == "moof" { moof = true }
                if moov && moof { break }

                if offset + boxSize > readLimit {
                    break
                }
                offset += boxSize
            }

            return HeadBoxFlags(moovInHead: moov, moofInHead: moof)
        } catch {
            return HeadBoxFlags(moovInHead: false, moofInHead: false)
        }
    }

    private nonisolated static func hasMalformedTopLevelBoxes(fileURL: URL, fileSize: Int64) -> Bool {
        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }

            var offset: UInt64 = 0
            while offset + 8 <= UInt64(fileSize) {
                try handle.seek(toOffset: offset)
                guard let header = try handle.read(upToCount: 8), header.count == 8 else {
                    return true
                }

                let size32 = Int(header.prefix(4).reduce(0) { ($0 << 8) | Int($1) })
                var boxSize = UInt64(size32)
                var headerSize: UInt64 = 8

                if size32 == 0 {
                    boxSize = UInt64(fileSize) - offset
                } else if size32 == 1 {
                    guard let extended = try handle.read(upToCount: 8), extended.count == 8 else {
                        return true
                    }
                    boxSize = UInt64(extended.reduce(0) { ($0 << 8) | UInt64($1) })
                    headerSize = 16
                }

                if boxSize < headerSize || offset + boxSize > UInt64(fileSize) {
                    return true
                }

                offset += boxSize
            }

            return false
        } catch {
            return true
        }
    }

    private func prepareRecordingRepairState(candidates: [MP4RepairCandidate], preservedFailedStates: [String: RecordingRepairState] = [:]) async {
        let ledgerStatuses = await recordingLedger.fetchStatusByPath(paths: candidates.map(\ .path))

        var nextStates: [String: RecordingRepairState] = [:]
        nextStates.reserveCapacity(candidates.count)
        for candidate in candidates {
            let canonicalPath = Self.canonicalRecordingPath(candidate.path)
            // Preserve .failed states so files that already failed repair don't get re-queued
            if let failedState = preservedFailedStates[canonicalPath] {
                nextStates[canonicalPath] = failedState
            } else if let stateFromLedger = recordingRepairState(forLedgerStatus: ledgerStatuses[canonicalPath]) {
                nextStates[canonicalPath] = stateFromLedger
            } else if isAlreadyRepaired(candidate: candidate) {
                nextStates[canonicalPath] = .good
            } else if let cachedDecision = cachedAuditDecision(for: candidate) {
                switch cachedDecision {
                case .good:
                    nextStates[canonicalPath] = .good
                case .optionalRemux, .needsRemux:
                    nextStates[canonicalPath] = .needsRemux
                }
            } else {
                nextStates[canonicalPath] = .pendingScan
            }
        }
        recordingRepairStates = nextStates
        updateRecordingRepairSummary()
    }

    private func isAlreadyRepaired(candidate: MP4RepairCandidate) -> Bool {
        guard let entry = repairedRecordingIndex[candidate.path] else {
            return false
        }
        return entry.sizeBytes == candidate.sizeBytes
            && abs(candidate.modifiedAt.timeIntervalSince1970 - entry.modifiedAtUnix) < 2.0
    }

    private func setRecordingRepairState(_ state: RecordingRepairState, for path: String) {
        let canonicalPath = Self.canonicalRecordingPath(path)
        if state != .repaired,
           let current = recordingRepairStates[canonicalPath],
           case .repaired = current {
            return
        }
        recordingRepairStates[canonicalPath] = state
        updateRecordingRepairSummary()
    }

    private func setRecordingRepairCurrentPath(_ path: String?) {
        recordingRepairCurrentPath = path
    }

    private func setRecordingRepairScanDetail(_ path: String?) {
        recordingRepairScanDetail = path.map { ($0 as NSString).lastPathComponent }
    }

    private func recordingRepairState(forLedgerStatus status: String?) -> RecordingRepairState? {
        guard let status else { return nil }

        switch status {
        case "completed":
            return .repaired
        case "completed_with_remux_warning":
            return .needsRemux
        case "completed_invalid":
            return .failed("Invalid finalized output")
        default:
            return nil
        }
    }

    private func recordingRepairStateRaw(for path: String) -> RecordingRepairState {
        let canonicalPath = Self.canonicalRecordingPath(path)
        return recordingRepairStates[canonicalPath] ?? .pendingScan
    }

    private func isAlreadyRepaired(path: String) -> Bool {
        let canonicalPath = Self.canonicalRecordingPath(path)
        guard let entry = repairedRecordingIndex[canonicalPath] else {
            return false
        }

        let fileURL = URL(fileURLWithPath: canonicalPath)
        guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let fileSize = values.fileSize,
              let modifiedAt = values.contentModificationDate else {
            return false
        }

        let modifiedAtUnix = modifiedAt.timeIntervalSince1970
        return Int64(fileSize) == entry.sizeBytes && abs(modifiedAtUnix - entry.modifiedAtUnix) < 2.0
    }

    private func markRecordingAsRepaired(path: String) {
        let canonicalPath = Self.canonicalRecordingPath(path)
        let fileURL = URL(fileURLWithPath: canonicalPath)
        guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let fileSize = values.fileSize,
              let modifiedAt = values.contentModificationDate else {
            return
        }

        repairedRecordingIndex[canonicalPath] = RepairedRecordingIndexEntry(
            sizeBytes: Int64(fileSize),
            modifiedAtUnix: modifiedAt.timeIntervalSince1970
        )
        saveRepairIndex()
    }

    private func shouldStopRecordingRepairAfterCurrentItem() -> Bool {
        recordingRepairStopAfterCurrentItem
    }

    private func finishRecordingRepairMaintenance() {
        mp4RepairTask = nil
        isRecordingRepairScanActive = false
        recordingRepairScanDetail = nil
        if !isRepairingFlaggedRecordings, !isShuttingDown {
            startRepairForFlaggedRecordings()
        }
        updateRecordingRepairSummary()
    }

    private func finishRecordingRepairRun() {
        recordingRepairCurrentPath = nil
        recordingRepairRunTask = nil
        isRepairingFlaggedRecordings = false
        updateRecordingRepairSummary()
        startRepairForFlaggedRecordings()
    }

    private func updateRecordingRepairSummary() {
        var pendingScan = 0
        var scanning = 0
        var good = 0
        var needsRemux = 0
        var queued = 0
        var remuxing = 0
        var repaired = 0
        var failed = 0

        for state in recordingRepairStates.values {
            switch state {
            case .pendingScan:
                pendingScan += 1
            case .scanning:
                scanning += 1
            case .good:
                good += 1
            case .needsRemux:
                needsRemux += 1
            case .queued:
                queued += 1
            case .remuxing:
                remuxing += 1
            case .repaired:
                repaired += 1
            case .failed:
                failed += 1
            case .unsupported:
                break
            }
        }

        recordingRepairSummary = RecordingRepairSummary(
            pendingScan: pendingScan,
            scanning: scanning,
            good: good,
            needsRemux: needsRemux,
            queued: queued,
            remuxing: remuxing,
            repaired: repaired,
            failed: failed
        )
    }

    func recordingRepairState(for path: String, fileExtension: String, recordingStatus: String? = nil) -> RecordingRepairState {
        if fileExtension.lowercased() != "mp4" {
            return .unsupported
        }

        let canonicalPath = Self.canonicalRecordingPath(path)
        let normalizedStatus = recordingStatus?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowercasedPath = canonicalPath.lowercased()
        let pathLooksInProgress = lowercasedPath.contains(".cbdvr_work_")
            || lowercasedPath.contains("cbdvr_inprogress_")
            || lowercasedPath.contains("_finalizing_")
            || lowercasedPath.contains("_audiosync_")

        // In-progress recordings are not repair candidates. Normalize the status and
        // also guard against transient temp-file naming before the ledger state is updated.
        if normalizedStatus == "active" || normalizedStatus == "finalizing" || pathLooksInProgress {
            return .unsupported
        }

        if isAlreadyRepaired(path: canonicalPath) {
            return .repaired
        }

        if let state = recordingRepairStates[canonicalPath] {
            return state
        }

        // Fall back to the real filesystem path in case the ledger stored a
        // different case variant on a case-insensitive volume.
        let resolvedPath = URL(fileURLWithPath: canonicalPath).resolvingSymlinksInPath().path
        if resolvedPath != canonicalPath, let state = recordingRepairStates[resolvedPath] {
            return state
        }

        if let stateFromLedger = recordingRepairState(forLedgerStatus: recordingStatus) {
            return stateFromLedger
        }

        return .pendingScan
    }

    func terminationBlockCount() async -> Int {
        let status = await Channel.terminationProgressStatus()
        return status.blockingCount
    }

    func terminationProgressStatus() async -> TerminationProgressStatus {
        let status = await Channel.terminationProgressStatus()
        if status.blockingCount == 0 {
            return TerminationProgressStatus(blockingCount: 0, reason: "")
        }
        return status
    }
    
    func setStreamSessionDiagnosticMode(_ mode: StreamSessionDiagnosticMode) {
        guard mode != streamSessionDiagnosticMode else { return }
        StreamSessionDiagnostics.shared.setMode(mode)
        streamSessionDiagnosticMode = mode
        appConfig.streamSessionDiagnosticMode = mode
        saveAppConfig()
        Task {
            await FileLogger.shared.log("[stream-diagnostic] mode=\(mode.rawValue) player_auto_retry=\(mode == .off)")
        }
    }

    private func restoreStreamSessionDiagnosticMode() {
        let mode = appConfig.streamSessionDiagnosticMode
        StreamSessionDiagnostics.shared.setMode(mode)
        streamSessionDiagnosticMode = mode
        if mode != .off {
            Task {
                await FileLogger.shared.log("[stream-diagnostic] mode=\(mode.rawValue) player_auto_retry=false")
            }
        }
    }

    func waitForAppConfigSave() async {
        await withCheckedContinuation { continuation in
            appConfigSaveQueue.async { continuation.resume() }
        }
    }

    func saveAppConfig() {
        HTTPClient.setOfflineMode(appConfig.offlineMode)
        let appConfigSnapshot = appConfig
        let appConfigURL = self.appConfigURL

        // Perform disk I/O on a background queue to avoid blocking the web server
        appConfigSaveQueue.async {
            do {
                let data = try JSONEncoder().encode(appConfigSnapshot)
                try data.write(to: appConfigURL, options: .atomic)
                Task {
                    await FileLogger.shared.log("[manager] saved app config")
                }
            } catch {
                Task {
                    await FileLogger.shared.log("[manager] failed to save app config: \(error.localizedDescription)", level: "WARN")
                }
            }
        }
        
        Task {
            await requestCoordinator.updateMaxConcurrent(appConfig.maxConcurrentRequests)
            let recordingSlots = self.computeRecordingRequestSlots(for: appConfig.maxConcurrentRecordings)
            await self.recordingRequestCoordinator.updateMaxConcurrent(recordingSlots)
            await self.recordingCoordinator.updateMaxConcurrent(appConfig.maxConcurrentRecordings)
            await self.recordingCoordinator.setRecordingEnabled(appConfig.recordingEnabled)
            // Apply sleep mode policy once after config updates (removed duplicate call)
            await self.applySleepModePolicy()
            await Channel.updateMaxConcurrentFinalizations(appConfig.maxConcurrentFinalizations)

            let recordingsCap = appConfig.maxConcurrentRecordings == 0 ? "unlimited" : String(appConfig.maxConcurrentRecordings)
            await FileLogger.shared.log("[manager] updated max concurrent recordings to \(recordingsCap)")
            await FileLogger.shared.log("[manager] updated max concurrent finalizations to \(appConfig.maxConcurrentFinalizations)")
            await FileLogger.shared.log("[manager] recording \(appConfig.recordingEnabled ? "enabled" : "disabled")")
            
            for (_, channel) in channels {
                await channel.updateAppConfig(appConfig)
            }
            await FileLogger.shared.log("[manager] updated max concurrent requests to \(appConfig.maxConcurrentRequests), segment download slots to \(recordingSlots)")
            await FileLogger.shared.log("[manager] updated break detection settings: static=\(appConfig.breakStaticThresholdMinutes)m no_person=\(appConfig.breakNoPersonNoMotionThresholdMinutes)m analysis=\(appConfig.breakAnalysisIntervalSeconds)s")
        }

        if appConfig.webServerEnabled {
            startWebServer()
        } else {
            stopWebServer()
        }
    }

    func setOfflineMode(_ enabled: Bool) async {
        guard appConfig.offlineMode != enabled else { return }
        if enabled {
            appConfig.offlineMode = true
            HTTPClient.setOfflineMode(true)
            for channel in channels.values {
                await channel.updateAppConfig(appConfig)
            }
            pausedStatusCheckTask?.cancel()
            pausedStatusCheckTask = nil
            redirectCheckTask?.cancel()
            redirectCheckTask = nil
            offlineThumbnailBackfillTask?.cancel()
            offlineThumbnailBackfillTask = nil
            scheduledFollowedImportTask?.cancel()
            scheduledFollowedImportTask = nil

            for channel in channels.values {
                await channel.enterOfflineMode()
            }
            await FileLogger.shared.log("[manager] Offline Mode enabled; all network activity stopped")
        } else {
            appConfig.offlineMode = false
            HTTPClient.setOfflineMode(false)
            let validation = appConfig.isAuthenticated()
                ? await validateSavedSessionIfNeeded()
                : SessionValidation.notConfigured
            if validation == .invalid {
                networkNotice = "Saved account session is expired. Continuing anonymously; sign in to restore account features."
            }
            networkNotice = validation == .unavailable
                ? "Session validation is temporarily unavailable. Network monitoring continues with the saved session."
                : (appConfig.isAuthenticated() ? nil : "Anonymous Online Mode is active; account-only features are unavailable.")

            for channel in channels.values {
                await channel.updateAppConfig(appConfig)
            }

            startRedirectChecks()
            startOfflineThumbnailBackfill()
            startScheduledFollowedImport()
            startAuthenticationValidation()
            for (index, channel) in channels.values.enumerated() {
                let info = await channel.getInfo()
                if info.isAutoRecordEnabled {
                    await channel.resume()
                }
                if info.isAutoRecordEnabled && index + 1 < channels.count {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            startPausedStatusChecks()
            await FileLogger.shared.log("[manager] Offline Mode disabled; network monitoring resumed")
        }

        saveAppConfig()
    }

    private func startAuthenticationValidation() {
        authenticationValidationTask?.cancel()
        guard appConfig.authMode == .inAppWebView,
              appConfig.hasValidInAppSession(),
              !appConfig.offlineMode else {
            return
        }

        authenticationValidationTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                switch await self.validateSavedSessionIfNeeded() {
                case .valid, .unavailable:
                    break
                case .invalid:
                    self.networkNotice = "Chaturbate session expired. Continuing anonymously; sign in to restore account features."
                    return
                case .notConfigured:
                    return
                }

                try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
                guard !self.appConfig.offlineMode else { return }
            }
        }
    }

    private func validateSavedSessionIfNeeded() async -> SessionValidation {
        guard appConfig.isAuthenticated() else { return .notConfigured }
        guard !appConfig.offlineMode else { return .unavailable }

        let client = ChaturbateClient(config: appConfig)
        do {
            let isValid = try await client.authenticatedSessionIsValid()
            guard !isValid else { return .valid }
            await FileLogger.shared.log(
                "[manager] saved in-app session is invalid; clearing stale cookies",
                level: "WARN"
            )
            if appConfig.authMode == .inAppWebView {
                await signOutInAppSession()
            }
            return .invalid
        } catch ChaturbateError.offlineMode, is CancellationError {
            return .unavailable
        } catch {
            await FileLogger.shared.log(
                "[manager] session validation unavailable; preserving saved session: \(error.localizedDescription)",
                level: "WARN"
            )
            return .unavailable
        }
    }

    func setInAppSession(cookies: [String: String], userAgent: String, username: String?) {
        appConfig.authMode = .inAppWebView
        appConfig.inAppCookies = cookies
        appConfig.inAppUserAgent = userAgent
        appConfig.loggedInUsername = username ?? ""
        appConfig.hasCompletedOnboarding = true
        networkNotice = nil
        saveAppConfig()
        startAuthenticationValidation()
        startScheduledFollowedImport()
    }

    func completeOnboardingWithoutLogin() {
        appConfig.hasCompletedOnboarding = true
        saveAppConfig()
    }

    func signOutInAppSession() async {
        appConfig.inAppCookies = [:]
        appConfig.inAppUserAgent = ""
        appConfig.loggedInUsername = ""
        appConfig.authMode = .inAppWebView
        authenticationValidationTask?.cancel()
        authenticationValidationTask = nil
        scheduledFollowedImportTask?.cancel()
        scheduledFollowedImportTask = nil
        networkNotice = "Signed out. Anonymous public streaming remains available."
        await withCheckedContinuation { continuation in
            clearChaturbateCookies {
                continuation.resume()
            }
        }
        saveAppConfig()
    }
    
    private func makeChannel(config: ChannelConfig) -> Channel {
        Channel(
            config: config,
            appConfig: appConfig,
            requestCoordinator: requestCoordinator,
            recordingRequestCoordinator: recordingRequestCoordinator,
            recordingCoordinator: recordingCoordinator,
            manualRecordingSlotManager: manualRecordingSlotManager,
            recordingLedger: recordingLedger,
            onRecordingFinalized: { [weak self] path in
                Task { await self?.recordingDidFinalize(path: path) }
            },
            onBreakScreenTemplateChanged: { [weak self] in
                Task { await self?.breakScreenTemplateDidChange() }
            }
        )
    }

    private func breakScreenTemplateDidChange() async {
        await saveConfig()
    }

    private func recordingDidFinalize(path: String) {
        let canonicalPath = Self.canonicalRecordingPath(path)
        guard (canonicalPath as NSString).pathExtension.lowercased() == "mp4" else { return }
        guard recordingRepairStates[canonicalPath] == nil else { return }
        recordingRepairStates[canonicalPath] = .pendingScan
        updateRecordingRepairSummary()
        ensureRecordingRepairMaintenanceRunning()
    }

    func createChannel(config: ChannelConfig) async throws -> String {
        let sanitizedUsername = sanitizeUsername(config.username)
        guard !sanitizedUsername.isEmpty else {
            throw ChaturbateError.networkError("Username cannot be empty")
        }

        await FileLogger.shared.log("[manager] create channel requested", channel: sanitizedUsername)

        let deletedOwner = deletedChannelConfigOwning(name: sanitizedUsername)
        if let owner = await canonicalUsername(for: sanitizedUsername) {
            let isRestoringDeletedChannel = deletedOwner?.key.caseInsensitiveCompare(owner) == .orderedSame
                && owner.caseInsensitiveCompare(sanitizedUsername) == .orderedSame
                && !channels.keys.contains { $0.caseInsensitiveCompare(sanitizedUsername) == .orderedSame }
            guard isRestoringDeletedChannel else {
                await FileLogger.shared.log("[manager] create channel rejected: already exists", channel: sanitizedUsername, level: "WARN")
                if owner.lowercased() == sanitizedUsername.lowercased() {
                    throw ChaturbateError.networkError("Channel \(owner) already exists")
                }
                throw ChaturbateError.networkError("\(sanitizedUsername) is an alias of \(owner)")
            }
        }

        let normalizedConfig = ChannelConfig(
            isAutoRecordEnabled: config.isAutoRecordEnabled,
            username: sanitizedUsername,
            outputDirectory: config.outputDirectory,
            framerate: config.framerate,
            resolution: config.resolution,
            pattern: config.pattern,
            maxDuration: config.maxDuration,
            maxFilesize: config.maxFilesize,
            maxSessionDuration: config.maxSessionDuration,
            maxSessionFilesize: config.maxSessionFilesize,
            createdAt: deletedOwner?.config.createdAt ?? config.createdAt,
            lastOnlineAt: config.lastOnlineAt ?? deletedOwner?.config.lastOnlineAt,
            recordingHistory: deletedOwner.map { $0.config.recordingHistory } ?? config.recordingHistory,
            isInvalid: config.isInvalid,
            invalidReason: config.invalidReason,
            bioMetadata: config.bioMetadata ?? deletedOwner?.config.bioMetadata,
            aliases: deletedOwner.map { $0.config.aliases + config.aliases } ?? config.aliases,
            breakScreenTemplate: config.breakScreenTemplate ?? deletedOwner?.config.breakScreenTemplate,
            isFavorite: config.isFavorite || deletedOwner?.config.isFavorite == true
        )

        // Validate channel existence (404 means it was deleted/never existed).
        let validator = ChaturbateClient(config: appConfig)
        do {
            try await validator.validateChannel(username: sanitizedUsername)
        } catch ChaturbateError.invalidChannel {
            await FileLogger.shared.log("[manager] create channel rejected: invalid/404", channel: sanitizedUsername, level: "WARN")
            throw ChaturbateError.invalidChannel
        } catch {
            // Do not block create on temporary/network/offline/private errors.
            await FileLogger.shared.log("[manager] channel validation non-fatal error: \(error.localizedDescription)", channel: sanitizedUsername, level: "WARN")
        }
        
        let channel = makeChannel(config: normalizedConfig)
        channels[sanitizedUsername] = channel
        if let deletedOwner {
            deletedChannelConfigs.removeValue(forKey: deletedOwner.key)
        }
        
        // Save immediately
        await saveConfig()
        
        if normalizedConfig.isAutoRecordEnabled {
            await channel.resume()
        }

        await FileLogger.shared.log("[manager] channel created", channel: sanitizedUsername)
        
        // Fetch bio metadata asynchronously (non-blocking)
        let username = sanitizedUsername
        Task {
            await self.refreshBioMetadata(username: username)
        }

        return sanitizedUsername
    }
    
    func pauseChannel(username: String) async {
        guard let channel = channels[username] else { return }
        await channel.pause()

        // Prioritize freshly paused channels so paused-live/offline state
        // resolves quickly and list placement stays accurate.
        Task {
            await channel.refreshPausedOnlineStatus(bypassRateLimit: true)
        }

        await saveConfig()
        await FileLogger.shared.log("[manager] channel paused", channel: username)
    }
    
    func resumeChannel(username: String) async {
        guard let channel = channels[username] else { return }
        await channel.resume()
        await saveConfig()
        await FileLogger.shared.log("[manager] channel resumed", channel: username)
    }
    
    func requestManualRecording(username: String) async {
        guard let channel = channels[username] else { return }
        await channel.requestManualRecording()
        await FileLogger.shared.log("[manager] manual recording requested", channel: username)
    }
    
    func toggleAutoRecord(username: String) async {
        guard let channel = channels[username] else { return }
        await channel.toggleAutoRecord()
        await saveConfig()
        await FileLogger.shared.log("[manager] auto-record toggled", channel: username)
    }

    func toggleChannelFavorite(username: String) async {
        guard let channel = channels[username] else { return }
        var config = await channel.config
        config.isFavorite.toggle()
        await channel.updateConfig(config)
        await saveConfig()
        await FileLogger.shared.log(
            "[manager] channel retention favorite \(config.isFavorite ? "enabled" : "disabled")",
            channel: username
        )
    }

    func retentionProtectedChannelNames() async -> [String] {
        var names = deletedChannelConfigs.values
            .filter(\.isFavorite)
            .map(\.username)
        for (username, channel) in channels {
            if await channel.config.isFavorite {
                names.append(username)
            }
        }
        return names
    }
    
    func refreshChannelStatus(username: String) async {
        guard let channel = channels[username] else { return }
        await channel.refreshChannelStatus()
    }
    
    func stopRecordingThisSession(username: String) async {
        guard let channel = channels[username] else { return }
        await channel.stopRecordingThisSession()
        await FileLogger.shared.log("[manager] stop recording this session", channel: username)
    }

    func captureBreakScreenFromImage(username: String, frame: CGImage) async -> Bool {
        guard let channel = channels[username] else { return false }
        guard await channel.captureBreakScreenTemplate(from: frame) else { return false }
        guard await saveConfig() else { return false }
        await FileLogger.shared.log("[manager] saved break-screen template", channel: username)
        return true
    }

    func captureBreakScreenFromRecording(
        username: String,
        path: String,
        at time: CMTime
    ) async -> Bool {
        guard let channel = channels[username],
              FileManager.default.fileExists(atPath: path) else {
            return false
        }

        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 540)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
        guard let frame = try? await generator.image(at: time).image,
              await channel.captureBreakScreenTemplate(from: frame) else {
            return false
        }

        await saveConfig()
        await FileLogger.shared.log("[manager] saved break-screen template from recording", channel: username)
        return true
    }

    func approveBreakScreenTemplate(username: String, signature: [UInt8], capturedAt: Date = Date()) async -> Bool {
        guard signature.count == 48 * 27, let channel = channels[username] else { return false }
        await channel.setBreakScreenTemplate(
            signature: signature,
            source: .manual,
            capturedAt: capturedAt
        )
        guard await saveConfig() else { return false }
        await FileLogger.shared.log("[manager] imported approved break-screen template", channel: username)
        return true
    }
    
    func remuxRecordingWithAudioSyncCorrection(username: String, fileURL: URL) async throws {
        guard channels[username] != nil else {
            throw ChaturbateError.networkError("Channel \(username) not found")
        }
        guard !LiveRecordingRegistry.shared.contains(fileURL.path) else {
            throw ChaturbateError.networkError("\(fileURL.lastPathComponent) is still being recorded; stop the recording before repairing it")
        }
        if let failure = await performRecordingRepair(path: fileURL.path) {
            throw ChaturbateError.fileError(failure)
        }
        await FileLogger.shared.log("[manager] repair completed", channel: username)
    }
    
    func updateChannel(username: String, newConfig: ChannelConfig) async throws -> String {
        guard let channel = channels[username] else {
            await FileLogger.shared.log("[manager] update channel failed: not found", channel: username, level: "WARN")
            throw ChaturbateError.networkError("Channel \(username) not found")
        }

        let targetUsername = sanitizeUsername(newConfig.username)
        guard !targetUsername.isEmpty else {
            throw ChaturbateError.networkError("Username cannot be empty")
        }

        let shouldRename = targetUsername != username
        let currentAliases = await channel.config.aliases

        if shouldRename {
            if let owner = await canonicalUsername(for: targetUsername), owner != username {
                if owner.lowercased() == targetUsername.lowercased() {
                    throw ChaturbateError.networkError("Channel \(owner) already exists")
                }
                throw ChaturbateError.networkError("\(targetUsername) is an alias of \(owner). Use Merge instead")
            }

            let info = await channel.getInfo()
            if info.isOnline && info.isAutoRecordEnabled {
                throw ChaturbateError.networkError("Cannot rename while recording. Pause the channel first")
            }

            let validator = ChaturbateClient(config: appConfig)
            do {
                try await validator.validateChannel(username: targetUsername)
            } catch ChaturbateError.invalidChannel {
                throw ChaturbateError.invalidChannel
            } catch {
                // Do not block rename on temporary network/offline/private errors.
            }
        }

        let updatedConfig = ChannelConfig(
            isAutoRecordEnabled: newConfig.isAutoRecordEnabled,
            username: targetUsername,
            outputDirectory: newConfig.outputDirectory,
            framerate: newConfig.framerate,
            resolution: newConfig.resolution,
            pattern: newConfig.pattern,
            maxDuration: newConfig.maxDuration,
            maxFilesize: newConfig.maxFilesize,
            maxSessionDuration: newConfig.maxSessionDuration,
            maxSessionFilesize: newConfig.maxSessionFilesize,
            createdAt: newConfig.createdAt,
            lastOnlineAt: newConfig.lastOnlineAt,
            recordingHistory: newConfig.recordingHistory,
            isInvalid: newConfig.isInvalid,
            invalidReason: newConfig.invalidReason,
            bioMetadata: newConfig.bioMetadata,
            aliases: newConfig.aliases + currentAliases + (shouldRename ? [username] : []),
            breakScreenTemplate: newConfig.breakScreenTemplate,
            isFavorite: newConfig.isFavorite
        )
        
        await channel.updateConfig(updatedConfig)

        if shouldRename {
            await channel.renameUsername(to: targetUsername)
            channels.removeValue(forKey: username)
            channels[targetUsername] = channel
            await recordingLedger.renameChannel(oldUsername: username, newUsername: targetUsername)
            await FileLogger.shared.log("[manager] channel renamed from \(username) to \(targetUsername)", channel: targetUsername)
        }

        await saveConfig()
        await FileLogger.shared.log("[manager] channel config updated", channel: targetUsername)
        return targetUsername
    }

    private func sanitizeUsername(_ username: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        return username
            .components(separatedBy: allowed.inverted)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the channel that owns `name`, either as its username or as one of its aliases (case-insensitive).
    func canonicalUsername(for name: String) async -> String? {
        let lower = name.lowercased()
        if let direct = channels.keys.first(where: { $0.lowercased() == lower }) {
            return direct
        }
        for (key, channel) in channels {
            let config = await channel.config
            if config.aliases.contains(where: { $0.lowercased() == lower }) {
                return key
            }
        }
        if let direct = deletedChannelConfigOwning(name: name) {
            return direct.key
        }
        return nil
    }

    private func deletedChannelConfigOwning(name: String) -> (key: String, config: ChannelConfig)? {
        let lower = name.lowercased()
        return deletedChannelConfigs.first { key, config in
            key.lowercased() == lower
                || config.aliases.contains(where: { $0.lowercased() == lower })
        }.map { (key: $0.key, config: $0.value) }
    }

    /// Merges `source` into `target`. Ledger rows and recording history move to `target`; files stay on disk.
    func mergeChannel(source: String, into target: String) async throws {
        guard source != target, let sourceChannel = channels[source], let targetChannel = channels[target] else {
            throw ChaturbateError.networkError("Cannot merge: channel not found")
        }

        let sourceInfo = await sourceChannel.getInfo()
        if sourceInfo.isActivelyRecording {
            throw ChaturbateError.networkError("Cannot merge while \(source) is recording. Pause it first")
        }

        let sourceConfig = await sourceChannel.config
        await FileLogger.shared.log("[manager] merging \(source) into \(target)", channel: target)

        await sourceChannel.stopForDeletion()
        channels.removeValue(forKey: source)
        mergeSuggestions.removeValue(forKey: source)
        await recordingLedger.renameChannel(oldUsername: source, newUsername: target)

        let targetConfig = await targetChannel.config
        await targetChannel.absorbMergedChannel(
            aliases: targetConfig.aliases + [source] + sourceConfig.aliases,
            recordingHistory: sourceConfig.recordingHistory
        )

        await saveConfig()
        await FileLogger.shared.log("[manager] merged \(source) into \(target)", channel: target)
    }
    
    func setManualBreakOverride(username: String, enabled: Bool) async {
        guard let channel = channels[username] else { return }
        await channel.setManualBreakOverrideEnabled(enabled)
        await FileLogger.shared.log(
            enabled ? "[manager] manual break override enabled for \(username)" : "[manager] manual break override cleared for \(username)",
            channel: username
        )
    }

    func getChannelConfig(username: String) async -> ChannelConfig? {
        guard let channel = channels[username] else { return nil }
        return await channel.config
    }
    
    func deleteChannel(username: String) async {
        guard let channel = channels[username] else { return }
        var config = await channel.config
        await channel.stopForDeletion()
        config.isAutoRecordEnabled = false
        config.deletedAt = Int64(Date().timeIntervalSince1970)
        deletedChannelConfigs[config.username] = config
        channels.removeValue(forKey: username)
        await saveConfig()
        await FileLogger.shared.log("[manager] channel archived; recordings retained", channel: username)
    }

    func hasActiveChannel(username: String) -> Bool {
        channels.keys.contains { $0.caseInsensitiveCompare(username) == .orderedSame }
    }
    
    func getChannelInfo(username: String) async -> ChannelInfo? {
        guard let channel = channels[username] else { return nil }
        return await channel.getInfo()
    }

    func getRecordingLibraryEntries(includeMissing: Bool = true) async -> [RecordingLedgerEntry] {
        await recordingLedger.fetchLibraryEntries(includeMissing: includeMissing)
    }

    func getLatestRecordingTimestampsByChannel() async -> [String: Int64] {
        await recordingLedger.fetchLatestRecordingTimestampsByChannel()
    }

    func rescanRecordingLibraryFromDisk() async {
        let outputRoot = appConfig.getOutputPath()

        let candidates = await Self.discoverCandidateChannelImportFolders(in: outputRoot)
        if !candidates.isEmpty {
            let importResult = await importChannelsFromFolders(parentDirectory: outputRoot)
            if importResult.imported > 0 {
                await FileLogger.shared.log("[manager] automatically imported \(importResult.imported) channel(s) discovered during recording scan", level: "INFO")
            }
        }

        let channelConfigs = await getAllChannelConfigs()
        let repairedPaths = Set(repairedRecordingIndex.keys)

        // Fast backfill from known channel directories (< 5 seconds typically)
        let backfill = await recordingLedger.backfillExistingRecordings(
            channelConfigs: channelConfigs,
            defaultOutputRoot: outputRoot,
            repairedPaths: repairedPaths
        )

        if backfill.inserted > 0 || backfill.missingAdded > 0 {
            await FileLogger.shared.log(
                "[manager] recording library backfill: inserted=\(backfill.inserted), existing=\(backfill.skippedExisting), missingAdded=\(backfill.missingAdded)"
            )
        }
        
        // Defer expensive filesystem reconciliation to background maintenance task
        // to avoid blocking the UI on large libraries (reconciliation can take 30+ seconds)
        scheduleBackgroundFilesystemReconciliation()
    }
    
    private func scheduleBackgroundFilesystemReconciliation() {
        // Ensure background maintenance is running, which will handle reconciliation
        ensureRecordingRepairMaintenanceRunning()
    }

    func getRecordingDetail(path: String) async -> RecordingLedgerDetail? {
        let normalizedPath = (path as NSString).expandingTildeInPath
        return await recordingLedger.fetchRecordingDetail(filePath: normalizedPath)
    }

    func trimRecording(path: String, startSeconds: Double, endSeconds: Double, saveAsNewFile: Bool = false) async throws -> String {
        try await runTrackedEdit(kind: .trim, path: path) {
            try await self.performTrimRecording(path: path, startSeconds: startSeconds, endSeconds: endSeconds, saveAsNewFile: saveAsNewFile)
        }
    }

    func splitRecording(path: String, cutPoints: [Double]) async throws -> [String] {
        let normalizedPath = (path as NSString).expandingTildeInPath
        let taskID = "split:\(UUID().uuidString)"
        let center = MaintenanceTaskCenter.shared
        center.track(
            id: taskID,
            fileName: URL(fileURLWithPath: normalizedPath).lastPathComponent,
            channel: URL(fileURLWithPath: normalizedPath).deletingLastPathComponent().lastPathComponent,
            kind: .split
        )
        center.markStarted(path: taskID, attempt: 1)
        center.setStage(path: taskID, "Running ffmpeg")

        do {
            let outputPaths = try await performSplitRecording(path: normalizedPath, cutPoints: cutPoints)
            if let firstPath = outputPaths.first {
                center.setRecordingPath(path: taskID, recordingPath: firstPath)
            }
            center.finish(path: taskID, outcome: .succeeded)
            return outputPaths
        } catch {
            center.finish(path: taskID, outcome: .failed(error.localizedDescription))
            throw error
        }
    }

    nonisolated static func normalizedSplitPoints(_ cutPoints: [Double], durationSeconds: Double) throws -> [Double] {
        guard durationSeconds > 0, !cutPoints.isEmpty else {
            throw RecordingEditError.invalidSplitPoints
        }
        let points = cutPoints
            .filter(\.isFinite)
            .sorted()
        guard points.count == cutPoints.count else {
            throw RecordingEditError.invalidSplitPoints
        }

        var normalized: [Double] = []
        for point in points {
            guard point > 0, point < durationSeconds else {
                throw RecordingEditError.invalidSplitPoints
            }
            if let previous = normalized.last {
                guard point - previous >= 0.01 else {
                    throw RecordingEditError.invalidSplitPoints
                }
            }
            normalized.append(point)
        }
        return normalized
    }

    private func performSplitRecording(path: String, cutPoints: [Double]) async throws -> [String] {
        guard !cutPoints.isEmpty else {
            throw RecordingEditError.invalidSplitPoints
        }
        guard let detail = await recordingLedger.fetchRecordingDetail(filePath: path) else {
            throw RecordingEditError.recordingMissing
        }
        guard !detail.isActive, !detail.isFinalizing else {
            throw RecordingEditError.recordingStillActive
        }
        guard detail.fileExists, FileManager.default.fileExists(atPath: path) else {
            throw RecordingEditError.recordingMissing
        }

        let duration = detail.mediaDurationSeconds ?? detail.durationSeconds
        let points = try Self.normalizedSplitPoints(cutPoints, durationSeconds: duration)
        let boundaries = [0.0] + points + [duration]
        let sourceURL = URL(fileURLWithPath: path)
        var createdFiles: [String] = []
        var createdResults: [(result: TrimResult, start: Double, end: Double)] = []

        do {
            for index in 0..<(boundaries.count - 1) {
                let start = boundaries[index]
                let end = boundaries[index + 1]
                let destinationURL = Self.makeSplitOutputURL(
                    for: sourceURL,
                    part: index + 1,
                    partCount: boundaries.count - 1
                )
                let result = try await Self.performTrim(
                    inputPath: path,
                    startSeconds: start,
                    endSeconds: end,
                    replaceOriginal: false,
                    destinationURL: destinationURL
                )
                createdFiles.append(result.outputPath)
                createdResults.append((result, start, end))
            }
        } catch {
            for createdPath in createdFiles {
                try? FileManager.default.removeItem(atPath: createdPath)
            }
            throw error
        }

        for created in createdResults {
            await recordingLedger.registerManualTrimmedCopy(
                sourceFilePath: path,
                newFilePath: created.result.outputPath,
                channelUsername: detail.channelUsername,
                durationSeconds: created.result.durationSeconds,
                fileSizeBytes: created.result.fileSizeBytes,
                trimStartSeconds: created.start,
                trimEndSeconds: created.end
            )
        }
        await recordingLedger.groupManualSplitCopies(filePaths: createdFiles)
        await FileLogger.shared.log(
            "[manager] split recording \(sourceURL.lastPathComponent) at \(points.map { String(format: "%.2f", $0) }.joined(separator: ", "))s into \(createdFiles.count) files"
        )
        return createdFiles
    }

    /// Records a trim, split, or combine on the Tasks view for its whole run, including ledger updates.
    private func runTrackedEdit(kind: MaintenanceTaskCenter.Kind, path: String, operation: () async throws -> String) async throws -> String {
        let normalizedPath = (path as NSString).expandingTildeInPath
        let taskID = "\(kind.rawValue):\(UUID().uuidString)"
        let center = MaintenanceTaskCenter.shared
        center.track(
            id: taskID,
            fileName: URL(fileURLWithPath: normalizedPath).lastPathComponent,
            channel: URL(fileURLWithPath: normalizedPath).deletingLastPathComponent().lastPathComponent,
            kind: kind
        )
        center.markStarted(path: taskID, attempt: 1)
        center.setStage(path: taskID, "Running ffmpeg")
        do {
            let result = try await operation()
            center.setRecordingPath(path: taskID, recordingPath: result)
            center.finish(path: taskID, outcome: .succeeded)
            return result
        } catch {
            center.finish(path: taskID, outcome: .failed(error.localizedDescription))
            throw error
        }
    }

    private func performTrimRecording(path: String, startSeconds: Double, endSeconds: Double, saveAsNewFile: Bool) async throws -> String {
        let normalizedPath = (path as NSString).expandingTildeInPath
        guard startSeconds >= 0, endSeconds > startSeconds else {
            throw RecordingEditError.invalidTrimRange
        }

        guard let detail = await recordingLedger.fetchRecordingDetail(filePath: normalizedPath) else {
            throw RecordingEditError.recordingMissing
        }

        guard !detail.isActive, !detail.isFinalizing else {
            throw RecordingEditError.recordingStillActive
        }

        guard detail.fileExists, FileManager.default.fileExists(atPath: normalizedPath) else {
            throw RecordingEditError.recordingMissing
        }

        let sourceDuration = detail.mediaDurationSeconds ?? detail.durationSeconds
        if sourceDuration > 0, endSeconds > sourceDuration + 1.0 {
            throw RecordingEditError.invalidTrimRange
        }

        let trimResult = try await Self.performTrim(
            inputPath: normalizedPath,
            startSeconds: startSeconds,
            endSeconds: endSeconds,
            replaceOriginal: !saveAsNewFile
        )

        if saveAsNewFile {
            await recordingLedger.registerManualTrimmedCopy(
                sourceFilePath: normalizedPath,
                newFilePath: trimResult.outputPath,
                channelUsername: detail.channelUsername,
                durationSeconds: trimResult.durationSeconds,
                fileSizeBytes: trimResult.fileSizeBytes,
                trimStartSeconds: startSeconds,
                trimEndSeconds: endSeconds
            )
        } else {
            await recordingLedger.markRecordingTrimmed(
                filePath: normalizedPath,
                durationSeconds: trimResult.durationSeconds,
                fileSizeBytes: trimResult.fileSizeBytes,
                trimStartSeconds: startSeconds,
                trimEndSeconds: endSeconds
            )
        }

        await FileLogger.shared.log(
            "[manager] trimmed recording \(URL(fileURLWithPath: normalizedPath).lastPathComponent) to \(String(format: "%.2f", startSeconds))s-\(String(format: "%.2f", endSeconds))s\(saveAsNewFile ? " (saved as new file)" : "")"
        )

        return trimResult.outputPath
    }

    func combineRecordings(
        paths: [String],
        outputPath: String? = nil,
        keepOriginals: Bool = true,
        moveOriginalsToTrash: Bool = false,
        progress: ((Double, String) -> Void)? = nil
    ) async throws -> String {
        let center = MaintenanceTaskCenter.shared
        let taskID = "combine:\(UUID().uuidString)"
        let normalizedPaths = paths.map { ($0 as NSString).expandingTildeInPath }.filter { !$0.isEmpty }
        let fileName = outputPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).lastPathComponent }
            ?? "\(normalizedPaths.count) recordings"
        let channel = normalizedPaths.first.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } ?? ""
        center.track(id: taskID, fileName: fileName, channel: channel, kind: .combine)
        center.markStarted(path: taskID, attempt: 1)
        do {
            let result = try await performCombineRecordings(
                paths: paths,
                outputPath: outputPath,
                keepOriginals: keepOriginals,
                moveOriginalsToTrash: moveOriginalsToTrash,
                progress: { fraction, message in
                    progress?(fraction, message)
                    center.setStage(path: taskID, message)
                    center.setProgress(path: taskID, fraction: fraction)
                }
            )
            center.setRecordingPath(path: taskID, recordingPath: result)
            center.finish(path: taskID, outcome: .succeeded)
            return result
        } catch {
            center.finish(path: taskID, outcome: .failed(error.localizedDescription))
            throw error
        }
    }

    private func performCombineRecordings(
        paths: [String],
        outputPath: String? = nil,
        keepOriginals: Bool = true,
        moveOriginalsToTrash: Bool = false,
        progress: ((Double, String) -> Void)? = nil
    ) async throws -> String {
        let normalizedPaths = paths.map { ($0 as NSString).expandingTildeInPath }.filter { !$0.isEmpty }
        guard normalizedPaths.count >= 2 else {
            throw RecordingEditError.invalidSelection
        }

        let orderedPaths = await orderCombinePathsForDate(normalizedPaths)
        guard orderedPaths.count >= 2 else {
            throw RecordingEditError.invalidSelection
        }

        guard orderedPaths.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) else {
            throw RecordingEditError.recordingMissing
        }

        let details = try await withThrowingTaskGroup(of: (String, RecordingLedgerDetail?).self, returning: [String: RecordingLedgerDetail].self) { group in
            for path in orderedPaths {
                group.addTask {
                    let detail = await self.recordingLedger.fetchRecordingDetail(filePath: path)
                    return (path, detail)
                }
            }

            var result: [String: RecordingLedgerDetail] = [:]
            for try await (path, detail) in group {
                guard let detail else {
                    throw RecordingEditError.recordingMissing
                }
                guard !detail.isActive, !detail.isFinalizing else {
                    throw RecordingEditError.recordingStillActive
                }
                result[path] = detail
            }
            return result
        }

        guard details.count == orderedPaths.count else {
            throw RecordingEditError.recordingMissing
        }

        let targetChannel = details[orderedPaths[0]]?.channelUsername ?? "unknown"
        let baseDir = URL(fileURLWithPath: orderedPaths[0]).deletingLastPathComponent()
        let outputURL = outputPath.flatMap { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? Self.makeDerivedOutputURL(for: URL(fileURLWithPath: orderedPaths[0]), suffix: "combined")
        let listPath = baseDir.appendingPathComponent("concat_\(UUID().uuidString).txt")

        progress?(0.15, "Preparing \(orderedPaths.count) recordings for merge")

        let listContents = orderedPaths.map { path in
            "file '\(path.replacingOccurrences(of: "'", with: "'\\''"))'"
        }.joined(separator: "\n")

        do {
            try listContents.write(to: listPath, atomically: true, encoding: .utf8)
        } catch {
            throw RecordingEditError.outputMissing
        }

        guard let ffmpegPath = Self.resolveFFMPEGPath() else {
            throw RecordingEditError.ffmpegUnavailable
        }

        let args = [
            "-nostdin",
            "-hide_banner",
            "-loglevel", "error",
            "-y",
            "-f", "concat",
            "-safe", "0",
            "-i", listPath.path,
            "-c", "copy",
            outputURL.path
        ]

        progress?(0.35, "Merging recordings with ffmpeg")
        let processResult = await Self.runProcessAsync(executablePath: ffmpegPath, arguments: args)
        try? FileManager.default.removeItem(at: listPath)

        guard processResult.status == 0, FileManager.default.fileExists(atPath: outputURL.path) else {
            let detailsText = processResult.stderr.isEmpty ? processResult.stdout : processResult.stderr
            let trimmed = detailsText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw RecordingEditError.ffmpegFailed(trimmed.isEmpty ? "exit status \(processResult.status)" : trimmed)
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let outputDuration = try await Self.mediaDurationSeconds(fileURL: outputURL)
        let mergedEvents = orderedPaths.compactMap { path -> [RecordingEventEntry]? in
            guard let detail = details[path] else { return nil }
            return detail.events
        }.flatMap { $0 }

        let newestSourceDate = orderedPaths.compactMap { path in
            details[path]?.endedAt ?? details[path]?.fileLastModifiedAt ?? details[path]?.fileLastSeenAt
        }.max() ?? Date()
        let oldestSourceDate = orderedPaths.compactMap { path in
            details[path]?.startedAt ?? details[path]?.fileLastModifiedAt ?? details[path]?.fileLastSeenAt
        }.min() ?? Date()

        progress?(0.8, "Registering combined recording metadata")
        await recordingLedger.registerManualCombinedCopy(
            sourceFilePaths: orderedPaths,
            newFilePath: outputURL.path,
            channelUsername: targetChannel,
            durationSeconds: outputDuration,
            fileSizeBytes: fileSize,
            sourceChannels: Array(Set(details.values.map(\.channelUsername))),
            sourceEventEntries: mergedEvents,
            startedAt: oldestSourceDate,
            endedAt: newestSourceDate,
            createdAt: newestSourceDate
        )

        if moveOriginalsToTrash {
            progress?(0.9, "Moving original files to Trash")
            for path in orderedPaths {
                guard let detail = await recordingLedger.fetchRecordingDetail(filePath: path) else { continue }
                let fileURL = URL(fileURLWithPath: path)
                do {
                    var resultingURL: NSURL? = nil
                    try FileManager.default.trashItem(at: fileURL, resultingItemURL: &resultingURL)
                    await recordingLedger.markRecordingMovedToTrash(recordingID: detail.id, filePath: path)
                } catch {
                    await FileLogger.shared.log("[manager] failed to move original combined recording to trash: \(path) — \(error.localizedDescription)", level: "WARN")
                }
            }
        }

        progress?(1.0, "Combine complete")
        await FileLogger.shared.log("[manager] combined \(orderedPaths.count) recordings into \(outputURL.lastPathComponent) (duration \(String(format: "%.2f", outputDuration))s, movedOriginals: \(moveOriginalsToTrash ? "yes" : "no"))")
        return outputURL.path
    }

    private func orderCombinePathsForDate(_ paths: [String]) async -> [String] {
        let items = await withTaskGroup(of: (String, Date).self) { group -> [(String, Date)] in
            for path in paths {
                group.addTask {
                    let detail = await self.recordingLedger.fetchRecordingDetail(filePath: path)
                    let ledgerDate = detail?.startedAt ?? detail?.endedAt ?? detail?.fileLastSeenAt ?? detail?.fileLastModifiedAt
                    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                    let fallback = (attributes?[.modificationDate] as? Date) ?? Date.distantPast
                    return (path, ledgerDate ?? fallback)
                }
            }

            var results: [(String, Date)] = []
            for await item in group {
                results.append(item)
            }
            return results
        }

        return items.sorted { $0.1 < $1.1 }.map { $0.0 }
    }

    func updateRecordingMediaDuration(path: String, mediaDurationSeconds: Double?) async {
        let normalizedPath = (path as NSString).expandingTildeInPath
        await recordingLedger.updateMediaDuration(filePath: normalizedPath, mediaDurationSeconds: mediaDurationSeconds)
    }

    func optimizeRecordings(
        paths: [String],
        options: RecordingOptimizationOptions
    ) async {
        for path in paths {
            _ = await optimizeRecording(path: path, options: options)
        }
    }

    func optimizeRecording(
        path: String,
        options: RecordingOptimizationOptions
    ) async -> Bool {
        let normalizedPath = (path as NSString).expandingTildeInPath
        let taskID = "optimize:\(UUID().uuidString)"
        let center = MaintenanceTaskCenter.shared
        let retry: @Sendable () -> Void = { [weak self] in
            Task { await self?.optimizeRecording(path: normalizedPath, options: options) }
        }
        let cancel: @Sendable () -> Void = {
            OptimizationProcessRegistry.shared.cancel(taskID)
        }

        center.track(
            id: taskID,
            fileName: URL(fileURLWithPath: normalizedPath).lastPathComponent,
            channel: URL(fileURLWithPath: normalizedPath).deletingLastPathComponent().lastPathComponent,
            kind: .optimize,
            recordingPath: normalizedPath,
            cancel: cancel,
            retry: retry
        )
        center.markStarted(path: taskID, attempt: 1)

        do {
            guard let detail = await recordingLedger.fetchRecordingDetail(filePath: normalizedPath) else {
                throw RecordingEditError.recordingMissing
            }
            guard !detail.isActive, !detail.isFinalizing else {
                throw RecordingEditError.recordingStillActive
            }
            guard detail.fileExists, FileManager.default.fileExists(atPath: normalizedPath) else {
                throw RecordingEditError.recordingMissing
            }
            guard let ffmpegPath = Self.resolveFFMPEGPath() else {
                throw RecordingEditError.ffmpegUnavailable
            }

            let sourceURL = URL(fileURLWithPath: normalizedPath)
            let outputURL = Self.makeOptimizationOutputURL(for: sourceURL)
            let duration = detail.mediaDurationSeconds ?? detail.durationSeconds
            let args = Self.optimizationArguments(
                inputPath: sourceURL.path,
                outputPath: outputURL.path,
                options: options
            )

            center.setStage(path: taskID, "Encoding \(options.codec.rawValue) at CRF \(options.crf)")
            let result = await Self.runOptimizationProcess(
                taskID: taskID,
                executablePath: ffmpegPath,
                arguments: args,
                durationSeconds: duration
            )
            guard result.status == 0 else {
                try? FileManager.default.removeItem(at: outputURL)
                let details = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw RecordingEditError.ffmpegFailed(
                    details.isEmpty ? "exit status \(result.status)" : details
                )
            }

            center.setStage(path: taskID, "Validating optimized recording")
            let outputAttributes = try FileManager.default.attributesOfItem(atPath: outputURL.path)
            let outputSize = (outputAttributes[.size] as? NSNumber)?.int64Value ?? 0
            let outputDuration = try await Self.mediaDurationSeconds(fileURL: outputURL)
            guard outputSize > 0,
                  duration <= 0 || outputDuration >= duration * 0.85 else {
                try? FileManager.default.removeItem(at: outputURL)
                throw RecordingEditError.outputMissing
            }
            guard outputSize < detail.fileSizeBytes else {
                try? FileManager.default.removeItem(at: outputURL)
                throw RecordingEditError.ffmpegFailed(
                    "optimized output was not smaller than the original"
                )
            }

            let finalOutputURL: URL
            if options.replaceOriginal {
                center.setStage(path: taskID, "Replacing original after verification")
                finalOutputURL = try await replaceRecordingWithOptimizedOutput(
                    recordingID: detail.id,
                    sourceURL: sourceURL,
                    optimizedURL: outputURL,
                    durationSeconds: outputDuration,
                    fileSizeBytes: outputSize
                )
                if let channel = channels[detail.channelUsername] {
                    await channel.replaceRecordingHistoryPath(
                        oldPath: normalizedPath,
                        newPath: finalOutputURL.path
                    )
                }
                await saveConfig()
            } else {
                center.setStage(path: taskID, "Registering optimized recording")
                await recordingLedger.registerManualTrimmedCopy(
                    sourceFilePath: normalizedPath,
                    newFilePath: outputURL.path,
                    channelUsername: detail.channelUsername,
                    durationSeconds: outputDuration,
                    fileSizeBytes: outputSize,
                    trimStartSeconds: 0,
                    trimEndSeconds: outputDuration,
                    derivedEventType: "manual_optimize_created_copy",
                    derivedEventMessage: "Optimized \(options.codec.rawValue) copy created at CRF \(options.crf)",
                    sourceEventType: "manual_optimize_created_sibling",
                    sourceEventMessage: "Created optimized sibling file: \(outputURL.lastPathComponent)"
                )
                finalOutputURL = outputURL
            }
            center.setRecordingPath(path: taskID, recordingPath: finalOutputURL.path)
            center.finish(path: taskID, outcome: .succeeded)
            await FileLogger.shared.log(
                "[manager] optimized \(sourceURL.lastPathComponent) with \(options.codec.rawValue) CRF \(options.crf): \(detail.fileSizeBytes) -> \(outputSize) bytes\(options.replaceOriginal ? " (original replaced)" : "")",
                channel: detail.channelUsername
            )
            return true
        } catch {
            if !center.isCancelled(path: taskID) {
                center.finish(path: taskID, outcome: .failed(error.localizedDescription))
            }
            await FileLogger.shared.log(
                "[manager] optimization failed for \(URL(fileURLWithPath: normalizedPath).lastPathComponent): \(error.localizedDescription)",
                level: "WARN"
            )
            return false
        }
    }

    nonisolated static func optimizationArguments(
        inputPath: String,
        outputPath: String,
        options: RecordingOptimizationOptions
    ) -> [String] {
        let encoder = options.codec == .h264 ? "libx264" : "libx265"
        return [
            "-nostdin", "-hide_banner", "-loglevel", "error",
            "-progress", "pipe:1", "-nostats", "-y",
            "-i", inputPath,
            "-map", "0:v:0", "-map", "0:a:0?",
            "-c:v", encoder, "-preset", "medium", "-crf", String(options.crf),
            "-c:a", "copy",
            "-movflags", "+faststart",
            outputPath,
        ]
    }

    nonisolated static func makeOptimizationOutputURL(for inputURL: URL) -> URL {
        makeDerivedOutputURL(for: inputURL, suffix: "optimized", fileExtension: "mp4")
    }

    nonisolated static func optimizationReplacementURL(for inputURL: URL) -> URL {
        inputURL
            .deletingPathExtension()
            .appendingPathExtension("mp4")
    }

    private func replaceRecordingWithOptimizedOutput(
        recordingID: Int64,
        sourceURL: URL,
        optimizedURL: URL,
        durationSeconds: Double,
        fileSizeBytes: Int64
    ) async throws -> URL {
        let destinationURL = Self.optimizationReplacementURL(for: sourceURL)
        if destinationURL.path != sourceURL.path,
           FileManager.default.fileExists(atPath: destinationURL.path) {
            throw RecordingEditError.ffmpegFailed(
                "replacement destination already exists: \(destinationURL.lastPathComponent)"
            )
        }

        let backupURL = sourceURL
            .deletingLastPathComponent()
            .appendingPathComponent(
                ".\(sourceURL.deletingPathExtension().lastPathComponent)_optimization_backup_\(UUID().uuidString).\(sourceURL.pathExtension)"
            )

        try FileManager.default.moveItem(at: sourceURL, to: backupURL)
        do {
            try FileManager.default.moveItem(at: optimizedURL, to: destinationURL)
        } catch {
            try? FileManager.default.moveItem(at: backupURL, to: sourceURL)
            throw error
        }

        let updated = await recordingLedger.replaceRecordingFile(
            recordingID: recordingID,
            oldFilePath: sourceURL.path,
            newFilePath: destinationURL.path,
            durationSeconds: durationSeconds,
            fileSizeBytes: fileSizeBytes
        )
        guard updated else {
            try? FileManager.default.moveItem(at: destinationURL, to: optimizedURL)
            try? FileManager.default.moveItem(at: backupURL, to: sourceURL)
            throw RecordingEditError.outputMissing
        }

        var trashedURL: NSURL?
        if (try? FileManager.default.trashItem(
            at: backupURL,
            resultingItemURL: &trashedURL
        )) == nil {
            await FileLogger.shared.log(
                "[manager] optimized replacement succeeded, but original backup could not be moved to Trash: \(backupURL.path)",
                level: "WARN"
            )
        }
        return destinationURL
    }

    private nonisolated static func runOptimizationProcess(
        taskID: String,
        executablePath: String,
        arguments: [String],
        durationSeconds: Double
    ) async -> ProcessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments
                let stdout = Pipe()
                let stderr = Pipe()
                process.standardOutput = stdout
                process.standardError = stderr
                let stdoutCollector = ProcessOutputCollector()
                let stderrCollector = ProcessOutputCollector()
                let progressStateLock = NSLock()
                var lastProgressChangeAt = Date()
                var lastOutputTimeMicroseconds: Double = -1
                var stalledWarningLogged = false
                var stalledTerminationStarted = false
                let progressWatchdog = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                progressWatchdog.schedule(deadline: .now() + 30, repeating: 30)
                progressWatchdog.setEventHandler {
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

                    if shouldWarn {
                        MaintenanceTaskCenter.post {
                            $0.appendLog(path: taskID, "No encoding progress reported for \(Int(idleSeconds))s")
                        }
                    }
                    if shouldTerminate {
                        MaintenanceTaskCenter.post {
                            $0.appendLog(path: taskID, "Stopping ffmpeg after 10 minutes without encoding progress")
                        }
                        process.terminate()
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                            guard process.isRunning else { return }
                            MaintenanceTaskCenter.post {
                                $0.appendLog(path: taskID, "ffmpeg did not exit; sending SIGKILL")
                            }
                            _ = Darwin.kill(process.processIdentifier, SIGKILL)
                        }
                    }
                }
                var lastFraction = -1.0

                stdout.fileHandleForReading.readabilityHandler = { handle in
                    for line in stdoutCollector.append(handle.availableData) {
                        guard let outputTime = FFmpegProgressParser.outputTimeMicroseconds(fromLine: line) else {
                            continue
                        }
                        progressStateLock.lock()
                        let didProgress = outputTime > lastOutputTimeMicroseconds
                        if didProgress {
                            lastOutputTimeMicroseconds = outputTime
                            lastProgressChangeAt = Date()
                            stalledWarningLogged = false
                        }
                        progressStateLock.unlock()
                        guard didProgress else { continue }
                        guard let fraction = FFmpegProgressParser.fraction(
                            fromLine: line,
                            durationSeconds: durationSeconds
                        ), abs(fraction - lastFraction) >= 0.005 else {
                            continue
                        }
                        lastFraction = fraction
                        MaintenanceTaskCenter.post {
                            $0.setProgress(path: taskID, fraction: fraction)
                        }
                    }
                }
                stderr.fileHandleForReading.readabilityHandler = { handle in
                    _ = stderrCollector.append(handle.availableData)
                }

                OptimizationProcessRegistry.shared.register(taskID, process: process)
                let result: ProcessResult
                do {
                    progressWatchdog.resume()
                    try process.run()
                    process.waitUntilExit()
                    stdout.fileHandleForReading.readabilityHandler = nil
                    stderr.fileHandleForReading.readabilityHandler = nil
                    _ = stdoutCollector.append(stdout.fileHandleForReading.readDataToEndOfFile())
                    _ = stderrCollector.append(stderr.fileHandleForReading.readDataToEndOfFile())
                    progressStateLock.lock()
                    let stoppedForStall = stalledTerminationStarted
                    progressStateLock.unlock()
                    result = ProcessResult(
                        status: stoppedForStall ? -1 : process.terminationStatus,
                        stdout: String(decoding: stdoutCollector.output, as: UTF8.self),
                        stderr: stoppedForStall
                            ? "ffmpeg stopped after 10 minutes without encoding progress"
                            : String(decoding: stderrCollector.output, as: UTF8.self)
                    )
                } catch {
                    result = ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription)
                }
                progressWatchdog.cancel()
                OptimizationProcessRegistry.shared.unregister(taskID)
                DispatchQueue.main.async {
                    continuation.resume(returning: result)
                }
            }
        }
    }

    private struct TrimResult {
        let outputPath: String
        let durationSeconds: Double
        let fileSizeBytes: Int64
    }

    private nonisolated static func resolveFFMPEGPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private nonisolated static func performTrim(
        inputPath: String,
        startSeconds: Double,
        endSeconds: Double,
        replaceOriginal: Bool,
        destinationURL explicitDestinationURL: URL? = nil
    ) async throws -> TrimResult {
        guard let ffmpegPath = resolveFFMPEGPath() else {
            throw RecordingEditError.ffmpegUnavailable
        }

        let inputURL = URL(fileURLWithPath: inputPath)
        let fileManager = FileManager.default
        let ext = inputURL.pathExtension
        let base = inputURL.deletingPathExtension().lastPathComponent
        let tempURL = inputURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(base)_trim_\(UUID().uuidString).\(ext)")
        let destinationURL = replaceOriginal ? inputURL : (explicitDestinationURL ?? makeTrimmedOutputURL(for: inputURL))
        let backupURL = inputURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(base)_trim_backup_\(UUID().uuidString).\(ext)")

        let formatSeconds: (Double) -> String = { value in
            String(format: "%.3f", value)
        }

        var args: [String] = [
            "-nostdin",
            "-hide_banner",
            "-loglevel", "error",
            "-y",
            "-ss", formatSeconds(startSeconds),
            "-to", formatSeconds(endSeconds),
            "-i", inputURL.path,
            "-map", "0",
            "-c", "copy",
        ]

        let lowerExt = ext.lowercased()
        if ["mp4", "mov", "m4v"].contains(lowerExt) {
            args += ["-movflags", "+faststart"]
        }
        args.append(tempURL.path)

        let processResult = await runProcessAsync(executablePath: ffmpegPath, arguments: args)
        guard processResult.status == 0 else {
            try? fileManager.removeItem(at: tempURL)
            let details = processResult.stderr.isEmpty ? processResult.stdout : processResult.stderr
            let trimmedDetails = details.trimmingCharacters(in: .whitespacesAndNewlines)
            throw RecordingEditError.ffmpegFailed(trimmedDetails.isEmpty ? "exit status \(processResult.status)" : trimmedDetails)
        }

        guard fileManager.fileExists(atPath: tempURL.path) else {
            throw RecordingEditError.outputMissing
        }

        if replaceOriginal {
            do {
                try fileManager.moveItem(at: inputURL, to: backupURL)
                do {
                    try fileManager.moveItem(at: tempURL, to: inputURL)
                    try? fileManager.removeItem(at: backupURL)
                } catch {
                    try? fileManager.moveItem(at: backupURL, to: inputURL)
                    throw error
                }
            } catch {
                try? fileManager.removeItem(at: tempURL)
                throw error
            }
        } else {
            do {
                try fileManager.moveItem(at: tempURL, to: destinationURL)
            } catch {
                try? fileManager.removeItem(at: tempURL)
                throw error
            }
        }

        let attrs = try fileManager.attributesOfItem(atPath: destinationURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw RecordingEditError.outputMissing
        }

        let duration = try await mediaDurationSeconds(fileURL: destinationURL)
        return TrimResult(outputPath: destinationURL.path, durationSeconds: duration, fileSizeBytes: size)
    }

    private nonisolated static func makeTrimmedOutputURL(for inputURL: URL) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date())

        let folderURL = inputURL.deletingLastPathComponent()
        let base = inputURL.deletingPathExtension().lastPathComponent
        let ext = inputURL.pathExtension
        var candidate = folderURL.appendingPathComponent("\(base)_trimmed_\(stamp).\(ext)")
        var suffix = 1

        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folderURL.appendingPathComponent("\(base)_trimmed_\(stamp)_\(suffix).\(ext)")
            suffix += 1
        }

        return candidate
    }

    private nonisolated static func makeSplitOutputURL(for inputURL: URL, part: Int, partCount: Int) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date())

        let folderURL = inputURL.deletingLastPathComponent()
        let base = inputURL.deletingPathExtension().lastPathComponent
        let ext = inputURL.pathExtension
        let partLabel = "\(String(format: "%02d", part))-of-\(String(format: "%02d", partCount))"
        var candidate = folderURL.appendingPathComponent("\(base)_split_\(stamp)_part_\(partLabel).\(ext)")
        var suffix = 1

        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folderURL.appendingPathComponent("\(base)_split_\(stamp)_part_\(partLabel)_\(suffix).\(ext)")
            suffix += 1
        }

        return candidate
    }

    private nonisolated static func makeDerivedOutputURL(
        for inputURL: URL,
        suffix: String,
        fileExtension: String? = nil
    ) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date())

        let folderURL = inputURL.deletingLastPathComponent()
        let base = inputURL.deletingPathExtension().lastPathComponent
        let ext = fileExtension ?? inputURL.pathExtension
        var candidate = folderURL.appendingPathComponent("\(base)_\(suffix)_\(stamp).\(ext)")
        var counter = 1

        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folderURL.appendingPathComponent("\(base)_\(suffix)_\(stamp)_\(counter).\(ext)")
            counter += 1
        }

        return candidate
    }

    private struct ProcessResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private nonisolated static func runProcessAsync(executablePath: String, arguments: [String]) async -> ProcessResult {
        // Run process on utility QoS queue and properly resume continuation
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

    private nonisolated static func mediaDurationSeconds(fileURL: URL) async throws -> Double {
        let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else {
            throw RecordingEditError.outputMissing
        }
        return seconds
    }

    func getActivelyFinalizingPaths() async -> Set<String> {
        await Channel.activelyFinalizingPaths()
    }

    func markRecordingMovedToTrash(recordingID: Int64, path: String) async {
        let normalizedPath = (path as NSString).expandingTildeInPath
        let canonicalPath = Self.canonicalRecordingPath(normalizedPath)
        await recordingLedger.markRecordingMovedToTrash(recordingID: recordingID, filePath: normalizedPath)

        recordingRepairStates.removeValue(forKey: canonicalPath)
        repairedRecordingIndex.removeValue(forKey: canonicalPath)
        auditCache.removeValue(forKey: canonicalPath)

        updateRecordingRepairSummary()
        saveRepairIndex()
        saveAuditCache()
    }

    func setRecordingFavorite(path: String, isFavorite: Bool) async -> Bool {
        let normalizedPath = Self.canonicalRecordingPath(path)
        let updated = await recordingLedger.setRecordingFavorite(
            filePath: normalizedPath,
            isFavorite: isFavorite
        )
        if updated {
            await FileLogger.shared.log(
                "[manager] recording retention favorite \(isFavorite ? "enabled" : "disabled")",
                channel: URL(fileURLWithPath: normalizedPath).deletingLastPathComponent().lastPathComponent
            )
        }
        return updated
    }

    func retentionOptionsFromSettings() async -> RetentionAnalysisOptions {
        return RetentionAnalysisOptions(
            appFolder: applicationFolder.path,
            maximumAgeDays: appConfig.retentionUseMaximumAge
                ? max(1, appConfig.retentionMaximumAgeDays)
                : nil,
            maximumBytesPerChannel: appConfig.retentionMaximumBytesPerChannel,
            maximumDurationSecondsPerChannel: appConfig.retentionMaximumDurationSecondsPerChannel,
            protectedChannels: await retentionProtectedChannelNames()
        )
    }

    func updateRetentionPolicy(
        enabled: Bool,
        ageDays: Int?,
        maximumBytes: Int64?,
        maximumDurationSeconds: Double?,
        runImmediately: Bool = false
    ) async -> RetentionSweepResult? {
        appConfig.retentionEnabled = enabled
        appConfig.retentionUseMaximumAge = ageDays != nil
        if let ageDays {
            appConfig.retentionMaximumAgeDays = max(1, ageDays)
        }
        appConfig.retentionMaximumBytesPerChannel = maximumBytes
        appConfig.retentionMaximumDurationSecondsPerChannel = maximumDurationSeconds
        saveAppConfig()
        guard runImmediately, enabled else {
            startRetentionSweep()
            return nil
        }
        retentionSweepTask?.cancel()
        retentionSweepTask = nil
        let result = await performRetentionSweep()
        startRetentionSweep(performImmediately: false)
        return result
    }

    func performRetentionSweep() async -> RetentionSweepResult {
        let options = await retentionOptionsFromSettings()
        let entries = await recordingLedger.fetchLibraryEntries()
        let analysis = RetentionAnalysis.analyze(entries: entries, options: options)
        let protectedChannels = Set(options.protectedChannels.map { $0.lowercased() })
        var eligiblePaths: [String] = []
        var skippedFavorites: [String] = []

        for candidate in analysis.candidates {
            if protectedChannels.contains(candidate.channel.lowercased()) {
                skippedFavorites.append(candidate.path)
                continue
            }
            let detail = await recordingLedger.fetchRecordingDetail(filePath: candidate.path)
            if detail?.isFavorite == true {
                skippedFavorites.append(candidate.path)
                continue
            }
            eligiblePaths.append(candidate.path)
        }

        let bulk = await moveRecordingsToTrash(paths: eligiblePaths)
        appConfig.retentionLastSweepAt = Int64(Date().timeIntervalSince1970)
        saveAppConfig()
        await FileLogger.shared.log(
            "[retention] sweep complete candidates=\(analysis.candidateCount) moved=\(bulk.movedPaths.count) failed=\(bulk.failures.count) skipped_favorites=\(skippedFavorites.count)",
            level: bulk.failures.isEmpty ? "INFO" : "WARN"
        )
        return RetentionSweepResult(
            analysis: analysis,
            movedPaths: bulk.movedPaths,
            failures: bulk.failures
        )
    }

    func startRetentionSweep(performImmediately: Bool = true) {
        retentionSweepTask?.cancel()
        retentionSweepTask = nil
        guard appConfig.retentionEnabled,
              appConfig.retentionUseMaximumAge
                || appConfig.retentionMaximumBytesPerChannel != nil
                || appConfig.retentionMaximumDurationSecondsPerChannel != nil else {
            return
        }
        retentionSweepTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if performImmediately || Date().timeIntervalSince1970 - Double(self.appConfig.retentionLastSweepAt ?? 0) >= 24 * 60 * 60 {
                    _ = await self.performRetentionSweep()
                }
                try? await Task.sleep(nanoseconds: 24 * 60 * 60 * 1_000_000_000)
            }
        }
    }

    func moveRecordingsToTrash(paths: [String]) async -> RecordingBulkTrashResult {
        var movedPaths: [String] = []
        var failures: [String: String] = [:]
        var processedPaths = Set<String>()

        for path in paths {
            let normalizedPath = (path as NSString).expandingTildeInPath
            let canonicalPath = Self.canonicalRecordingPath(normalizedPath)
            guard processedPaths.insert(canonicalPath).inserted else { continue }

            guard !LiveRecordingRegistry.shared.contains(canonicalPath) else {
                failures[path] = "The recording is still active."
                continue
            }

            let fileURL = URL(fileURLWithPath: canonicalPath)
            if FileManager.default.fileExists(atPath: canonicalPath) {
                do {
                    var resultingURL: NSURL?
                    try FileManager.default.trashItem(at: fileURL, resultingItemURL: &resultingURL)
                } catch {
                    failures[path] = error.localizedDescription
                    continue
                }
            }

            await recordingLedger.markRecordingMovedToTrash(
                recordingID: 0,
                filePath: canonicalPath
            )
            recordingRepairStates.removeValue(forKey: canonicalPath)
            repairedRecordingIndex.removeValue(forKey: canonicalPath)
            auditCache.removeValue(forKey: canonicalPath)
            movedPaths.append(path)
        }

        if !movedPaths.isEmpty {
            updateRecordingRepairSummary()
            saveRepairIndex()
            saveAuditCache()
        }

        return RecordingBulkTrashResult(
            movedPaths: movedPaths,
            failures: failures
        )
    }

    func getChannelRecordingPaths(username: String) async -> [String] {
        let entries = await recordingLedger.fetchChannelRecordingEntries(
            username: username,
            includeMissing: false
        )
        return entries.map(\ .path)
    }

    func getChannelRecordingEntries(username: String, includeMissing: Bool = true) async -> [RecordingLedgerEntry] {
        await recordingLedger.fetchChannelRecordingEntries(
            username: username,
            includeMissing: includeMissing
        )
    }

    /// Returns split groups that still have at least two combinable files on disk, newest first.
    func getSplitRecordingGroups() async -> [SplitRecordingGroup] {
        let rows = await recordingLedger.fetchSplitGroupMembership()
        guard !rows.isEmpty else { return [] }

        var lookupByChannel: [String: [String: RecordingLedgerEntry]] = [:]
        for channel in Set(rows.map(\.channelUsername)) {
            let entries = await recordingLedger.fetchChannelRecordingEntries(username: channel, includeMissing: true)
            lookupByChannel[channel] = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        }

        var rowsByGroup: [Int64: [SplitGroupMembershipRow]] = [:]
        for row in rows {
            rowsByGroup[row.groupID, default: []].append(row)
        }

        var groups: [SplitRecordingGroup] = []
        for (groupID, groupRows) in rowsByGroup {
            guard let channel = groupRows.first?.channelUsername else { continue }
            let lookup = lookupByChannel[channel] ?? [:]
            var members: [RecordingLedgerEntry] = []
            var missingCount = 0
            for row in groupRows {
                if let entry = lookup[row.path], entry.fileExists,
                   !entry.isActive, !entry.isFinalizing, !entry.isDiscarded {
                    members.append(entry)
                } else {
                    missingCount += 1
                }
            }
            guard members.count >= 2 else { continue }
            members.sort { ($0.startedAt ?? $0.modifiedAt) < ($1.startedAt ?? $1.modifiedAt) }
            groups.append(
                SplitRecordingGroup(
                    id: groupID,
                    channelUsername: channel,
                    members: members,
                    missingCount: missingCount
                )
            )
        }

        return groups.sorted { ($0.members.first?.startedAt ?? .distantPast) > ($1.members.first?.startedAt ?? .distantPast) }
    }

    func clearSplitGroup(groupID: Int64) async {
        await recordingLedger.clearSplitGroup(groupID: groupID)
    }

    func refreshLiveStreamURL(username: String) async -> String? {
        guard let channel = channels[username] else { return nil }
        return await channel.refreshLiveStreamURLForPlayback()
    }

    func refreshChannelStatusForDetail(username: String, refreshPausedThumbnail: Bool = false) async -> ChannelInfo? {
        guard let channel = channels[username] else { return nil }
        await channel.refreshStatusForDetailView(refreshPausedThumbnail: refreshPausedThumbnail)
        return await channel.getInfo()
    }
    
    func getAllChannelInfo() async -> [ChannelInfo] {
        var infos: [ChannelInfo] = []
        for (_, channel) in channels {
            let info = await channel.getInfo()
            infos.append(info)
            
            // Check if channel just came online and refresh bio metadata
            if await channel.checkAndResetOnlineTransition() {
                Task.detached(priority: .utility) { [weak self] in
                    await self?.refreshBioMetadata(username: info.username)
                }
            }
        }

        let queueSnapshot = await getRecordingQueueSnapshot()
        let waitingQueueOrder: [String: Int] = Dictionary(
            uniqueKeysWithValues: queueSnapshot.waitingUsernames.enumerated().map { ($0.element, $0.offset) }
        )

        func sortPriority(for info: ChannelInfo) -> Int {
            // Requested order:
            // 0: recording, 1: waiting for recording slot, 2: online (unpaused),
            // 3: paused but online, 4: offline, 5: paused (offline)
            if info.isActivelyRecording { return 0 }
            if info.isWaitingForRecordingSlot { return 1 }
            if info.isOnline && info.isAutoRecordEnabled { return 2 }
            if info.isOnline && !info.isAutoRecordEnabled { return 3 }
            if !info.isOnline && info.isAutoRecordEnabled { return 4 }
            return 5
        }

        let sortedInfos = infos.sorted { lhs, rhs in
            let lhsPriority = sortPriority(for: lhs)
            let rhsPriority = sortPriority(for: rhs)

            if lhsPriority != rhsPriority {
                return lhsPriority < rhsPriority
            }

            // Waiting channels should follow real queue order first.
            if lhsPriority == 1 {
                let lhsQueueIndex = waitingQueueOrder[lhs.username] ?? Int.max
                let rhsQueueIndex = waitingQueueOrder[rhs.username] ?? Int.max
                if lhsQueueIndex != rhsQueueIndex {
                    return lhsQueueIndex < rhsQueueIndex
                }
            }

            // Keep the order of live channels stable between status refreshes.
            let lhsOnlineSince = lhs.onlineSinceAtUnix ?? lhs.lastOnlineAtUnix ?? 0
            let rhsOnlineSince = rhs.onlineSinceAtUnix ?? rhs.lastOnlineAtUnix ?? 0
            if lhsOnlineSince != rhsOnlineSince {
                return lhsOnlineSince > rhsOnlineSince
            }

            // Stable final tie-breaker.
            return lhs.username.lowercased() < rhs.username.lowercased()
        }

        let coordinatorStats = await requestCoordinator.getStats()
        let recordingStats = await recordingCoordinator.getStats()
        let backoffState = await HTTPClient.currentBackoffState()
        let activeManualRecordings = sortedInfos.filter { $0.isActivelyRecording && $0.isManualRecording }.count
        let activeAutomaticRecordings = sortedInfos.filter { $0.isActivelyRecording && !$0.isManualRecording }.count

        runtimeDiagnostics = RuntimeDiagnostics(
            activeRequests: coordinatorStats.activeRequests,
            queuedRequests: coordinatorStats.queuedRequests,
            maxConcurrentRequests: coordinatorStats.maxConcurrent,
            requestQueueSaturated: coordinatorStats.queuedRequests > 0,
            averageQueueWaitMs: coordinatorStats.averageWaitMs,
            maxQueueWaitMs: coordinatorStats.maxWaitMs,
            checkingChannels: sortedInfos.filter { $0.isChecking }.count,
            degradedChannels: sortedInfos.filter { $0.consecutiveSegmentFailures > 0 }.count,
            cloudflareBlockedChannels: sortedInfos.filter { $0.cloudflareBlockCount > 0 }.count,
            globalBackoffSecondsRemaining: max(
                0,
                Int(ceil(backoffState.blockedUntil.timeIntervalSinceNow))
            ),
            globalBackoffFailureRounds: backoffState.consecutiveFailureRounds,
            globalRecoveryProbeInFlight: backoffState.recoveryProbeInFlight,
            activeRecordings: recordingStats.activeRecordings,
            queuedRecordings: recordingStats.queuedRecordings,
            maxConcurrentRecordings: recordingStats.maxConcurrent,
            activeManualRecordings: activeManualRecordings,
            activeAutomaticRecordings: activeAutomaticRecordings
        )

        return sortedInfos
    }

    func setManualRecordingQueueHold(_ enabled: Bool) async {
        await recordingCoordinator.setManualQueueHold(enabled)
        await FileLogger.shared.log("[manager] manual recording queue hold \(enabled ? "enabled" : "disabled")")
    }

    func getRecordingQueueSnapshot() async -> RecordingCoordinator.QueueSnapshot {
        let rawSnapshot = await recordingCoordinator.getQueueSnapshot()
        var validWaitingUsernames: [String] = []

        for username in rawSnapshot.waitingUsernames {
            guard let channel = channels[username] else { continue }
            let info = await channel.getInfo()
            guard info.isOnline,
                  info.isWaitingForRecordingSlot,
                  info.isAutoRecordEnabled,
                  !info.isInvalid else {
                continue
            }
            validWaitingUsernames.append(username)
        }

        return RecordingCoordinator.QueueSnapshot(
            activeUsernames: rawSnapshot.activeUsernames,
            waitingUsernames: validWaitingUsernames,
            maxConcurrent: rawSnapshot.maxConcurrent,
            recordingEnabled: rawSnapshot.recordingEnabled,
            isManualHoldEnabled: rawSnapshot.isManualHoldEnabled
        )
    }

    func applyManualRecordingQueue(
        waitingOrder: [String],
        rotateOutRecordings: [String],
        releaseHoldAfterApply: Bool
    ) async {
        await recordingCoordinator.reorderWaitingQueue(usernames: waitingOrder)

        for username in rotateOutRecordings {
            guard let channel = channels[username] else { continue }
            await channel.pause()
            await channel.resume()
            await FileLogger.shared.log("[manager] rotated recording slot for manual queue apply", channel: username)
        }

        if releaseHoldAfterApply {
            await recordingCoordinator.setManualQueueHold(false)
        }
        await FileLogger.shared.log("[manager] applied manual recording queue plan")
    }

    func openRecordingFolder(username: String) async {
        guard let channel = channels[username] else { return }
        let folderPath = await channel.getRecordingFolderPath()
        NSWorkspace.shared.open(URL(fileURLWithPath: folderPath))
        await FileLogger.shared.log("[manager] opened recording folder: \(folderPath)", channel: username)
    }

    func openChannelPage(username: String) {
        guard let url = URL(string: "https://chaturbate.com/\(username)") else { return }

        Task {
            await FileLogger.shared.log("[manager] opening channel page", channel: username)
        }

        let browser = appConfig.selectedBrowser
        if browser != .none,
           let bundleId = browser.bundleIdentifier,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            let configuration = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration) { _, _ in }
            return
        }

        NSWorkspace.shared.open(url)
    }

    func importFollowedChannels() async throws -> (imported: Int, skipped: Int) {
        let preview = try await prepareFollowedImport()
        return await importFollowedChannelsFromPreview(preview)
    }

    func prepareFollowedImport(progress: (@Sendable (String) -> Void)? = nil) async throws -> FollowedImportPreview {
        guard await canAccessFollowedChannels() else {
            throw ChaturbateError.authenticationRequired
        }
        let client = ChaturbateClient(config: appConfig)

        await FileLogger.shared.log("[manager] import followed cams preview started")

        let usernames: [String]
        do {
            usernames = try await client.getFollowedUsernames(progress: progress)
        } catch {
            await FileLogger.shared.log("[manager] import followed cams preview failed: \(error.localizedDescription)", level: "WARN")
            throw error
        }

        var existing: [String] = []
        var toAdd: [String] = []

        for username in usernames {
            if await canonicalUsername(for: username) != nil {
                existing.append(username)
            } else {
                toAdd.append(username)
            }
        }

        let preview = FollowedImportPreview(found: usernames, existing: existing, toAdd: toAdd)
        await FileLogger.shared.log("[manager] import followed cams preview complete: found=\(preview.found.count), to_add=\(preview.toAdd.count), existing=\(preview.existing.count)")
        return preview
    }

    func canAccessFollowedChannels() async -> Bool {
        guard appConfig.isAuthenticated() else { return false }
        let client = ChaturbateClient(config: appConfig)
        do {
            let isValid = try await client.authenticatedSessionIsValid()
            if !isValid, appConfig.authMode == .inAppWebView {
                await signOutInAppSession()
            }
            return isValid
        } catch {
            await FileLogger.shared.log(
                "[manager] followed-import session check failed: \(error.localizedDescription)",
                level: "WARN"
            )
            return false
        }
    }

    func importFollowedChannelsFromPreview(_ preview: FollowedImportPreview) async -> (imported: Int, skipped: Int) {
        await FileLogger.shared.log("[manager] import followed cams apply started: requested=\(preview.toAdd.count)")

        var imported = 0
        var skipped = preview.existing.count
        var importedChannels: [Channel] = []

        for username in preview.toAdd {
            if await canonicalUsername(for: username) != nil {
                skipped += 1
                continue
            }

            let config = ChannelConfig(
                isAutoRecordEnabled: false,
                username: username,
                outputDirectory: appConfig.outputDirectory,
                framerate: appConfig.framerate,
                resolution: appConfig.resolution,
                pattern: appConfig.pattern,
                maxDuration: appConfig.maxDuration,
                maxFilesize: appConfig.maxFilesize
            )

            if channels[config.username] != nil {
                skipped += 1
                continue
            }

            let channel = makeChannel(config: config)
            channels[config.username] = channel
            importedChannels.append(channel)
            imported += 1
        }

        if imported > 0 {
            await saveConfig()

            let channelsToProbe = importedChannels
            Task.detached(priority: .utility) { [self] in
                await FileLogger.shared.log("[manager] import followed cams post-check started: channels=\(channelsToProbe.count)")

                // Run an initial probe for newly imported paused channels so online status
                // appears promptly instead of waiting for the round-robin timer.
                await withTaskGroup(of: Void.self) { group in
                    for channel in channelsToProbe {
                        group.addTask {
                            await channel.refreshPausedOnlineStatus(bypassRateLimit: true)
                        }
                    }
                }

                // Fetch bio metadata for each imported channel sequentially.
                for channel in channelsToProbe {
                    let username = await channel.config.username
                    await self.refreshBioMetadata(username: username)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }

                await FileLogger.shared.log("[manager] import followed cams post-check complete")
                
                // Mark newly imported channels for priority thumbnail generation.
                // Collect usernames while still on the detached task, then apply
                // the mutation on the MainActor to satisfy strict concurrency.
                var collectedUsernames: [String] = []
                for channel in channelsToProbe {
                    collectedUsernames.append(await channel.config.username)
                }
                let importedUsernames = collectedUsernames
                await MainActor.run {
                    for username in importedUsernames {
                        self.newlyImportedChannels.insert(username)
                    }
                }
            }
        }

        await FileLogger.shared.log("[manager] import followed cams apply complete: imported=\(imported), skipped=\(skipped)")
        return (imported, skipped)
    }

    func importChannelsFromFolders(parentDirectory: String) async -> (imported: Int, skipped: Int) {
        let root = (parentDirectory as NSString).expandingTildeInPath
        var imported = 0
        var skipped = 0
        var importedChannels: [Channel] = []

        await FileLogger.shared.log("[manager] import from folders started: \(root)")

        guard let children = try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: root),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }

        let sortedFolders = children
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }

        for folder in sortedFolders {
            let folderName = folder.lastPathComponent
            let username = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
            if username.isEmpty {
                skipped += 1
                continue
            }

            if await canonicalUsername(for: username) != nil {
                skipped += 1
                continue
            }

            guard Self.folderContainsVideoFiles(at: folder.path) else {
                skipped += 1
                continue
            }

            let config = ChannelConfig(
                isAutoRecordEnabled: false,
                username: username,
                outputDirectory: root,
                framerate: appConfig.framerate,
                resolution: appConfig.resolution,
                pattern: appConfig.pattern,
                maxDuration: appConfig.maxDuration,
                maxFilesize: appConfig.maxFilesize
            )

            if channels[config.username] != nil {
                skipped += 1
                continue
            }

            let channel = makeChannel(config: config)
            channels[config.username] = channel
            importedChannels.append(channel)
            imported += 1
        }

        if imported > 0 {
            await saveConfig()

            let channelsToFetch = importedChannels
            Task { [self] in
                for channel in channelsToFetch {
                    let username = await channel.config.username
                    await self.refreshBioMetadata(username: username)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }

        await FileLogger.shared.log("[manager] import complete: imported=\(imported), skipped=\(skipped)")

        return (imported, skipped)
    }

    nonisolated static func discoverCandidateChannelImportFolders(in parentDirectory: String) async -> [String] {
        return await Task.detached(priority: .background) {
            let root = (parentDirectory as NSString).expandingTildeInPath
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: URL(fileURLWithPath: root),
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }

            return children
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .filter { Self.folderContainsVideoFiles(at: $0.path) }
                .map { $0.lastPathComponent }
                .sorted { $0.lowercased() < $1.lowercased() }
        }.value
    }

    private nonisolated static func folderContainsVideoFiles(at path: String) -> Bool {
        guard let fileNames = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            return false
        }

        for file in fileNames {
            if RecordingFileClassifier.isTemporaryFileName(file) {
                continue
            }
            let lower = file.lowercased()
            if lower.hasSuffix(".ts") || lower.hasSuffix(".mp4") || lower.hasSuffix(".mkv") || lower.hasSuffix(".mov") || lower.hasSuffix(".m4v") {
                return true
            }
        }

        return false
    }
    
    private func loadConfig() {
        guard let data = try? Data(contentsOf: configURL),
              let configs = try? JSONDecoder().decode([ChannelConfig].self, from: data) else {
            isHydratingChannels = false
            Task {
                await FileLogger.shared.log("[manager] no saved channels config found")
            }
            return
        }

        Task {
            await FileLogger.shared.log("[manager] loaded channels config (\(configs.count) channels)")
        }

        restoreDeletedChannelConfigs(configs)
        
        Task {
            var unpausedChannels: [Channel] = []

            // Populate all channels first so UI list renders immediately.
            for config in configs where !config.isDeleted {
                let channel = makeChannel(config: config)
                channels[config.username] = channel
                
                if config.isAutoRecordEnabled && !config.isInvalid {
                    unpausedChannels.append(channel)
                }
            }

            // Mark initial hydration complete once channels are loaded into memory.
            isHydratingChannels = false

            if appConfig.offlineMode {
                for channel in channels.values {
                    await channel.enterOfflineMode()
                }
                return
            }

            let validation = appConfig.isAuthenticated()
                ? await validateSavedSessionIfNeeded()
                : SessionValidation.notConfigured
            if validation == .invalid {
                networkNotice = "Saved account session is expired. Continuing with anonymous public streams; sign in to restore account features."
            }
            if validation == .unavailable {
                networkNotice = "Session validation is temporarily unavailable. Monitoring continues with the saved session."
            } else if !appConfig.isAuthenticated() {
                networkNotice = "Anonymous Online Mode is active; account-only features are unavailable."
            }

            // Paused channels are handled by the regular paced sweep.
            for (index, channel) in unpausedChannels.enumerated() {
                if index > 0 {
                    try? await Task.sleep(nanoseconds: 100_000_000) // 100ms between channels
                }
                await channel.resume()
            }
        }
    }

    private func restoreDeletedChannelConfigsFromDisk() {
        guard let data = try? Data(contentsOf: configURL),
              let configs = try? JSONDecoder().decode([ChannelConfig].self, from: data) else {
            return
        }
        restoreDeletedChannelConfigs(configs)
    }

    private func restoreDeletedChannelConfigs(_ configs: [ChannelConfig]) {
        for config in configs where config.isDeleted {
            deletedChannelConfigs[config.username] = config
        }
    }

    private func startSleepModeMonitor() {
        sleepTimerTask?.cancel()
        sleepTimerTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.evaluateSleepModePolicy()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func applySleepModePolicy() async {
        // Only modify appConfig if sleep mode policy actually changes values
        // This prevents cascading @Published updates that can create feedback loops
        var hasChanges = false
        
        switch appConfig.sleepMode {
        case .off:
            if appConfig.sleepTimerEndsAt != nil {
                appConfig.sleepTimerEndsAt = nil
                hasChanges = true
            }
        case .timer:
            if appConfig.sleepTimerEndsAt == nil {
                appConfig.sleepTimerEndsAt = Int64(Date().timeIntervalSince1970) + Int64(max(1, appConfig.sleepTimerMinutes)) * 60
                hasChanges = true
            }
        case .auto:
            if appConfig.sleepTimerEndsAt != nil {
                appConfig.sleepTimerEndsAt = nil
                hasChanges = true
            }
        }

        // Only update coordinator and log if there were actual changes
        if hasChanges {
            await recordingCoordinator.setRecordingEnabled(appConfig.recordingEnabled)
            await FileLogger.shared.log("[manager] sleep mode=\(appConfig.sleepMode.rawValue), recordingEnabled=\(appConfig.recordingEnabled)")
        }
    }

    private func evaluateSleepModePolicy() async {
        guard appConfig.recordingEnabled else { return }
        switch appConfig.sleepMode {
        case .off:
            return
        case .timer:
            guard let endsAt = appConfig.sleepTimerEndsAt else { return }
            if Int64(Date().timeIntervalSince1970) >= endsAt {
                await enterSleepMode(reason: "sleep timer elapsed")
            }
        case .auto:
            // Auto mode: recordingEnabled should already be false from setSleepMode(),
            // so this function returns at the top. When all channels naturally finish,
            // we can optionally emit a notification. For now, this is handled by
            // the fact that recordingEnabled=false prevents new starts.
            return
        }
    }

    private func enterSleepMode(reason: String) async {
        guard appConfig.recordingEnabled else { return }
        await FileLogger.shared.log("[manager] entering sleep mode: \(reason)")
        appConfig.recordingEnabled = false
        saveAppConfig()
        await recordingCoordinator.setRecordingEnabled(false)
        for (_, channel) in channels {
            await channel.addLogFromManager("Sleep mode enabled: \(reason)")
        }
    }

    private func getActiveRecordingChannels() async -> [String] {
        var active: [String] = []
        for (_, channel) in channels {
            let info = await channel.getInfo()
            if info.isActivelyRecording || info.isWaitingForRecordingSlot {
                active.append(info.username)
            }
        }
        return active
    }

    @discardableResult
    private func saveConfig() async -> Bool {
        let configs = await getAllChannelConfigs()
        do {
            let data = try JSONEncoder().encode(configs)
            try data.write(to: configURL)
            await FileLogger.shared.log("[manager] saved channels config (\(configs.count) channels)")
            return true
        } catch {
            await FileLogger.shared.log("[manager] failed to save channels config: \(error.localizedDescription)", level: "WARN")
            return false
        }
    }
    
    private func getAllChannelConfigs() async -> [ChannelConfig] {
        var configs = Array(deletedChannelConfigs.values)
        for (_, channel) in channels {
            let config = await channel.config
            configs.append(config)
        }
        return configs.sorted {
            $0.username.localizedCaseInsensitiveCompare($1.username) == .orderedAscending
        }
    }

    func refreshBioMetadata(username: String) async {
        guard let channel = channels[username] else { return }
        
        await FileLogger.shared.log("[manager] fetching bio metadata for channel", channel: username)
        
        let client = ChaturbateClient(config: appConfig)
        do {
            var bioMetadata = try await client.getBioMetadata(username: username)
            var config = await channel.config
            let existingBio = config.bioMetadata

            // Preserve previously known values when a refresh returns placeholders or partial data.
            if bioMetadata.gender == nil { bioMetadata.gender = existingBio?.gender }
            if bioMetadata.followers == nil { bioMetadata.followers = existingBio?.followers }
            if bioMetadata.location == nil { bioMetadata.location = existingBio?.location }
            if bioMetadata.body == nil { bioMetadata.body = existingBio?.body }
            if bioMetadata.language == nil { bioMetadata.language = existingBio?.language }
            if bioMetadata.tags == nil { bioMetadata.tags = existingBio?.tags }

            config.bioMetadata = bioMetadata
            await channel.updateConfig(config)
            await saveConfig()
            let genderStr = bioMetadata.gender ?? "unknown"
            await FileLogger.shared.log("[manager] bio metadata updated: gender=\(genderStr)", channel: username)
        } catch {
            await FileLogger.shared.log("[manager] failed to fetch bio metadata: \(error.localizedDescription)", channel: username, level: "WARN")
        }
    }

    func backfillAllChannelsBioMetadata(progress: @escaping (BioBackfillProgress) -> Void) async throws {
        let channelList = Array(channels.keys).sorted()
        await FileLogger.shared.log("[manager] starting bio metadata backfill for all \(channelList.count) channels")
        
        for (index, username) in channelList.enumerated() {
            try Task.checkCancellation()
            progress(BioBackfillProgress(completed: index, total: channelList.count, currentChannel: username))
            await refreshBioMetadata(username: username)
            
            // Small delay between requests to avoid overwhelming the server
            try await Task.sleep(nanoseconds: 2 * 1_000_000_000) // 2 seconds
        }
        
        progress(BioBackfillProgress(completed: channelList.count, total: channelList.count, currentChannel: ""))
        await FileLogger.shared.log("[manager] bio metadata backfill complete for all channels")
    }

    /// Checks each channel's page for a redirect to another tracked channel (renamed copies).
    func refreshMergeSuggestions() async {
        let client = ChaturbateClient(config: appConfig)
        var result: [String: String] = [:]
        for username in channels.keys.sorted() {
            guard !Task.isCancelled else { return }
            if let slug = await client.resolveRedirectedUsername(username: username),
               let owner = await canonicalUsername(for: slug),
               owner != username {
                result[username] = owner
                await FileLogger.shared.log("[manager] \(username) redirects to \(owner); suggesting merge", channel: username)
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        mergeSuggestions = result
    }

    private func startRedirectChecks() {
        guard !appConfig.offlineMode else { return }
        redirectCheckTask?.cancel()
        redirectCheckTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshMergeSuggestions()
                try? await Task.sleep(nanoseconds: 6 * 3600 * 1_000_000_000)
            }
        }
    }

    private func startPausedStatusChecks() {
        guard !appConfig.offlineMode else { return }
        pausedStatusCheckTask?.cancel()
        noteBackgroundWorkerHeartbeat(.pausedStatus)
        Task {
            await FileLogger.shared.log("[manager] started paused status checks")
        }
        pausedStatusCheckTask = Task { [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                if self.isHydratingChannels {
                    do {
                        try await Task.sleep(nanoseconds: 250_000_000)
                    } catch {
                        return
                    }
                    continue
                }
                self.noteBackgroundWorkerHeartbeat(.pausedStatus)
                let startedAt = Date()
                await self.checkPausedChannelStatuses()
                self.noteBackgroundWorkerHeartbeat(.pausedStatus)
                let minimumSweepInterval = TimeInterval(max(1, self.appConfig.interval) * 60)
                let nextSweep = startedAt.addingTimeInterval(minimumSweepInterval)
                repeat {
                    let remaining = max(1, nextSweep.timeIntervalSinceNow)
                    do {
                        try await Task.sleep(nanoseconds: UInt64(min(30, remaining) * 1_000_000_000))
                    } catch {
                        return
                    }
                    self.noteBackgroundWorkerHeartbeat(.pausedStatus)
                } while nextSweep.timeIntervalSinceNow > 0
            }
        }
    }

    private func startOfflineThumbnailBackfill() {
        guard !appConfig.offlineMode else { return }
        offlineThumbnailBackfillTask?.cancel()
        noteBackgroundWorkerHeartbeat(.thumbnailBackfill)
        Task {
            await FileLogger.shared.log("[manager] started offline thumbnail backfill")
        }
        // Removed @MainActor to prevent blocking long loops; candidate search now runs on background thread
        offlineThumbnailBackfillTask = Task { [weak self] in
            guard let self else { return }

            // Avoid startup I/O spikes: wait a bit before first backfill pass.
            try? await Task.sleep(nanoseconds: 20 * 1_000_000_000)

            while !Task.isCancelled {
                self.noteBackgroundWorkerHeartbeat(.thumbnailBackfill)

                // Background thumbnail generation is not essential while
                // recording is globally paused; keep this worker mostly idle.
                if !self.appConfig.recordingEnabled {
                    try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                    self.noteBackgroundWorkerHeartbeat(.thumbnailBackfill)
                    continue
                }

                await FileLogger.shared.logBackfillCycleStart()
                await self.backfillOneOfflineThumbnail()
                await FileLogger.shared.logBackfillCycleEnd()
                self.noteBackgroundWorkerHeartbeat(.thumbnailBackfill)
                // One channel at a time keeps disk usage smooth on large libraries.
                try? await Task.sleep(nanoseconds: 20 * 1_000_000_000)
            }
        }
    }

    private func startRecordingLedgerMaintenance() {
        recordingLedgerMaintenanceTask?.cancel()
        noteBackgroundWorkerHeartbeat(.ledgerMaintenance)
        recordingLedgerMaintenanceTask = Task { [weak self] in
            guard let self else { return }

            await FileLogger.shared.log("[manager] started recording ledger maintenance")
            try? await Task.sleep(nanoseconds: 8 * 1_000_000_000)

            if self.hasCompletedInitialLedgerBackfill() {
                await FileLogger.shared.log("[manager] skipping initial recording ledger backfill (marker present)")
            } else {
                let initialConfigs = await self.getAllChannelConfigs()
                let repairedPaths = Set(self.repairedRecordingIndex.keys)
                let backfill = await self.recordingLedger.backfillExistingRecordings(
                    channelConfigs: initialConfigs,
                    defaultOutputRoot: self.appConfig.getOutputPath(),
                    repairedPaths: repairedPaths
                )

                self.markInitialLedgerBackfillComplete(backfill: backfill)
                await FileLogger.shared.log(
                    "[manager] recording ledger backfill complete: inserted=\(backfill.inserted), existing=\(backfill.skippedExisting), missing=\(backfill.missingAdded)"
                )
            }

            let orphanAudioCleanup = await self.recordingLedger.cleanupOrphanAudioSidecars(rootPath: self.appConfig.getOutputPath())
            if orphanAudioCleanup.removed > 0 || orphanAudioCleanup.failed > 0 {
                await FileLogger.shared.log(
                    "[manager] orphan audio cleanup: scanned=\(orphanAudioCleanup.scanned), removed=\(orphanAudioCleanup.removed), failed=\(orphanAudioCleanup.failed)",
                    level: orphanAudioCleanup.failed > 0 ? "WARN" : "INFO"
                )
            }

            while !Task.isCancelled {
                self.noteBackgroundWorkerHeartbeat(.ledgerMaintenance)
                
                // Only reconcile if enough time has passed to avoid hammering the filesystem
                let timeSinceLastReconciliation = Date().timeIntervalSince(self.lastFilesystemReconciliationAt)
                if timeSinceLastReconciliation >= self.filesystemReconciliationInterval {
                    let reconcile = await self.recordingLedger.reconcileFilesystem(rootPath: self.appConfig.getOutputPath())
                    self.lastFilesystemReconciliationAt = Date()
                    
                    if reconcile.missing > 0 || reconcile.moved > 0 || reconcile.recovered > 0 {
                        await FileLogger.shared.log(
                            "[manager] recording ledger reconcile: checked=\(reconcile.checked), moved=\(reconcile.moved), missing=\(reconcile.missing), recovered=\(reconcile.recovered)",
                            level: "WARN"
                        )
                    }
                }
                self.noteBackgroundWorkerHeartbeat(.ledgerMaintenance)

                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)  // Check every 30 seconds
            }
        }
    }

    private func startScheduledFollowedImport() {
        guard !appConfig.offlineMode, appConfig.isAuthenticated() else { return }
        scheduledFollowedImportTask?.cancel()
        scheduledFollowedImportTask = Task { [weak self] in
            guard let self else { return }

            await FileLogger.shared.log("[manager] started scheduled followed channel import")

            // Run import on startup with a small delay to avoid competing with initial loads
            try? await Task.sleep(nanoseconds: 5 * 1_000_000_000)
            
            while !Task.isCancelled {
                await self.performScheduledFollowedImport()

                // Import every 2 hours to discover new followed channels
                let importIntervalSeconds: UInt64 = 2 * 60 * 60 * 1_000_000_000
                try? await Task.sleep(nanoseconds: importIntervalSeconds)
            }
        }
    }

    private func performScheduledFollowedImport() async {
        guard await canAccessFollowedChannels() else {
            await FileLogger.shared.log("[manager] skipping scheduled followed import (no valid account session)", level: "DEBUG")
            return
        }

        do {
            let preview = try await prepareFollowedImport()
            let result = await importFollowedChannelsFromPreview(preview)
            
            if result.imported > 0 {
                await FileLogger.shared.log("[manager] scheduled followed import completed: imported=\(result.imported), skipped=\(result.skipped)")
            } else {
                await FileLogger.shared.log("[manager] scheduled followed import completed: no new channels found", level: "DEBUG")
            }
        } catch {
            await FileLogger.shared.log("[manager] scheduled followed import failed: \(error.localizedDescription)", level: "WARN")
        }
    }

    private func startBackgroundWorkerWatchdog() {
        backgroundWorkerWatchdogTask?.cancel()
        for worker in BackgroundWorker.allCases {
            backgroundWorkerLastHeartbeat[worker] = Date()
        }

        backgroundWorkerWatchdogTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.evaluateBackgroundWorkerHealth()
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
            }
        }
    }

    private func noteBackgroundWorkerHeartbeat(_ worker: BackgroundWorker) {
        backgroundWorkerLastHeartbeat[worker] = Date()
    }

    private func evaluateBackgroundWorkerHealth() async {
        let now = Date()
        var warnings: [String] = []

        for worker in BackgroundWorker.allCases {
            if appConfig.offlineMode,
               worker == .pausedStatus || worker == .thumbnailBackfill {
                continue
            }
            guard let lastHeartbeat = backgroundWorkerLastHeartbeat[worker] else { continue }
            let lagSeconds = now.timeIntervalSince(lastHeartbeat)
            if lagSeconds > worker.staleThresholdSeconds {
                let warning = "\(worker.rawValue) appears stale (last heartbeat \(Int(lagSeconds))s ago)"
                warnings.append(warning)

                if !activeBackgroundWorkerAlerts.contains(worker) {
                    activeBackgroundWorkerAlerts.insert(worker)
                    await FileLogger.shared.log("[manager] watchdog: \(warning)", level: "WARN")
                    restartBackgroundWorker(worker)
                }
            } else if activeBackgroundWorkerAlerts.contains(worker) {
                activeBackgroundWorkerAlerts.remove(worker)
                await FileLogger.shared.log("[manager] watchdog: \(worker.rawValue) heartbeat recovered")
            }
        }

        backgroundWorkerWarnings = warnings.sorted()
    }

    private func restartBackgroundWorker(_ worker: BackgroundWorker) {
        Task {
            await FileLogger.shared.log("[manager] watchdog: restarting \(worker.rawValue)", level: "WARN")
        }

        switch worker {
        case .pausedStatus:
            startPausedStatusChecks()
        case .thumbnailBackfill:
            startOfflineThumbnailBackfill()
        case .ledgerMaintenance:
            startRecordingLedgerMaintenance()
        }
    }

    private func hasCompletedInitialLedgerBackfill() -> Bool {
        FileManager.default.fileExists(atPath: recordingLedgerBackfillMarkerURL.path)
    }

    private func markInitialLedgerBackfillComplete(backfill: RecordingBackfillSummary) {
        let formatter = ISO8601DateFormatter()
        let timestamp = formatter.string(from: Date())
        let marker = [
            "completed_at=\(timestamp)",
            "inserted=\(backfill.inserted)",
            "existing=\(backfill.skippedExisting)",
            "missing=\(backfill.missingAdded)"
        ].joined(separator: "\n")

        do {
            try marker.write(to: recordingLedgerBackfillMarkerURL, atomically: true, encoding: String.Encoding.utf8)
        } catch {
            Task {
                await FileLogger.shared.log(
                    "[manager] failed to write recording ledger backfill marker: \(error.localizedDescription)",
                    level: "WARN"
                )
            }
        }
    }

    private func backfillOneOfflineThumbnail() async {
        // First, prioritize generating thumbnails for newly imported online channels
        let newlyImported = Array(self.newlyImportedChannels)
        
        for username in newlyImported {
            noteBackgroundWorkerHeartbeat(.thumbnailBackfill)
            guard let channel = channels[username] else {
                // Channel was removed, clean up tracking
                self.newlyImportedChannels.remove(username)
                continue
            }
            
            let info = await channel.getInfo()
            noteBackgroundWorkerHeartbeat(.thumbnailBackfill)
            
            if info.isOnline && info.thumbnailPath == nil {
                // Channel is online and needs a thumbnail; refresh it to trigger live preview generation
                await FileLogger.shared.log("Thumbnail backfill: prioritizing newly imported online channel", channel: username)
                await channel.refreshPausedOnlineStatus(bypassRateLimit: true)
                
                // Remove from newly imported set after processing
                self.newlyImportedChannels.remove(username)
                return
            } else if info.isOnline {
                // Channel is online and already has a thumbnail, remove from tracking
                self.newlyImportedChannels.remove(username)
            }
            // If channel is offline, leave it in newly imported set for now; we'll try to generate offline thumbnail later
        }
        
        // Get candidates - this needs to run on main actor to access actor properties
        var candidates: [(String, Channel)] = []
        let now = Date()

        // Drop expired cooldown entries before scanning for work.
        thumbnailBackfillCooldownUntil = thumbnailBackfillCooldownUntil.filter { _, until in
            until > now
        }

        for (username, channel) in channels {
            noteBackgroundWorkerHeartbeat(.thumbnailBackfill)
            let info = await channel.getInfo()
            noteBackgroundWorkerHeartbeat(.thumbnailBackfill)
            let coolingDown = thumbnailBackfillCooldownUntil[username].map { $0 > now } ?? false
            if !coolingDown, !info.isOnline, info.thumbnailPath == nil {
                candidates.append((username, channel))
            }
        }

        guard !candidates.isEmpty else { return }

        candidates.sort { lhs, rhs in
            lhs.0.lowercased() < rhs.0.lowercased()
        }

        if thumbnailBackfillIndex >= candidates.count {
            thumbnailBackfillIndex = 0
        }

        let (username, channel) = candidates[thumbnailBackfillIndex]
        thumbnailBackfillIndex = (thumbnailBackfillIndex + 1) % candidates.count
        await FileLogger.shared.log("Thumbnail backfill: selected candidate from offline queue", channel: username)
        
        // Timeout per channel: 30 seconds max so one slow channel doesn't block others
        let timeoutNanos: UInt64 = 30 * 1_000_000_000
        
        do {
            var backfillResult: Channel.OfflineThumbnailBackfillResult?

            try await withThrowingTaskGroup(of: Channel.OfflineThumbnailBackfillResult.self) { group in
                group.addTask {
                    await channel.backfillOfflineThumbnailIfNeeded()
                }
                
                group.addTask {
                    try await Task.sleep(nanoseconds: timeoutNanos)
                    throw TimeoutError()
                }
                
                // Wait for first result (either completion or timeout)
                while let result = try await group.next() {
                    backfillResult = result
                    group.cancelAll()
                    break
                }
            }

            switch backfillResult {
            case .noVideoCandidate:
                let until = Date().addingTimeInterval(Self.thumbnailBackfillNoVideoCooldownSeconds)
                thumbnailBackfillCooldownUntil[username] = until
                await FileLogger.shared.log(
                    "Thumbnail backfill: no video candidate cooldown active for \(Int(Self.thumbnailBackfillNoVideoCooldownSeconds))s",
                    channel: username
                )
            case .generated:
                thumbnailBackfillCooldownUntil.removeValue(forKey: username)
            default:
                break
            }
            
            // Clean up newly imported tracking after processing
            self.newlyImportedChannels.remove(username)
        } catch {
            if error is TimeoutError {
                await channel.addLogFromManager("Thumbnail generation timed out after 30 seconds, moving to next channel")
                await FileLogger.shared.logThumbnailTimeout(channel: await channel.config.username)
            } else {
                await channel.addLogFromManager("Thumbnail generation failed during background backfill: \(error.localizedDescription)")
                await FileLogger.shared.log("Thumbnail backfill: unexpected error - \(error.localizedDescription)", channel: username, level: "WARN")
            }
            
            // Clean up newly imported tracking after error
            self.newlyImportedChannels.remove(username)
        }
    }

    private func checkPausedChannelStatuses() async {
        var pausedChannels: [(username: String, channel: Channel, lastOnlineAt: Int64?)] = []

        for (username, channel) in channels {
            let isAutoRecordEnabled = await channel.config.isAutoRecordEnabled
            let isInvalid = await channel.config.isInvalid
            if !isAutoRecordEnabled && !isInvalid {
                pausedChannels.append((username, channel, await channel.config.lastOnlineAt))
            }
        }

        guard !pausedChannels.isEmpty else { return }

        pausedChannels.sort { lhs, rhs in
            pausedStatusCheckPrecedes(
                (lhs.username, lhs.lastOnlineAt),
                (rhs.username, rhs.lastOnlineAt)
            )
        }

        let requestStats = await requestCoordinator.getStats()
        let concurrency = max(1, min(2, requestStats.maxConcurrent - 1))
        let startedAt = Date()
        await runPacedStatusChecks(
            pausedChannels.map(\.channel),
            maxConcurrent: concurrency,
            spacingNanoseconds: 500_000_000
        ) { [weak self] channel in
            await channel.refreshPausedOnlineStatus()
            await self?.noteBackgroundWorkerHeartbeat(.pausedStatus)
        }
        if !Task.isCancelled {
            await FileLogger.shared.log(
                "[manager] paused status sweep complete: channels=\(pausedChannels.count), duration=\(Int(Date().timeIntervalSince(startedAt)))s"
            )
        }
    }

    // MARK: - Embedded web server

    private func startWebServer() {
        let port = appConfig.webServerPort
        // Avoid redundant restart when port hasn't changed.
        if webServer != nil && webServerActivePort == port { return }

        webServer?.stop()
        webServer = nil
        webServerActivePort = 0

        let server = WebServer()

        server.getChannelInfos = { [weak self] in
            guard let self else { return [] }
            return await self.getAllChannelInfo()
        }
        server.pauseAction = { [weak self] username in
            guard let self else { return }
            await self.pauseChannel(username: username)
        }
        server.resumeAction = { [weak self] username in
            guard let self else { return }
            await self.resumeChannel(username: username)
        }
        server.getThumbnailPath = { [weak self] username in
            guard let self else { return nil }
            return await self.getChannelThumbnailPath(username: username)
        }
        server.getRecordingEnabled = { [weak self] in
            guard let self else { return true }
            return self.appConfig.recordingEnabled
        }
        server.setRecordingEnabled = { [weak self] enabled in
            guard let self else { return }
            self.appConfig.recordingEnabled = enabled
            self.saveAppConfig()
            await FileLogger.shared.log("[manager] recording globally \(enabled ? "enabled" : "disabled") via web interface")
        }
        server.requestManualRecordingAction = { [weak self] username in
            guard let self else { return }
            await self.requestManualRecording(username: username)
        }
        server.stopRecordingAction = { [weak self] username in
            guard let self else { return }
            await self.stopRecordingThisSession(username: username)
        }
        server.toggleAutoRecordAction = { [weak self] username in
            guard let self else { return }
            await self.toggleAutoRecord(username: username)
        }
        server.getRecordingQueueSnapshot = { [weak self] in
            guard let self else { return RecordingCoordinator.QueueSnapshot(activeUsernames: [], waitingUsernames: [], maxConcurrent: 1, recordingEnabled: true, isManualHoldEnabled: false) }
            return await self.getRecordingQueueSnapshot()
        }
        server.applyManualRecordingQueueAction = { [weak self] plan in
            guard let self else { return }
            await self.applyManualRecordingQueue(
                waitingOrder: plan.waitingOrder,
                rotateOutRecordings: plan.rotateOutRecordings,
                releaseHoldAfterApply: plan.releaseHoldAfterApply
            )
        }
        server.updateMaxConcurrentRecordingsAction = { [weak self] max in
            guard let self else { return }
            self.appConfig.maxConcurrentRecordings = max
            self.saveAppConfig()
            await self.recordingCoordinator.updateMaxConcurrent(max)
            await FileLogger.shared.log("[manager] updated max concurrent recordings to \(max) via web interface")
        }

        do {
            try server.start(port: UInt16(port))
            webServer = server
            webServerActivePort = port
        } catch {
            Task { await FileLogger.shared.log("[webserver] start failed on port \(port): \(error)", level: "WARN") }
        }
    }

    private func stopWebServer() {
        guard webServer != nil else { return }
        webServer?.stop()
        webServer = nil
        webServerActivePort = 0
        Task { await FileLogger.shared.log("[webserver] stopped") }
    }

    func getChannelThumbnailPath(username: String) async -> String? {
        guard let channel = channels[username] else { return nil }
        return await channel.thumbnailPath
    }
}

private struct TimeoutError: Error {}
