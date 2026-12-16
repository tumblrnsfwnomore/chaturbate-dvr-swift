import Foundation
import Network
import XCTest
@testable import ChaturbateDVR

private final class RelayFixtureServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var requests = 0

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    private func countRequest() {
        lock.lock()
        defer { lock.unlock() }
        requests += 1
    }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [self] connection in
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                    let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    self.countRequest()
                    let response: String
                    if request.contains("GET /missed.m3u8") {
                        response = "HTTP/1.1 403 Forbidden\r\nContent-Length: 18\r\nConnection: close\r\n\r\nw3: session_missed"
                    } else if request.contains("GET /stream-missed.m3u8") {
                        response = "HTTP/1.1 404 Not Found\r\nContent-Length: 17\r\nConnection: close\r\n\r\nw3: stream_missed"
                    } else if request.contains("GET /restricted.m3u8") {
                        response = "HTTP/1.1 403 Forbidden\r\nContent-Length: 21\r\nConnection: close\r\n\r\nw3: viewer_restricted"
                    } else if request.contains("GET /expired.m3u8") {
                        response = "HTTP/1.1 410 Gone\r\nContent-Length: 17\r\nConnection: close\r\n\r\nw3: cache_expired"
                    } else if request.contains("GET /failure") {
                        response = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    } else if request.lowercased().contains("range: bytes=2-4") {
                        response = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nContent-Range: bytes 2-4/10\r\nContent-Length: 3\r\nConnection: close\r\n\r\n234"
                    } else {
                        response = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    }
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
            }
            listener.start(queue: .global())
        }
    }

    func stop() {
        listener.cancel()
    }
}

final class SinglePassRecordingTests: XCTestCase {
    func testStreamDiagnosticIDsAreOpaqueAndStableOnlyWithinOneRun() {
        let first = StreamSessionDiagnostics(mode: .playerOnly)
        let second = StreamSessionDiagnostics(mode: .playerOnly)
        let disabled = StreamSessionDiagnostics()
        let source = "https://example.test/live.m3u8?token=secret"
        let initial = first.sourceID(for: source)
        let repeated = first.sourceID(for: source)
        let different = first.sourceID(for: source + "-other")
        let nextRun = second.sourceID(for: source)
        let disabledID = disabled.sourceID(for: source)
        XCTAssertNotNil(initial)
        XCTAssertEqual(initial, repeated)
        XCTAssertNotEqual(initial, different)
        XCTAssertNotEqual(initial, nextRun)
        XCTAssertNil(disabledID)
        XCTAssertNotNil(initial.flatMap(UUID.init(uuidString:)))
        first.setMode(.playerAndThumbnails)
        XCTAssertEqual(first.sourceID(for: source), initial)
        first.setMode(.off)
        XCTAssertNil(first.sourceID(for: source))
    }

    @MainActor
    func testStreamDiagnosticModePersistsAndRestores() async throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(AppConfig.self, from: Data("{}".utf8)).streamSessionDiagnosticMode, .off)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            StreamSessionDiagnostics.shared.setMode(.off)
            try? FileManager.default.removeItem(at: folder)
        }

        let manager = ChannelManager(testingAppFolder: folder)
        manager.setStreamSessionDiagnosticMode(.playerOnly)
        manager.setStreamSessionDiagnosticMode(.playerAndThumbnails)
        await manager.waitForAppConfigSave()
        let saved = try decoder.decode(AppConfig.self, from: Data(contentsOf: folder.appendingPathComponent("appconfig.json")))
        XCTAssertEqual(saved.streamSessionDiagnosticMode, .playerAndThumbnails)
        StreamSessionDiagnostics.shared.setMode(.off)
        let restored = ChannelManager(testingAppFolder: folder)
        XCTAssertEqual(restored.streamSessionDiagnosticMode, .playerAndThumbnails)
        XCTAssertEqual(StreamSessionDiagnostics.shared.currentMode, .playerAndThumbnails)
        restored.setStreamSessionDiagnosticMode(.off)
        await restored.waitForAppConfigSave()
        let disabled = ChannelManager(testingAppFolder: folder)
        XCTAssertEqual(disabled.streamSessionDiagnosticMode, .off)
        XCTAssertEqual(StreamSessionDiagnostics.shared.currentMode, .off)
    }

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

    func testLocalHLSRelayForwardsLowLatencyPlaylistParameters() throws {
        var target = URLComponents(string: "http://127.0.0.1/stream.m3u8")!
        target.queryItems = [
            URLQueryItem(name: "url", value: "https://example.test/live.m3u8?token=secret&_HLS_msn=old"),
            URLQueryItem(name: "_HLS_msn", value: "42"),
            URLQueryItem(name: "_HLS_part", value: "2"),
            URLQueryItem(name: "_HLS_skip", value: "YES"),
            URLQueryItem(name: "unexpected", value: "ignored")
        ]
        let upstream = try XCTUnwrap(LocalHLSRelay.upstreamURL(from: target))
        let query = try XCTUnwrap(URLComponents(string: upstream)?.queryItems)
        XCTAssertEqual(query, [
            URLQueryItem(name: "token", value: "secret"),
            URLQueryItem(name: "_HLS_msn", value: "42"),
            URLQueryItem(name: "_HLS_part", value: "2"),
            URLQueryItem(name: "_HLS_skip", value: "YES")
        ])
    }

    func testLocalHLSRelayForwardsByteRangesAndUpstreamFailures() async throws {
        let server = try RelayFixtureServer()
        let port = try await server.start()
        defer { server.stop() }
        let relay = LocalHLSRelay(httpClient: HTTPClient(config: AppConfig(), includeSessionCookies: false, backoff: HTTPRequestBackoff()))
        _ = try await relay.start()
        defer { relay.stop() }

        let mediaURL = try XCTUnwrap(URL(string: relay.localURL(for: "http://127.0.0.1:\(port)/video.mp4")))
        var request = URLRequest(url: mediaURL)
        request.setValue("bytes=2-4", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: request)
        let httpResponse = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(httpResponse.statusCode, 206)
        XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "Content-Range"), "bytes 2-4/10")
        XCTAssertEqual(data, Data("234".utf8))

        let failureURL = try XCTUnwrap(URL(string: relay.localURL(for: "http://127.0.0.1:\(port)/failure")))
        let (_, failureResponse) = try await URLSession.shared.data(from: failureURL)
        XCTAssertEqual((failureResponse as? HTTPURLResponse)?.statusCode, 502)
        XCTAssertNil(relay.recordingFailure)
    }

    func testRecordingRelayStopsForwardingAfterTerminalPlaylistFailure() async throws {
        for path in ["missed.m3u8", "stream-missed.m3u8", "restricted.m3u8", "expired.m3u8"] {
            let server = try RelayFixtureServer()
            let port = try await server.start()
            defer { server.stop() }
            let relay = LocalHLSRelay(
                httpClient: HTTPClient(config: AppConfig(), includeSessionCookies: false, backoff: HTTPRequestBackoff()),
                consumer: .recording
            )
            _ = try await relay.start()
            defer { relay.stop() }
            let url = try XCTUnwrap(URL(string: relay.localURL(for: "http://127.0.0.1:\(port)/\(path)")))

            for _ in 0..<4 {
                let (_, response) = try await URLSession.shared.data(from: url)
                XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
            }
            XCTAssertEqual(server.requestCount, 1, path)
            switch (path, relay.recordingFailure) {
            case ("missed.m3u8", .sessionMissed),
                 ("stream-missed.m3u8", .sessionMissed),
                 ("restricted.m3u8", .streamAccessExpired),
                 ("expired.m3u8", .streamAccessExpired):
                break
            default:
                XCTFail("Unexpected recording failure for \(path)")
            }
        }
    }

    func testExpiredMediaAccessTriggersRecordingSourceRefresh() {
        XCTAssertTrue(HTTPClient.isCacheExpired("w3: cache_expired\n"))
        XCTAssertFalse(HTTPClient.isCacheExpired("w3: viewer_restricted"))
        XCTAssertTrue(Channel.shouldRefreshRecordingSource(after: .streamAccessExpired))
        XCTAssertFalse(Channel.shouldRefreshRecordingSource(after: .networkError("Media playlist cache expired")))
    }

    func testRecordingRelayDoesNotLatchTransientServerErrors() async throws {
        let server = try RelayFixtureServer()
        let port = try await server.start()
        defer { server.stop() }
        let relay = LocalHLSRelay(
            httpClient: HTTPClient(config: AppConfig(), includeSessionCookies: false, backoff: HTTPRequestBackoff()),
            consumer: .recording
        )
        _ = try await relay.start()
        defer { relay.stop() }
        let url = try XCTUnwrap(URL(string: relay.localURL(for: "http://127.0.0.1:\(port)/failure")))
        for _ in 0..<2 {
            let (_, response) = try await URLSession.shared.data(from: url)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
        }
        XCTAssertEqual(server.requestCount, 2)
        XCTAssertNil(relay.recordingFailure)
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
