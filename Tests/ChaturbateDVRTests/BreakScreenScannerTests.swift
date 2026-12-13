import XCTest
import AVFoundation
@testable import ChaturbateDVR

final class BreakScreenScannerTests: XCTestCase {
    private final class OrderRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []

        func append(_ value: Int) {
            lock.lock()
            values.append(value)
            lock.unlock()
        }

        var snapshot: [Int] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    private func hasSignal(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now()) == .success
    }

    func testStillRunMustRemainPersonFreeAndStableToTheEnd() {
        let still = [UInt8](repeating: 128, count: 48 * 27)
        let changed = [UInt8](repeating: 0, count: 48 * 27)
        var run = BreakScreenStaticRun()
        run.add(seconds: 0, signature: still, hasPerson: false)
        run.add(seconds: 120, signature: still, hasPerson: false)
        XCTAssertEqual(run.duration, 120)
        run.add(seconds: 135, signature: still, hasPerson: true)
        XCTAssertEqual(run.duration, 0)
        run.add(seconds: 150, signature: still, hasPerson: false)
        run.add(seconds: 270, signature: still, hasPerson: false)
        XCTAssertEqual(run.duration, 120)
        run.add(seconds: 285, signature: changed, hasPerson: false)
        XCTAssertEqual(run.duration, 0)
    }

    func testOCRLearningRequiresConsecutiveSimilarMatchedFrames() {
        let still = [UInt8](repeating: 128, count: 48 * 27)
        let changed = [UInt8](repeating: 0, count: 48 * 27)
        var tracker = BreakScreenOCRMatchTracker()
        XCTAssertFalse(tracker.record(matched: true, signature: still, threshold: 0.065))
        XCTAssertFalse(tracker.record(matched: true, signature: changed, threshold: 0.065))
        XCTAssertTrue(tracker.record(matched: true, signature: changed, threshold: 0.065))
        XCTAssertFalse(tracker.record(matched: false, signature: nil, threshold: 0.065))
        XCTAssertEqual(tracker.count, 0)
        XCTAssertFalse(tracker.record(matched: true, signature: changed, threshold: 0.065))
        tracker.reset()
        XCTAssertFalse(tracker.record(matched: true, signature: changed, threshold: 0.065))
    }

    func testTimedOutVisionKeepsItsSlotUntilWorkFinishes() async throws {
        let limiter = VisionWorkLimiter(limit: 1)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        do {
            _ = try await BreakScreenScanner.vision(limiter: limiter, timeout: 0.1) {
                entered.signal()
                release.wait()
                return true
            }
            XCTFail("Expected a timeout")
        } catch BreakScanError.visionTimeout {
            XCTAssertEqual(entered.wait(timeout: .now()), .success)
            XCTAssertEqual(limiter.snapshot(key: UUID()).active, 1)
        }
    }

    func testCancellingScanDoesNotReleaseRunningVisionWork() async throws {
        let limiter = VisionWorkLimiter(limit: 1)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let task = Task {
            try await BreakScreenScanner.vision(limiter: limiter) {
                entered.signal()
                release.wait()
                return true
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while !hasSignal(entered) {
            guard Date() < deadline else {
                XCTFail("Vision work did not start")
                task.cancel()
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(limiter.snapshot(key: UUID()).active, 1)
        }
    }

    func testVisionQueueStartsWorkInReservationOrder() async throws {
        let limiter = VisionWorkLimiter(limit: 1)
        let releaseFirst = DispatchSemaphore(value: 0)
        let firstStarted = expectation(description: "first started")
        let secondStarted = expectation(description: "second started")
        let thirdStarted = expectation(description: "third started")
        let first = try XCTUnwrap(limiter.start(key: UUID()) {
            firstStarted.fulfill()
            releaseFirst.wait()
            return 1
        })
        await fulfillment(of: [firstStarted], timeout: 1)

        let order = OrderRecorder()
        async let secondResult = limiter.enqueue(key: UUID()) {
            order.append(2)
            secondStarted.fulfill()
            return 2
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        async let thirdResult = limiter.enqueue(key: UUID()) {
            order.append(3)
            thirdStarted.fulfill()
            return 3
        }

        releaseFirst.signal()
        let firstValue = await first.value
        XCTAssertEqual(firstValue, 1)
        let secondOptional = await secondResult
        let thirdOptional = await thirdResult
        let second = try XCTUnwrap(secondOptional)
        let third = try XCTUnwrap(thirdOptional)
        let secondValue = await second.value
        let thirdValue = await third.value
        XCTAssertEqual(secondValue, 2)
        XCTAssertEqual(thirdValue, 3)
        await fulfillment(of: [secondStarted, thirdStarted], timeout: 1)
        XCTAssertEqual(order.snapshot, [2, 3])
    }

    func testScanVisionWorkDoesNotOccupyLiveVisionSlots() async throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let scan = Task {
            try await BreakScreenScanner.vision(limiter: .scanShared) {
                started.signal()
                release.wait()
                return true
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while !hasSignal(started) {
            guard Date() < deadline else {
                scan.cancel()
                XCTFail("Scan Vision work did not start")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let liveOCR = try XCTUnwrap(VisionWorkLimiter.ocrShared.start(key: UUID()) { true })
        let livePerson = try XCTUnwrap(VisionWorkLimiter.shared.start(key: UUID()) { true })
        let ocrCompleted = await liveOCR.value
        let personCompleted = await livePerson.value
        XCTAssertTrue(ocrCompleted)
        XCTAssertTrue(personCompleted)
        scan.cancel()
        do {
            _ = try await scan.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(VisionWorkLimiter.scanShared.snapshot(key: UUID()).active, 1)
        }
    }

    @MainActor
    func testScanFindsSustainedStillInTemporaryRecording() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("still.mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 160,
            AVVideoHeightKey: 90
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 160,
            kCVPixelBufferHeightKey as String: 90
        ])
        XCTAssertTrue(writer.canAdd(input))
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for seconds in [0, 45, 90, 135] {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData {
                guard Date() < deadline, writer.status == .writing else {
                    XCTFail(writer.error?.localizedDescription ?? "Writer did not become ready")
                    return
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            var buffer: CVPixelBuffer?
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer), kCVReturnSuccess)
            let pixelBuffer = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                memset(base, 128, CVPixelBufferGetDataSize(pixelBuffer))
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            XCTAssertTrue(adaptor.append(pixelBuffer, withPresentationTime: CMTime(seconds: Double(seconds), preferredTimescale: 600)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: 140, preferredTimescale: 600))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        let preview = ChannelPreviewCapture()
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        preview.attach(to: item, player: player)
        player.isMuted = true
        player.play()
        defer { player.pause(); preview.reset() }
        let frameDeadline = Date().addingTimeInterval(10)
        var previewFrame: CGImage?
        while previewFrame == nil && Date() < frameDeadline {
            previewFrame = preview.image(thumbnailPath: nil)
            if previewFrame == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertNotNil(previewFrame, "Could not capture a frame from the playing video")
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("ChaturbateDVR")
        let request = ToolsScanRequest(version: 1, jobs: [ToolsScanJob(index: 0, path: url.path, channel: "test")],
                                       tail: 300, interval: 30, keywords: [])
        var candidates: [BreakScreenCandidate] = []
        var workerPID: Int32?
        try await ToolProcessRunner.run(request: request, executable: executable) { event in
            if event.kind == .started { workerPID = event.processID }
            if event.kind == .result { candidates = event.candidates ?? [] }
            if event.kind == .fatal || event.kind == .failure {
                XCTFail(event.message ?? "Worker failed")
            }
        }
        XCTAssertNotNil(workerPID)
        XCTAssertNotEqual(workerPID, getpid())
        XCTAssertEqual(candidates.count, 1)
        XCTAssertTrue(candidates[0].reason.hasPrefix("Still without visible person"))
        XCTAssertEqual(candidates[0].signature.count, 48 * 27)
        XCTAssertFalse(candidates[0].imageData.isEmpty)

        let started = expectation(description: "Tools worker started")
        var cancellingWorkerPID: Int32?
        let cancellationRequest = ToolsScanRequest(version: 1, jobs: request.jobs, tail: 300, interval: 5, keywords: [])
        let running = Task {
            try await ToolProcessRunner.run(request: cancellationRequest, executable: executable) { event in
                if event.kind == .started {
                    cancellingWorkerPID = event.processID
                    started.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: 10)
        running.cancel()
        do {
            try await running.value
            XCTFail("Expected worker cancellation")
        } catch is CancellationError {
            let pid = try XCTUnwrap(cancellingWorkerPID)
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }
}
