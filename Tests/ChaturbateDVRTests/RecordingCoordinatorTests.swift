import XCTest
@testable import ChaturbateDVR

final class RecordingCoordinatorTests: XCTestCase {
    func testOptimizationArgumentsUseSelectedEncoderAndQuality() {
        let h264 = ChannelManager.optimizationArguments(
            inputPath: "/tmp/source.mp4",
            outputPath: "/tmp/output.mp4",
            options: RecordingOptimizationOptions(codec: .h264, crf: 22)
        )
        let hevc = ChannelManager.optimizationArguments(
            inputPath: "/tmp/source.mp4",
            outputPath: "/tmp/output.mp4",
            options: RecordingOptimizationOptions(codec: .hevc, crf: 24)
        )

        XCTAssertTrue(h264.contains("libx264"))
        XCTAssertTrue(hevc.contains("libx265"))
        XCTAssertTrue(h264.contains("22"))
        XCTAssertTrue(hevc.contains("24"))
        XCTAssertTrue(h264.contains("0:a:0?"))
        XCTAssertEqual(h264.suffix(2), ["+faststart", "/tmp/output.mp4"])
    }

    func testOptimizationAlwaysProducesMP4Output() {
        for sourceName in ["source-recording.mkv", "legacy-recording.ts", "recording.mov"] {
            let output = ChannelManager.makeOptimizationOutputURL(
                for: URL(fileURLWithPath: "/tmp/\(sourceName)")
            )

            XCTAssertEqual(output.pathExtension, "mp4")
            XCTAssertTrue(output.lastPathComponent.contains("_optimized_"))
        }
    }

    func testQueuedSlotEventuallyTimesOutAndIsRejected() async throws {
        let coordinator = RecordingCoordinator(maxConcurrent: 1, staleWaitTimeoutSeconds: 0.05)

        let firstGranted = await coordinator.acquireSlot(for: "first")
        XCTAssertTrue(firstGranted)

        let result = await withTimeout(seconds: 0.2) {
            await coordinator.acquireSlot(for: "second")
        }

        XCTAssertEqual(result, false)
    }

    func testBreakDetectedFragmentBelowRetentionThresholdIsDiscarded() {
        XCTAssertTrue(
            Channel.shouldDiscardRecordingFragmentForTermination(
                durationSeconds: 5,
                filesizeBytes: 64 * 1024,
                terminationReason: "break_detection"
            )
        )

        XCTAssertFalse(
            Channel.shouldDiscardRecordingFragmentForTermination(
                durationSeconds: 12,
                filesizeBytes: 512 * 1024,
                terminationReason: "break_detection"
            )
        )
    }

    func testBreakStateIsPreservedWhenSessionClosesForBreakDetection() {
        XCTAssertTrue(
            Channel.shouldPreserveBreakStateAfterSessionClose(terminationReason: "break_detection")
        )
        XCTAssertFalse(
            Channel.shouldPreserveBreakStateAfterSessionClose(terminationReason: nil)
        )
    }

    func testNoPersonBreakRecoveryRequiresThreePersonSamples() {
        XCTAssertFalse(
            Channel.shouldClearBreakRecovery(
                repeatedPersonSamples: 2,
                hasPerson: true,
                activeMotionSeconds: 10,
                staticFrameSeconds: 0,
                requiringRepeatedPersonEvidence: true
            )
        )
        XCTAssertTrue(
            Channel.shouldClearBreakRecovery(
                repeatedPersonSamples: 3,
                hasPerson: true,
                activeMotionSeconds: 10,
                staticFrameSeconds: 0,
                requiringRepeatedPersonEvidence: true
            )
        )
        XCTAssertTrue(
            Channel.shouldClearBreakRecovery(
                repeatedPersonSamples: 1,
                hasPerson: true,
                activeMotionSeconds: 10,
                staticFrameSeconds: 0,
                requiringRepeatedPersonEvidence: false
            )
        )
        XCTAssertFalse(
            Channel.shouldClearBreakRecovery(
                repeatedPersonSamples: 3,
                hasPerson: true,
                activeMotionSeconds: 10,
                staticFrameSeconds: 30,
                requiringRepeatedPersonEvidence: true
            )
        )
    }

    func testBreakDetectionHoldsAutomaticAndManualRecordingSessions() {
        XCTAssertTrue(
            Channel.shouldHoldRecordingSessionAfterBreak(
                breakEnforced: true,
                pendingReason: "Break detection: no person + minimal motion"
            )
        )
        XCTAssertTrue(
            Channel.shouldHoldRecordingSessionAfterBreak(
                breakEnforced: false,
                pendingReason: "Break hold: still waiting for clear person+motion recovery"
            )
        )
        XCTAssertFalse(
            Channel.shouldHoldRecordingSessionAfterBreak(
                breakEnforced: false,
                pendingReason: nil
            )
        )
    }

    func testNoPersonBreakRequiresConfirmedStaticFrames() {
        XCTAssertFalse(
            Channel.shouldEnforceNoPersonBreak(
                noPersonNoMotionSeconds: 510,
                staticFrameSeconds: 0,
                noPersonThresholdSeconds: 180
            )
        )
        XCTAssertTrue(
            Channel.shouldEnforceNoPersonBreak(
                noPersonNoMotionSeconds: 510,
                staticFrameSeconds: 45,
                noPersonThresholdSeconds: 180
            )
        )
    }

    func testStaticBreakDoesNotTriggerWhenPersonIsVisible() {
        XCTAssertTrue(
            Channel.shouldEnforceStaticBreak(
                staticFrameSeconds: 62,
                staticThresholdSeconds: 60,
                hasPerson: false
            )
        )
        XCTAssertFalse(
            Channel.shouldEnforceStaticBreak(
                staticFrameSeconds: 62,
                staticThresholdSeconds: 60,
                hasPerson: true
            )
        )
    }

    func testBreakScreenOCRDefaultKeywordsArePrepopulated() {
        let config = AppConfig()
        XCTAssertFalse(config.breakScreenOCRKeywords.isEmpty)
        XCTAssertEqual(config.breakScreenOCRTimeoutSeconds, 5)
        XCTAssertTrue(config.breakScreenOCRKeywords.contains("Livestream ending"))
        XCTAssertTrue(config.breakScreenOCRKeywords.contains("Thanks for watching"))
        XCTAssertTrue(config.breakScreenOCRKeywords.contains("I'm offline"))

        let migrated = try! JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"breakScreenOCRKeywords":[]}"#.utf8)
        )
        XCTAssertFalse(migrated.breakScreenOCRKeywords.isEmpty)
    }

    func testBreakScreenMessageDetection() {
        XCTAssertTrue(Channel.containsBreakScreenMessage("SHOW IS OVER - SEE YOU TOMORROW"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("Taking a break"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("BRB"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("We are back soon"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("Livestream Ending"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("THANKS FOR WATCHING"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("I WILL BE RIGHT BACK"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("tokens | stream is over"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("AFK for a bit", additionalKeywords: ["AFK for a bit"]))
        XCTAssertTrue(Channel.containsBreakScreenMessage("I WILL BE R1GHT BACK"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("B R B"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("8R8"))
        XCTAssertTrue(Channel.containsBreakScreenMessage("G0ING OFFL1NE"))
        XCTAssertFalse(Channel.containsBreakScreenMessage("Interactive live show"))
    }

    func testBreakScreenTemplateRoundTripsAndLegacyConfigHasNone() throws {
        let legacy = try JSONDecoder().decode(
            ChannelConfig.self,
            from: Data(#"{"username":"hanna_vic","framerate":30,"resolution":1080,"pattern":"x","maxDuration":0,"maxFilesize":0,"createdAt":1}"#.utf8)
        )
        XCTAssertNil(legacy.breakScreenTemplate)

        var config = ChannelConfig(username: "hanna_vic")
        config.breakScreenTemplate = BreakScreenTemplate(
            signature: [0, 64, 128, 255],
            source: .manual,
            capturedAt: 123
        )
        let decoded = try JSONDecoder().decode(
            ChannelConfig.self,
            from: JSONEncoder().encode(config)
        )
        XCTAssertEqual(decoded.breakScreenTemplate, config.breakScreenTemplate)
    }

    func testBreakScreenDifferenceToleratesSmallChangesButRejectsDifferentFrames() {
        let reference = [UInt8](repeating: 128, count: 1_296)
        let shifted = reference.enumerated().map { UInt8(128 + ($0.offset % 2) * 4) }
        let different = [UInt8](repeating: 10, count: reference.count)

        XCTAssertLessThan(Channel.breakScreenDifference(reference, shifted), 0.065)
        XCTAssertGreaterThan(Channel.breakScreenDifference(reference, different), 0.065)
        XCTAssertEqual(Channel.breakScreenDifference(reference, Array(reference.dropLast())), 1)
    }

    func testKnownBreakScreenPreflightOnlyGatesAutomaticRecordings() {
        XCTAssertTrue(Channel.shouldCheckKnownBreakScreenBeforeRecording(isManual: false))
        XCTAssertFalse(Channel.shouldCheckKnownBreakScreenBeforeRecording(isManual: true))
    }

    func testVisualBreakRecoveryWaitsForSavedScreenToDisappear() {
        XCTAssertTrue(
            Channel.shouldWaitForBreakScreenToDisappear(
                reason: "Break detection: saved screen matched"
            )
        )
        XCTAssertTrue(
            Channel.shouldWaitForBreakScreenToDisappear(
                reason: "Break detection: known screen or message before automatic recording"
            )
        )
        XCTAssertFalse(
            Channel.shouldWaitForBreakScreenToDisappear(
                reason: "Break detection: no person + minimal motion"
            )
        )
    }

    func testPausedStatusWaitOnlyWakesWhenRecordingIsReenabled() {
        XCTAssertTrue(
            Channel.shouldWakePausedStatusCheck(
                wasRecordingEnabled: false,
                isRecordingEnabled: true
            )
        )
        XCTAssertFalse(
            Channel.shouldWakePausedStatusCheck(
                wasRecordingEnabled: true,
                isRecordingEnabled: true
            )
        )
    }

    func testTransientRecordingFailuresBackOffBeforeForcingOffline() {
        XCTAssertFalse(
            Channel.shouldTreatTransientRecordingFailureAsOffline(
                consecutiveFailures: 3,
                failureWindowSeconds: 25
            )
        )

        XCTAssertFalse(
            Channel.shouldTreatTransientRecordingFailureAsOffline(
                consecutiveFailures: 5,
                failureWindowSeconds: 25
            )
        )

        XCTAssertTrue(
            Channel.shouldTreatTransientRecordingFailureAsOffline(
                consecutiveFailures: 6,
                failureWindowSeconds: 25
            )
        )
    }

    func testWaitingOfflineProbeRequiresMultipleConfirmationsBeforeMarkingOffline() {
        XCTAssertFalse(
            Channel.shouldTreatWaitingProbeFailureAsOffline(failureCount: 1, wasOnlineBeforeFailure: true)
        )
        XCTAssertFalse(
            Channel.shouldTreatWaitingProbeFailureAsOffline(failureCount: 2, wasOnlineBeforeFailure: true)
        )
        XCTAssertTrue(
            Channel.shouldTreatWaitingProbeFailureAsOffline(failureCount: 3, wasOnlineBeforeFailure: true)
        )
    }

    func testManualBreakOverrideIsTemporaryAndNotPersistedAcrossChannels() async {
        let config = ChannelConfig(username: "testuser")
        let appConfig = AppConfig()
        let requestCoordinator = RequestCoordinator(maxConcurrent: 2)
        let recordingRequestCoordinator = RequestCoordinator(maxConcurrent: 8)
        let recordingCoordinator = RecordingCoordinator(maxConcurrent: 1)
        let manualRecordingSlotManager = ManualRecordingSlotManager()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let recordingLedger = RecordingLedger(appFolder: directory)

        let channel = Channel(
            config: config,
            appConfig: appConfig,
            requestCoordinator: requestCoordinator,
            recordingRequestCoordinator: recordingRequestCoordinator,
            recordingCoordinator: recordingCoordinator,
            manualRecordingSlotManager: manualRecordingSlotManager,
            recordingLedger: recordingLedger
        )

        let initialInfo = await channel.getInfo()
        XCTAssertFalse(initialInfo.isManualBreakOverrideActive)

        await channel.setManualBreakOverrideEnabled(true)
        let enabledInfo = await channel.getInfo()
        XCTAssertTrue(enabledInfo.isManualBreakOverrideActive)

        let freshChannel = Channel(
            config: config,
            appConfig: appConfig,
            requestCoordinator: requestCoordinator,
            recordingRequestCoordinator: recordingRequestCoordinator,
            recordingCoordinator: recordingCoordinator,
            manualRecordingSlotManager: manualRecordingSlotManager,
            recordingLedger: recordingLedger
        )
        let freshInfo = await freshChannel.getInfo()
        XCTAssertFalse(freshInfo.isManualBreakOverrideActive)
    }

    func testAudioSyncRepairAppliesObservedAudioDelayForRetime() {
        let observedDelay = 0.875

        let filter = Channel.buildRetimedAudioFilter(
            audioInputIndex: 1,
            tempoAdjustment: nil,
            audioDelaySeconds: observedDelay
        )

        XCTAssertTrue(filter.contains("adelay=875|875"))
        XCTAssertTrue(filter.contains("aresample=async=1:first_pts=0"))
    }

    func testCleanupStaleFinalizingTempFilesRemovesDuplicateTempOutputs() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let sourceURL = tempDir.appendingPathComponent("recording.mp4")
        let staleTemp1 = tempDir.appendingPathComponent("recording_finalizing_aaa.mp4")
        let staleTemp2 = tempDir.appendingPathComponent("recording_audiosync_bbb.mp4")
        let activeTemp = tempDir.appendingPathComponent("recording_finalized.mp4")

        try "one".write(to: sourceURL, atomically: true, encoding: .utf8)
        try "stale1".write(to: staleTemp1, atomically: true, encoding: .utf8)
        try "stale2".write(to: staleTemp2, atomically: true, encoding: .utf8)
        try "active".write(to: activeTemp, atomically: true, encoding: .utf8)

        Channel.cleanupStaleFinalizingTempFiles(for: sourceURL.path)

        XCTAssertFalse(FileManager.default.fileExists(atPath: staleTemp1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleTemp2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeTemp.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    func testRecordingsLibrarySkipsImmediateDiskRescanWhenCachedDataIsFresh() {
        let now = Date()
        XCTAssertTrue(
            RecordingsLibraryView.shouldScheduleBackgroundDiskRescan(
                hasCachedEntries: false,
                lastDiskRescanAt: nil,
                now: now,
                force: false
            )
        )
        XCTAssertFalse(
            RecordingsLibraryView.shouldScheduleBackgroundDiskRescan(
                hasCachedEntries: true,
                lastDiskRescanAt: now.addingTimeInterval(-60),
                now: now,
                force: false
            )
        )
        XCTAssertTrue(
            RecordingsLibraryView.shouldScheduleBackgroundDiskRescan(
                hasCachedEntries: true,
                lastDiskRescanAt: now.addingTimeInterval(-10 * 60),
                now: now,
                force: false
            )
        )
    }

    func testSplitRecordingRejectsInvalidPoints() async throws {
        let manager = await MainActor.run { makeIsolatedManager() }

        do {
            _ = try await manager.splitRecording(path: "/tmp/does-not-exist.mp4", cutPoints: [])
            XCTFail("Expected invalid split points to be rejected")
        } catch RecordingEditError.invalidSplitPoints {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testNormalizedSplitPointsSortsAndValidatesCutPoints() throws {
        XCTAssertEqual(
            try ChannelManager.normalizedSplitPoints([30, 10, 20], durationSeconds: 40),
            [10, 20, 30]
        )

        XCTAssertThrowsError(
            try ChannelManager.normalizedSplitPoints([20, 20.005], durationSeconds: 40)
        ) { error in
            guard case RecordingEditError.invalidSplitPoints = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testCombineRecordingsRequiresMultipleValidInputs() async throws {
        let manager = await MainActor.run { makeIsolatedManager() }
        let singlePath = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("combine-single-test.mp4")
        try? FileManager.default.removeItem(at: singlePath)

        do {
            _ = try await manager.combineRecordings(paths: [singlePath.path], outputPath: nil, keepOriginals: true)
            XCTFail("Expected combine request with a single input to be rejected")
        } catch RecordingEditError.invalidSelection {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    func testRepairMaintenanceStartsForUnscannedRoot() {
        let manager = makeIsolatedManager()
        let outputPath = manager.appConfig.getOutputPath()

        XCTAssertTrue(manager.shouldStartRecordingRepairMaintenance(for: outputPath, forceRescan: false))
    }

    func testRepairPathsCanonicalizeSymlinksAndAliases() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let realDir = tempDir.appendingPathComponent("real")
        let aliasDir = tempDir.appendingPathComponent("alias")
        let fileName = "recording.mp4"

        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        let realFileURL = realDir.appendingPathComponent(fileName)
        try "stub".write(to: realFileURL, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: aliasDir, withDestinationURL: realDir)

        let realPath = realFileURL.path
        let aliasedPath = aliasDir.appendingPathComponent(fileName).path

        XCTAssertEqual(ChannelManager.canonicalRecordingPath(realPath), ChannelManager.canonicalRecordingPath(aliasedPath))
        XCTAssertEqual(ChannelManager.canonicalRecordingPath(realPath), realPath)
    }

    @MainActor
    func testInProgressManualRecordingsStayLockedFromPendingScan() {
        let manager = makeIsolatedManager()

        XCTAssertEqual(
            manager.recordingRepairState(for: "/tmp/manual-recording.mp4", fileExtension: "mp4", recordingStatus: "Active"),
            .unsupported
        )

        XCTAssertEqual(
            manager.recordingRepairState(for: "/tmp/cbdvr_inprogress_manual-recording.mp4", fileExtension: "mp4", recordingStatus: nil),
            .unsupported
        )

        XCTAssertEqual(
            manager.recordingRepairState(for: "/tmp/finalizing_manual-recording.mp4", fileExtension: "mp4", recordingStatus: "FINALIZING"),
            .unsupported
        )
    }

    @MainActor
    func testBulkTrashMovesFilesAndMarksMissingEntriesDeleted() async throws {
        let directory = makeIsolatedDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ledger = RecordingLedger(appFolder: directory)
        await ledger.initialize()

        let existingURL = directory.appendingPathComponent("existing.mp4")
        let missingURL = directory.appendingPathComponent("missing.mp4")
        try Data("recording".utf8).write(to: existingURL)

        let createdExistingID = await ledger.startRecording(
            channelUsername: "test",
            filePath: existingURL.path,
            workingFilePath: nil,
            container: "mp4",
            startedAt: Date()
        )
        let existingID = try XCTUnwrap(createdExistingID)
        await ledger.finishRecording(
            recordingID: existingID,
            endedAt: Date(),
            durationSeconds: 1,
            fileSizeBytes: 9,
            finalPath: existingURL.path,
            wasRemuxed: false,
            status: "completed"
        )

        let createdMissingID = await ledger.startRecording(
            channelUsername: "test",
            filePath: missingURL.path,
            workingFilePath: nil,
            container: "mp4",
            startedAt: Date()
        )
        let missingID = try XCTUnwrap(createdMissingID)
        await ledger.finishRecording(
            recordingID: missingID,
            endedAt: Date(),
            durationSeconds: 1,
            fileSizeBytes: 9,
            finalPath: missingURL.path,
            wasRemuxed: false,
            status: "missing"
        )

        let manager = ChannelManager(testingAppFolder: directory)
        let result = await manager.moveRecordingsToTrash(
            paths: [existingURL.path, missingURL.path, existingURL.path]
        )

        XCTAssertEqual(Set(result.movedPaths), [existingURL.path, missingURL.path])
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: existingURL.path))
        let existingDetail = await manager.getRecordingDetail(path: existingURL.path)
        let missingDetail = await manager.getRecordingDetail(path: missingURL.path)
        XCTAssertEqual(existingDetail?.status, "deleted")
        XCTAssertEqual(missingDetail?.status, "deleted")
    }

    @MainActor
    func testIsolatedManagerUsesItsOwnLedgerWithoutStartingRecovery() async throws {
        let directory = makeIsolatedDirectory()
        let ledger = RecordingLedger(appFolder: directory)
        let path = directory.appendingPathComponent("active.mp4").path
        let id = await ledger.startRecording(
            channelUsername: "test", filePath: path, workingFilePath: nil,
            container: "mp4", startedAt: Date(timeIntervalSince1970: 1)
        )
        XCTAssertNotNil(id)

        let manager = ChannelManager(testingAppFolder: directory)
        try await Task.sleep(nanoseconds: 100_000_000)
        let detail = await manager.getRecordingDetail(path: path)
        XCTAssertEqual(detail?.status, "active")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("recordings.sqlite").path))
    }

    @MainActor
    private func makeIsolatedManager() -> ChannelManager {
        ChannelManager(testingAppFolder: makeIsolatedDirectory())
    }

    private func makeIsolatedDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock {
            try FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func withTimeout<T>(seconds: TimeInterval, operation: @escaping () async -> T) async -> T? {
        let task = Task { await operation() }
        let timeoutTask = Task { () -> T? in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return nil
        }

        return await withTaskGroup(of: T?.self) { group in
            group.addTask { await task.value }
            group.addTask { await timeoutTask.value }
            return await group.next() ?? nil
        }
    }
}
