import AppKit
import AVFoundation
import Foundation
import Vision

struct BreakScreenCandidate: Identifiable, Codable {
    let id: UUID
    let channel: String
    let path: String
    let seconds: Double
    let reason: String
    let text: String
    let imageData: Data
    let signature: [UInt8]

    init(channel: String, path: String, seconds: Double, reason: String, text: String, imageData: Data, signature: [UInt8]) {
        id = UUID()
        self.channel = channel
        self.path = path
        self.seconds = seconds
        self.reason = reason
        self.text = text
        self.imageData = imageData
        self.signature = signature
    }
}

private final class VisionResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?

    func set(_ value: Result<T, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() -> Result<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}

enum BreakScanError: LocalizedError, Equatable {
    case visionBusy
    case visionTimeout
    case invalidDuration
    case frameUnavailable
    case recordingChanged
    case fileMissing
    case noVideoTrack
    case noReadableFrames(String)

    var errorDescription: String? {
        switch self {
        case .visionBusy: return "Vision is busy. Try again after the current analysis finishes."
        case .visionTimeout: return "Vision did not finish in time. Its slot remains occupied until it finishes."
        case .invalidDuration: return "The recording has no usable duration."
        case .frameUnavailable: return "A frame could not be decoded."
        case .recordingChanged: return "The recording changed or became active during the scan."
        case .fileMissing: return "The recording file was not found. Its drive may be disconnected."
        case .noVideoTrack: return "The recording has no video track."
        case .noReadableFrames(let detail): return "No frames could be read from the end of this recording (\(detail))."
        }
    }
}

extension BreakScanError {
    /// Turns low-level AVFoundation/POSIX errors into text a person can act on.
    static func describe(_ error: Error) -> String {
        if let known = error as? BreakScanError { return known.localizedDescription }
        let nsError = error as NSError
        if nsError.domain == AVFoundationErrorDomain {
            switch nsError.code {
            case -11832, -11829, -11828, -11800:
                return "The recording could not be opened. It may be damaged, still being written, or on a disconnected drive."
            case -11819: return "The scan was interrupted."
            default: break
            }
        }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError {
            return BreakScanError.fileMissing.localizedDescription
        }
        return nsError.localizedFailureReason ?? error.localizedDescription
    }
}

private struct ScanFrame: Sendable {
    let signature: [UInt8]
    let text: String
    let matched: Bool
    let hasPerson: Bool
    let jpeg: Data
}

struct BreakScreenStaticRun {
    private var previous: (seconds: Double, signature: [UInt8], hasPerson: Bool)?
    private var start: Double?

    mutating func add(seconds: Double, signature: [UInt8], hasPerson: Bool) {
        if let previous, !previous.hasPerson, !hasPerson,
           Channel.breakScreenDifference(previous.signature, signature) <= 0.025 {
            if start == nil { start = previous.seconds }
        } else {
            start = nil
        }
        previous = (seconds, signature, hasPerson)
    }

    var duration: Double {
        guard let start, let previous else { return 0 }
        return previous.seconds - start
    }
}

enum BreakScreenScanner {
    static func vision<T: Sendable>(
        limiter: VisionWorkLimiter,
        timeout: TimeInterval = 10,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let box = VisionResultBox<T>()
        let key = UUID()
        let waitDeadline = Date().addingTimeInterval(30)
        while true {
            try Task.checkCancellation()
            if limiter.start(key: key, operation: {
                box.set(Result { try operation() })
            }) != nil { break }
            guard Date() < waitDeadline else { throw BreakScanError.visionBusy }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if let result = box.get() { return try result.get() }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw BreakScanError.visionTimeout
    }

    private static func inspect(_ image: CGImage, keywords: [String]) async throws -> ScanFrame {
        guard let signature = Channel.breakScreenSignature(from: image, width: 48, height: 27),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else {
            throw BreakScanError.frameUnavailable
        }
        let text = try await vision(limiter: .scanShared) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.revision = VNRecognizeTextRequestRevision3
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return (request.results ?? []).compactMap { observation -> String? in
                guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.45 else { return nil }
                return candidate.string
            }.joined(separator: "\n")
        }
        let hasPerson = try await vision(limiter: .scanShared) {
            let face = VNDetectFaceRectanglesRequest()
            let body = VNDetectHumanRectanglesRequest()
            body.upperBodyOnly = false
            let upperBody = VNDetectHumanRectanglesRequest()
            upperBody.upperBodyOnly = true
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([face, body, upperBody])
            return !(face.results?.isEmpty ?? true)
                || !(body.results?.isEmpty ?? true)
                || !(upperBody.results?.isEmpty ?? true)
        }
        return ScanFrame(
            signature: signature,
            text: text,
            matched: Channel.containsBreakScreenMessage(text, additionalKeywords: keywords),
            hasPerson: hasPerson,
            jpeg: jpeg
        )
    }

    static func scan(path: String, channel: String, tail: Int, interval: Int, keywords: [String]) async throws -> [BreakScreenCandidate] {
        guard FileManager.default.fileExists(atPath: path) else { throw BreakScanError.fileMissing }
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let containerDuration = try await asset.load(.duration).seconds
        guard containerDuration.isFinite, containerDuration > 0 else { throw BreakScanError.invalidDuration }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw BreakScanError.noVideoTrack }
        // The video track can end before the container (audio may run longer), so never seek past it.
        let videoRange = try await track.load(.timeRange)
        let videoEnd = videoRange.end.seconds
        let duration = videoEnd.isFinite && videoEnd > 0 ? min(containerDuration, videoEnd) : containerDuration
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let start = max(0, duration - Double(tail))
        let end = max(start, duration - 1.0)
        var seconds = start
        var staticRun = BreakScreenStaticRun()
        var last: (Double, ScanFrame)?
        var candidates: [BreakScreenCandidate] = []
        var hasOCRCandidate = false
        var frameFailures = 0
        var firstFrameError: Error?
        while true {
            try Task.checkCancellation()
            let image: CGImage?
            do {
                image = try await withTaskCancellationHandler {
                    try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
                } onCancel: {
                    generator.cancelAllCGImageGeneration()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                frameFailures += 1
                firstFrameError = firstFrameError ?? error
                image = nil
            }
            if let image {
                let frame = try await inspect(image, keywords: keywords)
                if frame.matched && !hasOCRCandidate {
                    candidates.append(candidate(path, channel, seconds, frame, "OCR break phrase"))
                    hasOCRCandidate = true
                }
                staticRun.add(seconds: seconds, signature: frame.signature, hasPerson: frame.hasPerson)
                last = (seconds, frame)
            }
            if seconds >= end { break }
            seconds = min(end, seconds + Double(interval))
        }
        guard last != nil else {
            throw BreakScanError.noReadableFrames(firstFrameError?.localizedDescription ?? "unknown error")
        }
        if let last, staticRun.duration >= 120 {
            candidates.append(candidate(path, channel, last.0, last.1, "Still without visible person for \(Int(staticRun.duration))s at end"))
        }
        return candidates
    }

    private static func candidate(_ path: String, _ channel: String, _ seconds: Double, _ frame: ScanFrame, _ reason: String) -> BreakScreenCandidate {
        BreakScreenCandidate(channel: channel, path: path, seconds: seconds, reason: reason,
                             text: frame.text, imageData: frame.jpeg, signature: frame.signature)
    }
}

@MainActor
final class BreakScreenScanModel: ObservableObject {
    private static weak var activeModel: BreakScreenScanModel?
    private struct CacheKey: Hashable {
        let path: String
        let channel: String
        let modifiedAt: Date
        let fileSize: Int64
        let tail: Int
        let interval: Int
        let keywords: [String]
    }

    enum Phase: Equatable {
        case idle, running, finished, cancelled
        case failed(String)
    }

    struct Outcome: Identifiable {
        enum Result: Equatable {
            case pending
            case clean
            case candidates(Int)
            case failed(String)
        }
        let id: String
        let fileName: String
        let channel: String
        var result: Result
        var cached = false
    }

    @Published private(set) var candidates: [BreakScreenCandidate] = []
    @Published private(set) var outcomes: [Outcome] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var isRunning = false
    @Published private(set) var progress = 0.0
    @Published private(set) var activity = ""
    private var task: Task<Void, Never>?
    private var cache: [CacheKey: [BreakScreenCandidate]] = [:]

    var failedOutcomes: [Outcome] {
        outcomes.filter { if case .failed = $0.result { return true } else { return false } }
    }

    var reviewedCount: Int {
        outcomes.filter { if case .clean = $0.result { return true } else if case .candidates = $0.result { return true } else { return false } }.count
    }

    var summary: String {
        let failed = failedOutcomes.count
        var text = "Reviewed \(reviewedCount) of \(outcomes.count) recordings"
        text += candidates.isEmpty ? "; no candidates found" : "; \(candidates.count) candidate\(candidates.count == 1 ? "" : "s") to review"
        if failed > 0 { text += "; \(failed) could not be read" }
        return text + "."
    }

    private func cacheKey(for entry: RecordingLedgerEntry, tail: Int, interval: Int, keywords: [String]) throws -> CacheKey {
        let attributes = try FileManager.default.attributesOfItem(atPath: entry.path)
        guard let date = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber else {
            throw BreakScanError.recordingChanged
        }
        return CacheKey(path: entry.path, channel: entry.channelUsername, modifiedAt: date,
                        fileSize: size.int64Value, tail: tail, interval: interval, keywords: keywords)
    }

    func cancel() { task?.cancel() }

    static func cancelAndWaitForShutdown() async {
        let task = activeModel?.task
        task?.cancel()
        await task?.value
    }

    private func setOutcome(_ index: Int, _ result: Outcome.Result, cached: Bool = false) {
        guard outcomes.indices.contains(index) else { return }
        outcomes[index].result = result
        outcomes[index].cached = cached
    }

    func start(manager: ChannelManager, channel: String?, limit: Int, tail: Int, interval: Int, force: Bool) {
        guard !isRunning else { return }
        guard ToolsWorkerGate.acquire() else {
            phase = .failed("Another Tools operation is already running. Wait for it to finish or cancel it.")
            return
        }
        Self.activeModel = self
        candidates = []
        outcomes = []
        progress = 0
        activity = "Loading recording library..."
        phase = .running
        isRunning = true
        let id = "break-scan-\(UUID().uuidString)"
        let center = MaintenanceTaskCenter.shared
        center.track(id: id, fileName: "Break screen scan", channel: channel ?? "All channels", kind: .breakScreenScan,
                     cancel: { [weak self] in Task { @MainActor in self?.cancel() } })
        center.markStarted(path: id, attempt: 1)
        task = Task { @MainActor in
            defer {
                isRunning = false
                task = nil
                ToolsWorkerGate.release()
                Self.activeModel = nil
            }
            let entries = await manager.getRecordingLibraryEntries(includeMissing: false)
                .filter { !$0.isActive && !$0.isFinalizing && !$0.isDiscarded && $0.fileExists
                    && (channel == nil || $0.channelUsername == channel)
                    && !LiveRecordingRegistry.shared.contains($0.path) }
                .sorted { $0.modifiedAt > $1.modifiedAt }
            let selected = Array(entries.prefix(limit))
            let keywords = manager.appConfig.breakScreenOCRKeywords
            outcomes = selected.map {
                Outcome(id: $0.path, fileName: URL(fileURLWithPath: $0.path).lastPathComponent,
                        channel: $0.channelUsername, result: .pending)
            }
            var completed = 0
            var jobs: [ToolsScanJob] = []
            var keys: [Int: CacheKey] = [:]
            @MainActor func advance(_ name: String) {
                completed += 1
                progress = selected.isEmpty ? 1 : Double(completed) / Double(selected.count)
                activity = "Reviewed \(completed) of \(selected.count): \(name)"
                center.setProgress(path: id, fraction: progress)
            }
            do {
                if selected.isEmpty {
                    phase = .finished
                    activity = ""
                    center.finish(path: id, outcome: .succeeded)
                    return
                }
                for (index, entry) in selected.enumerated() {
                    try Task.checkCancellation()
                    do {
                        guard !LiveRecordingRegistry.shared.contains(entry.path) else { throw BreakScanError.recordingChanged }
                        let key = try cacheKey(for: entry, tail: tail, interval: interval, keywords: keywords)
                        if !force, let cached = cache[key] {
                            candidates.append(contentsOf: cached)
                            setOutcome(index, cached.isEmpty ? .clean : .candidates(cached.count), cached: true)
                            advance(entry.channelUsername)
                        } else {
                            jobs.append(ToolsScanJob(index: index, path: entry.path, channel: entry.channelUsername))
                            keys[index] = key
                        }
                    } catch {
                        setOutcome(index, .failed(BreakScanError.describe(error)))
                        advance(entry.channelUsername)
                    }
                }
                if !jobs.isEmpty {
                    activity = "Starting isolated Tools worker..."
                    center.setStage(path: id, activity)
                    var pending = Set(jobs.map(\.index))
                    let request = ToolsScanRequest(version: 1, jobs: jobs, tail: tail, interval: interval, keywords: keywords)
                    try await ToolProcessRunner.run(request: request) { [self] event in
                        switch event.kind {
                        case .started:
                            activity = "Scanning \(jobs.count) recordings in the Tools worker."
                        case .fatal:
                            throw ToolProcessError.failed(event.message ?? "unknown error")
                        case .audit, .errorReport, .retention:
                            throw ToolProcessError.failed("unexpected audit response")
                        case .result, .failure:
                            guard let index = event.index, pending.remove(index) != nil,
                                  selected.indices.contains(index), let key = keys[index] else {
                                throw ToolProcessError.failed("invalid response from worker")
                            }
                            let entry = selected[index]
                            do {
                                if event.kind == .failure {
                                    throw ToolProcessError.failed(event.message ?? "unknown scan error")
                                }
                                guard let found = event.candidates,
                                      found.allSatisfy({ $0.path == entry.path && $0.channel == entry.channelUsername && $0.signature.count == 48 * 27 }),
                                      !LiveRecordingRegistry.shared.contains(entry.path),
                                      try cacheKey(for: entry, tail: tail, interval: interval, keywords: keywords) == key else {
                                    throw BreakScanError.recordingChanged
                                }
                                if cache.count >= 500 { cache.removeAll() }
                                cache[key] = found
                                candidates.append(contentsOf: found)
                                setOutcome(index, found.isEmpty ? .clean : .candidates(found.count))
                            } catch let error as ToolProcessError {
                                // Per-recording failures carry the worker's own message.
                                if case .failed(let message) = error {
                                    setOutcome(index, .failed(message))
                                } else {
                                    setOutcome(index, .failed(error.localizedDescription))
                                }
                            } catch {
                                setOutcome(index, .failed(BreakScanError.describe(error)))
                            }
                            advance(entry.channelUsername)
                        }
                    }
                    guard pending.isEmpty else { throw ToolProcessError.failed("worker exited before all recordings were reviewed") }
                }
                try Task.checkCancellation()
                activity = ""
                phase = .finished
                center.finish(path: id, outcome: .succeeded)
                if !failedOutcomes.isEmpty { center.flagWarning(path: id, reason: summary) }
            } catch is CancellationError {
                activity = ""
                phase = .cancelled
                center.finish(path: id, outcome: .cancelled("Cancelled by user"))
            } catch {
                let message = (error as? ToolProcessError).map { error -> String in
                    if case .failed(let reason) = error { return reason }
                    return error.localizedDescription
                } ?? error.localizedDescription
                activity = ""
                phase = .failed(message)
                center.finish(path: id, outcome: .failed(message))
            }
        }
    }
}
