import Foundation
import XCTest
@testable import ChaturbateDVR

final class SinglePassRecordingTests: XCTestCase {
    func testSinglePassDefaultsOnAndPreservesSavedChoice() throws {
        XCTAssertTrue(AppConfig().singlePassRecordingEnabled)
        let decoder = JSONDecoder()
        XCTAssertTrue(try decoder.decode(AppConfig.self, from: Data("{}".utf8)).singlePassRecordingEnabled)
        XCTAssertFalse(try decoder.decode(AppConfig.self, from: Data(#"{"singlePassRecordingEnabled":false}"#.utf8)).singlePassRecordingEnabled)
        XCTAssertTrue(try decoder.decode(AppConfig.self, from: Data(#"{"singlePassRecordingEnabled":true}"#.utf8)).singlePassRecordingEnabled)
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
            playlist: playlist, userAgent: "test-agent", cookies: "session=test", workingPath: "/tmp/output.mp4"
        )

        for url in [playlist.playlistURL, playlist.audioPlaylistURL!] {
            let index = args.firstIndex(of: url)
            XCTAssertNotNil(index)
            guard let index, index >= 5 else { continue }
            XCTAssertEqual(Array(args[(index - 5)..<index]), [
                "-user_agent", "test-agent", "-headers", "Cookie: session=test\r\n", "-i"
            ])
        }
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
        enum PreviewError: Error { case launchFailed }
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
                throw PreviewError.launchFailed
            } cleanup: {
                if process.isRunning {
                    process.terminate()
                    process.waitUntilExit()
                }
            }
            XCTFail("Expected preview launch failure")
        } catch PreviewError.launchFailed {
            XCTAssertFalse(process.isRunning)
        }
    }
}
