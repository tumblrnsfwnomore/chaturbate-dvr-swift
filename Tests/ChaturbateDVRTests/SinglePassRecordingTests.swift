import Foundation
import XCTest
@testable import ChaturbateDVR

final class SinglePassRecordingTests: XCTestCase {
    func testOfflineModeDefaultsOffAndRoundTrips() throws {
        let decoder = JSONDecoder()
        XCTAssertFalse(AppConfig().offlineMode)
        XCTAssertFalse(try decoder.decode(AppConfig.self, from: Data("{}".utf8)).offlineMode)

        var config = AppConfig()
        config.offlineMode = true
        let decoded = try decoder.decode(AppConfig.self, from: JSONEncoder().encode(config))
        XCTAssertTrue(decoded.offlineMode)
    }

    func testSinglePassDefaultsOnAndPreservesSavedChoice() throws {
        XCTAssertTrue(AppConfig().singlePassRecordingEnabled)
        let decoder = JSONDecoder()
        XCTAssertTrue(try decoder.decode(AppConfig.self, from: Data("{}".utf8)).singlePassRecordingEnabled)
        XCTAssertFalse(try decoder.decode(AppConfig.self, from: Data(#"{"singlePassRecordingEnabled":false}"#.utf8)).singlePassRecordingEnabled)
        XCTAssertTrue(try decoder.decode(AppConfig.self, from: Data(#"{"singlePassRecordingEnabled":true}"#.utf8)).singlePassRecordingEnabled)
    }

    func testStorageReserveDefaultsToTenGigabytesAndPreservesSavedChoice() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(AppConfig().minimumFreeSpaceGB, 10)
        XCTAssertEqual(try decoder.decode(AppConfig.self, from: Data("{}".utf8)).minimumFreeSpaceGB, 10)
        XCTAssertEqual(
            try decoder.decode(
                AppConfig.self,
                from: Data(#"{"minimumFreeSpaceGB":25}"#.utf8)
            ).minimumFreeSpaceGB,
            25
        )
    }

    func testStorageReserveBlocksOnlyBelowConfiguredThreshold() {
        let tenGB = RecordingStoragePolicy.minimumFreeSpaceBytes(for: 10)
        XCTAssertTrue(RecordingStoragePolicy.isBlocked(
            availableBytes: tenGB - 1,
            minimumFreeSpaceGB: 10
        ))
        XCTAssertFalse(RecordingStoragePolicy.isBlocked(
            availableBytes: tenGB,
            minimumFreeSpaceGB: 10
        ))
        XCTAssertFalse(RecordingStoragePolicy.isBlocked(
            availableBytes: 0,
            minimumFreeSpaceGB: 0
        ))
    }

    func testSplitAudioInputsBothReceiveAuthentication() {
        let playlist = Playlist(
            playlistURL: "https://example.test/video.m3u8",
            audioPlaylistURL: "https://example.test/audio.m3u8",
            rootURL: "https://example.test/",
            resolution: 720,
            framerate: 30,
            codecs: nil,
            audioLikelyPresent: true
        )
        let args = Channel.singlePassRecordingArguments(
            playlist: playlist,
            userAgent: "test-agent",
            cookies: "session=test",
            workingPath: "/tmp/output.mp4",
            previewPath: "/tmp/preview.jpg"
        )

        for url in [playlist.playlistURL, playlist.audioPlaylistURL!] {
            let index = args.firstIndex(of: url)
            XCTAssertNotNil(index)
            guard let index, index >= 9 else { continue }
            let inputOptions = Array(args[(index - 9)..<index])
            XCTAssertEqual(inputOptions.prefix(2), ["-user_agent", "test-agent"])
            XCTAssertEqual(inputOptions[2], "-headers")
            XCTAssertTrue(inputOptions[3].contains("Cookie: session=test\r\n"))
            XCTAssertTrue(inputOptions[3].contains("X-Requested-With: XMLHttpRequest\r\n"))
            XCTAssertTrue(inputOptions[3].contains("Cache-Control: no-cache\r\n"))
            XCTAssertEqual(Array(inputOptions.suffix(5)), [
                "-allowed_extensions", "ALL", "-f", "hls", "-i"
            ])
        }
    }

    func testSinglePassSharesOneVideoInputAcrossRecordingAndPreviewOutputs() {
        let playlist = Playlist(
            playlistURL: "https://example.test/video.m3u8?session=one",
            audioPlaylistURL: nil,
            rootURL: "https://example.test/",
            resolution: 1080,
            framerate: 30,
            codecs: nil,
            audioLikelyPresent: true
        )
        let args = Channel.singlePassRecordingArguments(
            playlist: playlist,
            userAgent: "test-agent",
            cookies: "",
            workingPath: "/tmp/output.mp4",
            previewPath: "/tmp/preview.jpg"
        )

        XCTAssertEqual(args.filter { $0 == playlist.playlistURL }.count, 1)
        XCTAssertTrue(args.contains("/tmp/output.mp4"))
        XCTAssertTrue(args.contains("/tmp/preview.jpg"))
        XCTAssertTrue(args.contains("-update"))
        XCTAssertTrue(args.contains("fps=1/5"))
    }

    func testSinglePass403FallsBackToSegmentedRecording() {
        XCTAssertTrue(Channel.shouldFallbackFromSinglePass(errorLines: [
            "Error opening input: Server returned 403 Forbidden (access denied)"
        ]))
        XCTAssertFalse(Channel.shouldFallbackFromSinglePass(errorLines: [
            "Input/output error",
            "Server returned 503 Service Unavailable"
        ]))
    }

    func testLocalHLSRelayRewritesVariantsInitSegmentsAndMedia() throws {
        let playlist = Data("""
        #EXTM3U
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:1.0,
        segment.m4s?token=test
        #EXT-X-MEDIA:TYPE=AUDIO,URI="audio.m3u8"
        """.utf8)

        let rewrittenData = LocalHLSRelay.rewritePlaylist(
            playlist,
            upstreamURL: "https://example.test/live/video.m3u8?session=secret",
            port: 12345
        )
        let rewritten = try XCTUnwrap(rewrittenData.flatMap { String(data: $0, encoding: .utf8) })

        XCTAssertTrue(rewritten.contains("http://127.0.0.1:12345/media.mp4"))
        XCTAssertTrue(rewritten.contains("http://127.0.0.1:12345/media.m4s"))
        XCTAssertTrue(rewritten.contains("http://127.0.0.1:12345/stream.m3u8"))
        XCTAssertTrue(rewritten.contains("segment.m4s"))
        XCTAssertTrue(rewritten.contains("token"))
    }

    func testSessionLimitsAccumulateAcrossFileRollovers() {
        var config = ChannelConfig(username: "test", maxSessionDuration: 1, maxSessionFilesize: 2)
        var progress = SinglePassSessionProgress()
        progress.beginFile()
        progress.observeFile(durationSeconds: 30, filesizeBytes: 900_000)
        progress.observeFile(durationSeconds: 40, filesizeBytes: 1_000_000)
        XCTAssertNil(Channel.sessionLimitReason(
            durationSeconds: progress.durationSeconds, filesizeBytes: progress.filesizeBytes, config: config
        ))

        progress.beginFile()
        progress.observeFile(durationSeconds: 20, filesizeBytes: 500_000)
        XCTAssertEqual(progress.filesizeBytes, 1_500_000)
        XCTAssertEqual(Channel.sessionLimitReason(
            durationSeconds: progress.durationSeconds, filesizeBytes: progress.filesizeBytes, config: config
        ), "1 minutes")

        config.maxSessionDuration = 0
        progress.observeFile(durationSeconds: 21, filesizeBytes: 1_097_152)
        XCTAssertEqual(Channel.sessionLimitReason(
            durationSeconds: progress.durationSeconds, filesizeBytes: progress.filesizeBytes, config: config
        ), "2 MB")
        config.maxSessionFilesize = 0
        XCTAssertNil(Channel.sessionLimitReason(
            durationSeconds: progress.durationSeconds, filesizeBytes: progress.filesizeBytes, config: config
        ))
    }

    func testStartupFailureCleansUpAlreadyStartedProcess() async throws {
        enum StartupError: Error { case launchFailed }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        do {
            try await withSinglePassCleanup {
                try process.run()
                XCTAssertTrue(process.isRunning)
                throw StartupError.launchFailed
            } cleanup: {
                if process.isRunning {
                    process.terminate()
                    process.waitUntilExit()
                }
            }
            XCTFail("Expected preview launch failure")
        } catch StartupError.launchFailed {
            XCTAssertFalse(process.isRunning)
        }
    }
}
