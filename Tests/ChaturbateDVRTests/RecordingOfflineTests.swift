import Foundation
import Network
import WebKit
import XCTest
@testable import ChaturbateDVR

private final class RoomStatusServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var online = false
    private var roomStatus = "offline"
    private var httpStatus = 200
    private var banned = false
    private var bannedOnlyForXHR = false
    private var requestCookieHeaders: [String] = []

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
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] requestData, _, _, _ in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    self.lock.lock()
                    let online = self.online
                    let roomStatus = self.roomStatus
                    let httpStatus = self.httpStatus
                    let banned = self.banned
                    let bannedOnlyForXHR = self.bannedOnlyForXHR
                    self.lock.unlock()
                    let request = requestData.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    let cookieHeader = request
                        .components(separatedBy: "\r\n")
                        .first(where: { $0.localizedCaseInsensitiveContains("Cookie:") }) ?? ""
                    self.lock.lock()
                    self.requestCookieHeaders.append(cookieHeader)
                    self.lock.unlock()
                    let isXHR = request.localizedCaseInsensitiveContains("X-Requested-With: XMLHttpRequest")
                    let dossier: String
                    if online {
                        dossier = #"\u007b\u0022hls_source\u0022:\u0022http://127.0.0.1/live.m3u8\u0022\u007d"#
                    } else {
                        dossier = #"\u007b\u0022room_status\u0022:\u0022"# + roomStatus + #"\u0022,\u0022hls_source\u0022:\u0022\u0022\u007d"#
                    }
                    let body = (banned && (!bannedOnlyForXHR || isXHR))
                        ? #"{"denied_message":"Access denied. This room has been banned."}"#
                        : #"window.initialRoomDossier = ""# + dossier + #"";"#
                    let statusText = httpStatus == 403 ? "Forbidden" : "OK"
                    let response = "HTTP/1.1 \(httpStatus) \(statusText)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
            }
            listener.start(queue: .global())
        }
    }

    func setOnline(_ value: Bool = true) {
        lock.lock()
        online = value
        roomStatus = value ? "public" : "offline"
        lock.unlock()
    }

    func setPrivate(_ value: Bool = true) {
        lock.lock()
        online = false
        roomStatus = value ? "private" : "offline"
        lock.unlock()
    }

    func setAway(_ value: Bool = true) {
        lock.lock()
        online = false
        roomStatus = value ? "away" : "offline"
        lock.unlock()
    }

    func setRoomStatus(_ value: String) {
        lock.lock()
        online = false
        roomStatus = value
        lock.unlock()
    }

    func setHTTPStatus(_ value: Int) {
        lock.lock()
        httpStatus = value
        lock.unlock()
    }

    func cookieHeaders() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return requestCookieHeaders
    }

    func setBanned(_ value: Bool = true) {
        lock.lock()
        banned = value
        lock.unlock()
    }

    func setBannedOnlyForXHR(_ value: Bool = true) {
        lock.lock()
        bannedOnlyForXHR = value
        lock.unlock()
    }

    func stop() {
        listener.cancel()
    }
}

final class RecordingOfflineTests: XCTestCase {
    func testDuplicateChaturbateCookiesDoNotCrashAndPreferCanonicalDomain() {
        let hostOnly = HTTPCookie(properties: [
            .domain: "chaturbate.com",
            .path: "/",
            .name: "sessionid",
            .value: "host-only",
        ])!
        let canonical = HTTPCookie(properties: [
            .domain: ".chaturbate.com",
            .path: "/",
            .name: "sessionid",
            .value: "canonical",
        ])!
        let unrelated = HTTPCookie(properties: [
            .domain: ".notchaturbate.com",
            .path: "/",
            .name: "sessionid",
            .value: "unrelated",
        ])!

        let merged = mergeChaturbateCookies([hostOnly, canonical, unrelated])
        XCTAssertEqual(merged["sessionid"], "canonical")
    }

    func testAllNonPublicRoomStatusesAreClassified() async throws {
        let privateStatuses = ["private", "private_watching", "private_spying", "private_requesting"]
        for status in privateStatuses {
            try await assertRoomStatus(status, classifiedAs: ChaturbateError.privateStream)
        }

        try await assertRoomStatus("away", classifiedAs: ChaturbateError.channelAway)
        try await assertRoomStatus("hidden", classifiedAs: ChaturbateError.channelHidden)
        try await assertRoomStatus("hidden_watching", classifiedAs: ChaturbateError.channelHidden)
        try await assertRoomStatus("offline", classifiedAs: ChaturbateError.channelOffline)
        try await assertRoomStatus("password protected", classifiedAs: ChaturbateError.channelOffline)
    }

    func testRoomPage403IsClassifiedAsOffline() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setRoomStatus("private")
        server.setHTTPStatus(403)

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let client = ChaturbateClient(config: config)

        do {
            _ = try await client.getStream(username: "password-room")
            XCTFail("Expected a forbidden room page to be unavailable")
        } catch ChaturbateError.channelOffline {
            // Expected.
        } catch {
            XCTFail("Expected channelOffline, got \(error)")
        }
    }

    func testHTTP429IsReportedAsRateLimitAndStartsCooldown() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setHTTPStatus(429)
        let backoff = HTTPRequestBackoff(baseDelay: 10, maximumDelay: 300)
        let client = HTTPClient(config: AppConfig(), backoff: backoff)

        do {
            _ = try await client.getData("http://127.0.0.1:\(port)/room")
            XCTFail("Expected a rate limit error")
        } catch ChaturbateError.rateLimited {
            let state = await backoff.state()
            XCTAssertEqual(state.consecutiveFailureRounds, 1)
        } catch {
            XCTFail("Expected rateLimited, got \(error)")
        }
    }

    func testMedia403IsNotReportedAsCloudflareBlock() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setHTTPStatus(403)
        let backoff = HTTPRequestBackoff(baseDelay: 10, maximumDelay: 300)
        let client = HTTPClient(config: AppConfig(), backoff: backoff)

        do {
            _ = try await client.getData("http://127.0.0.1:\(port)/playlist.m3u8")
            XCTFail("Expected a media error")
        } catch ChaturbateError.mediaForbidden {
            let state = await backoff.state()
            XCTAssertEqual(state.consecutiveFailureRounds, 0)
        } catch {
            XCTFail("Expected media network error, got \(error)")
        }

        func testMediaStreamMissedIsRecognizedAsEndedSession() {
            XCTAssertTrue(HTTPClient.isStreamMissed("w3: stream_missed\n"))
            XCTAssertFalse(HTTPClient.isStreamMissed("w3: cache_expired"))
        }
    }

    func testPrivateRoomIsKeptDistinctFromOffline() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setPrivate()

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let client = ChaturbateClient(config: config)

        do {
            _ = try await client.getStream(username: "wasianbby")
            XCTFail("Expected a private stream error")
        } catch ChaturbateError.privateStream {
            // Expected.
        } catch {
            XCTFail("Expected privateStream, got \(error)")
        }

        let channel = Channel(
            config: ChannelConfig(isAutoRecordEnabled: false, username: "wasianbby"),
            appConfig: config,
            requestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(
                appFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
        )

        await channel.refreshChannelStatus()
        let becamePrivate = await waitForChannel(channel) { $0.isPrivate }
        let info = await channel.getInfo()
        XCTAssertTrue(becamePrivate)
        XCTAssertFalse(info.isOnline)
        XCTAssertFalse(info.isInvalid)
        XCTAssertNil(info.liveStreamURL)
        await channel.shutdownForTermination()
    }

    func testPublicStreamProbeUsesAnonymousSessionEvenWhenConfiguredLoggedIn() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setOnline()

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        config.inAppCookies = ["sessionid": "saved-session", "csrftoken": "saved-csrf"]

        let sharedCookie = HTTPCookie(properties: [
            .domain: "127.0.0.1",
            .path: "/",
            .name: "sessionid",
            .value: "shared-jar-session",
        ])!
        HTTPCookieStorage.shared.setCookie(sharedCookie)
        defer { HTTPCookieStorage.shared.deleteCookie(sharedCookie) }

        let client = ChaturbateClient(config: config)

        let stream = try await client.getStream(username: "public-room")
        XCTAssertFalse(stream.hlsSource.isEmpty)
        XCTAssertTrue(server.cookieHeaders().allSatisfy { $0.isEmpty })
    }

    func testPausedStatusProbeDoesNotRequestHTMLFallback() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setOnline(false)

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let client = ChaturbateClient(config: config)

        do {
            _ = try await client.getStream(
                username: "offline-room",
                allowHTMLFallback: false
            )
            XCTFail("Expected an offline channel")
        } catch ChaturbateError.channelOffline {
            XCTAssertEqual(server.cookieHeaders().count, 1)
        } catch {
            XCTFail("Expected channelOffline, got \(error)")
        }
    }

    func testPlaybackRefreshDoesNotReuseCachedSourceAfterOfflineProbe() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setOnline()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let channel = Channel(
            config: ChannelConfig(isAutoRecordEnabled: false, username: "fixture"),
            appConfig: config,
            requestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(appFolder: folder)
        )
        await channel.refreshPausedOnlineStatus(bypassRateLimit: true)
        let initial = await channel.getInfo()
        XCTAssertTrue(initial.isOnline)
        XCTAssertNotNil(initial.liveStreamURL)

        server.setOnline(false)
        let failedRefresh = await channel.refreshLiveStreamURLForPlayback()
        XCTAssertNil(failedRefresh)
        let afterFailure = await channel.getInfo()
        XCTAssertTrue(afterFailure.isOnline)
        XCTAssertEqual(afterFailure.liveStreamURL, initial.liveStreamURL)

        server.setOnline()
        let fresh = await channel.refreshLiveStreamURLForPlayback()
        XCTAssertNotNil(fresh)
        await channel.shutdownForTermination()
    }

    func testPausedStatusProbeConfirmsBannedXHRWithHTML() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setOnline()
        server.setBanned()
        server.setBannedOnlyForXHR()
        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let client = ChaturbateClient(config: config)

        let stream = try await client.getStream(username: "room", allowHTMLFallback: false)
        XCTAssertFalse(stream.hlsSource.isEmpty)
        XCTAssertEqual(server.cookieHeaders().count, 2)
    }

    func testAwayRoomIsKeptDistinctFromOffline() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setAway()

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let client = ChaturbateClient(config: config)

        do {
            _ = try await client.getStream(username: "wasianbby")
            XCTFail("Expected an away error")
        } catch ChaturbateError.channelAway {
            // Expected.
        } catch {
            XCTFail("Expected channelAway, got \(error)")
        }

        let channel = Channel(
            config: ChannelConfig(isAutoRecordEnabled: false, username: "wasianbby"),
            appConfig: config,
            requestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(
                appFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
        )

        await channel.refreshChannelStatus()
        let becameAway = await waitForChannel(channel) { $0.isAway }
        let info = await channel.getInfo()
        XCTAssertTrue(becameAway)
        XCTAssertFalse(info.isOnline)
        XCTAssertFalse(info.isPrivate)
        XCTAssertFalse(info.isInvalid)
        await channel.shutdownForTermination()
    }

    func testHiddenRoomIsKeptDistinctFromOffline() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setRoomStatus("hidden")

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let channel = Channel(
            config: ChannelConfig(isAutoRecordEnabled: false, username: "hidden"),
            appConfig: config,
            requestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(
                appFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
        )

        await channel.refreshChannelStatus()
        let becameHidden = await waitForChannel(channel) { $0.isHidden }
        let info = await channel.getInfo()
        XCTAssertTrue(becameHidden)
        XCTAssertFalse(info.isOnline)
        XCTAssertFalse(info.isPrivate)
        XCTAssertFalse(info.isAway)
        XCTAssertFalse(info.isInvalid)
        await channel.shutdownForTermination()
    }

    func testBannedRoomIsClassifiedAsChannelBanned() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setBanned()

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let client = ChaturbateClient(config: config)

        do {
            _ = try await client.getStream(username: "florafitch")
            XCTFail("Expected a banned channel error")
        } catch ChaturbateError.channelBanned {
            // Expected.
        } catch {
            XCTFail("Expected channelBanned, got \(error)")
        }
    }

    func testBannedRoomMarksChannelInvalid() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setBanned()

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let channel = Channel(
            config: ChannelConfig(isAutoRecordEnabled: false, username: "florafitch"),
            appConfig: config,
            requestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(
                appFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
        )

        await channel.refreshChannelStatus()
        let markedInvalid = await waitForChannel(channel) { $0.isInvalid }
        XCTAssertTrue(markedInvalid)
        let info = await channel.getInfo()
        XCTAssertEqual(info.invalidReason, .banned)
        await channel.shutdownForTermination()
    }

    func testRefreshRecoversFromMisleadingXHRBan() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setBanned()

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let channel = Channel(
            config: ChannelConfig(isAutoRecordEnabled: false, username: "letiziafulkers1"),
            appConfig: config,
            requestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(
                appFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
        )

        await channel.refreshChannelStatus()
        let markedInvalid = await waitForChannel(channel) { $0.isInvalid }
        XCTAssertTrue(markedInvalid)

        server.setOnline()
        server.setBannedOnlyForXHR()
        await channel.refreshChannelStatus()
        let recovered = await waitForChannel(channel) { $0.isOnline && !$0.isInvalid }
        XCTAssertTrue(recovered)
        await channel.shutdownForTermination()
    }

    func testMedia403IsNotClassifiedAsPrivateRoomStatus() {
        XCTAssertTrue(HTTPClient.isMediaURL(URL(string: "https://edge.example/live/playlist.m3u8")))
        XCTAssertTrue(HTTPClient.isMediaURL(URL(string: "https://edge.example/hls/segment.ts")))
        XCTAssertFalse(HTTPClient.isMediaURL(URL(string: "https://chaturbate.example/roomname")))
        XCTAssertTrue(HTTPClient.isViewerRestricted("w3: viewer_restricted\n"))
        XCTAssertFalse(HTTPClient.isViewerRestricted("w3: Forbidden"))
        XCTAssertTrue(HTTPClient.isSessionMissed("w3: session_missed\n"))
        XCTAssertFalse(HTTPClient.isSessionMissed("w3: session_duplicated"))
        XCTAssertTrue(HTTPClient.shouldAttachSessionCookies(
            to: URL(string: "https://chaturbate.com/room/")!,
            appDomain: "https://chaturbate.com/"
        ))
        XCTAssertTrue(HTTPClient.shouldAttachSessionCookies(
            to: URL(string: "https://api.chaturbate.com/room-list/")!,
            appDomain: "https://chaturbate.com/"
        ))
        XCTAssertFalse(HTTPClient.shouldAttachSessionCookies(
            to: URL(string: "https://edge1-lax.live.mmcdn.com/playlist.m3u8")!,
            appDomain: "https://chaturbate.com/"
        ))
        XCTAssertTrue(HTTPClient.isMMCDNURL(
            URL(string: "https://edge1-lax.live.mmcdn.com/playlist.m3u8")!
        ))
        XCTAssertTrue(HTTPClient.isMMCDNURL(
            URL(string: "https://live.mmcdn.com/segment.m4s")!
        ))
        XCTAssertFalse(HTTPClient.isMMCDNURL(
            URL(string: "https://live.mmcdn.com.evil.example/playlist.m3u8")!
        ))
        XCTAssertFalse(HTTPClient.isMMCDNURL(
            URL(string: "http://edge.live.mmcdn.com/playlist.m3u8")!
        ))
        XCTAssertTrue(HTTPClient.isAuthenticationRedirect(
            URL(string: "https://chaturbate.com/auth/login/?next=/followed-cams/")!
        ))
        XCTAssertFalse(HTTPClient.isAuthenticationRedirect(
            URL(string: "https://chaturbate.com/followed-cams/")!
        ))
        XCTAssertTrue(HTTPClient.isPasswordRoomLoginRedirect(
            URL(string: "https://chaturbate.com/auth/login/?next=/roomlogin/password-room/")!
        ))
        XCTAssertFalse(HTTPClient.isPasswordRoomLoginRedirect(
            URL(string: "https://chaturbate.com/auth/login/?next=/followed-cams/")!
        ))
    }

    func testOfflineConfirmationResetsAfterOnlineRecovery() {
        var confirmation = RecordingOfflineConfirmation()
        XCTAssertFalse(confirmation.shouldMarkOffline(wasOnline: true))
        confirmation.reset()
        XCTAssertFalse(confirmation.shouldMarkOffline(wasOnline: true))
        XCTAssertTrue(confirmation.shouldMarkOffline(wasOnline: true))
        confirmation.reset()
        XCTAssertTrue(confirmation.shouldMarkOffline(wasOnline: false))
    }

    func testFollowedImportRejectsAnonymousSessionBeforeNetworkRequest() async {
        var config = AppConfig()
        config.domain = "http://127.0.0.1:1/"
        let client = ChaturbateClient(config: config)

        do {
            _ = try await client.getFollowedUsernames()
            XCTFail("Expected anonymous followed import to be rejected")
        } catch ChaturbateError.authenticationRequired {
            // Expected: no request should be attempted without account cookies.
        } catch {
            XCTFail("Expected authenticationRequired, got \(error)")
        }
    }

    func testEndedManualMonitorDoesNotOverwriteLaterOnlineStatus() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        let appFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: appFolder) }

        var appConfig = AppConfig()
        appConfig.domain = "http://127.0.0.1:\(port)/"
        appConfig.interval = 0
        let channel = Channel(
            config: ChannelConfig(isAutoRecordEnabled: false, username: "testuser"),
            appConfig: appConfig,
            requestCoordinator: RequestCoordinator(maxConcurrent: 2),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 2),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(appFolder: appFolder)
        )

        server.setOnline()
        await channel.refreshChannelStatus()
        let initiallyOnline = await waitForChannel(channel) { $0.isOnline }
        XCTAssertTrue(initiallyOnline)
        server.setOnline(false)
        await channel.requestManualRecording()
        let offline = await waitForChannel(channel, attempts: 400) { info in
            info.logs.contains { $0.contains("Channel is offline, trying again") }
        }
        XCTAssertTrue(offline)
        let offlineInfo = await channel.getInfo()
        XCTAssertFalse(offlineInfo.isOnline)
        XCTAssertFalse(offlineInfo.isChecking)

        server.setOnline()
        await channel.refreshPausedOnlineStatus(bypassRateLimit: true)
        let online = await waitForChannel(channel) { $0.isOnline }
        XCTAssertTrue(online)
        try await Task.sleep(nanoseconds: 300_000_000)
        let info = await channel.getInfo()
        XCTAssertTrue(info.isOnline)
        await channel.shutdownForTermination()
    }

    func testTransientOfflineProbeKeepsManualRequestUntilStreamRecovers() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }

        var appConfig = AppConfig()
        appConfig.domain = "http://127.0.0.1:\(port)/"
        let channel = Channel(
            config: ChannelConfig(isAutoRecordEnabled: false, username: "testuser"),
            appConfig: appConfig,
            requestCoordinator: RequestCoordinator(maxConcurrent: 2),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 2),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(appFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        )

        server.setOnline()
        await channel.refreshChannelStatus()
        let initiallyOnline = await waitForChannel(channel) { $0.isOnline }
        XCTAssertTrue(initiallyOnline)
        server.setOnline(false)
        await channel.requestManualRecording()
        let confirming = await waitForChannel(channel) { info in
            info.logs.contains { $0.contains("Offline signal while online; confirming") }
        }
        XCTAssertTrue(confirming)
        await channel.refreshPausedOnlineStatus(bypassRateLimit: true)
        let duringConfirmation = await channel.getInfo()
        XCTAssertTrue(duringConfirmation.isOnline)

        server.setOnline()
        let retried = await waitForChannel(channel, attempts: 400) { info in
            info.logs.contains { $0.contains("Waiting for available recording slot") }
        }
        XCTAssertTrue(retried)
        let recovered = await channel.getInfo()
        XCTAssertTrue(recovered.isOnline)
        await channel.shutdownForTermination()
    }

    func testManualRecordingResumesAfterOfflineModeConfigIsPropagated() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setOnline()

        var appConfig = AppConfig()
        appConfig.domain = "http://127.0.0.1:\(port)/"
        appConfig.offlineMode = true
        let channel = Channel(
            config: ChannelConfig(isAutoRecordEnabled: false, username: "testuser"),
            appConfig: appConfig,
            requestCoordinator: RequestCoordinator(maxConcurrent: 2),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 2),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(
                appFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
        )

        await channel.requestManualRecording()
        let blocked = await waitForChannel(channel) { info in
            info.logs.contains { $0.contains("Manual recording unavailable in Offline Mode") }
        }
        XCTAssertTrue(blocked)

        appConfig.offlineMode = false
        await channel.updateAppConfig(appConfig)
        await channel.requestManualRecording()
        let requested = await waitForChannel(channel) { info in
            info.logs.contains { $0.contains("Manual recording requested") }
        }
        XCTAssertTrue(requested)
        await channel.shutdownForTermination()
    }

    func testInvalidChannelIsSkippedByAutomaticRecordingAndManualRequest() async {
        var config = AppConfig()
        config.offlineMode = false
        let channel = Channel(
            config: ChannelConfig(
                isAutoRecordEnabled: true,
                username: "banned-room",
                isInvalid: true
            ),
            appConfig: config,
            requestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingRequestCoordinator: RequestCoordinator(maxConcurrent: 1),
            recordingCoordinator: RecordingCoordinator(maxConcurrent: 1),
            manualRecordingSlotManager: ManualRecordingSlotManager(),
            recordingLedger: RecordingLedger(
                appFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            )
        )

        await channel.resume()
        await channel.requestManualRecording()
        let info = await channel.getInfo()
        XCTAssertTrue(info.logs.contains {
            $0.contains("Auto-record start skipped for invalid/banned channel")
        })
        XCTAssertTrue(info.logs.contains {
            $0.contains("Manual recording unavailable for invalid/banned channel")
        })
        XCTAssertTrue(info.isInvalid)
        await channel.shutdownForTermination()
    }

    func testBannedAndNotFoundReasonsRoundTripSeparately() throws {
        let banned = ChannelConfig(
            isAutoRecordEnabled: true,
            username: "banned-room",
            isInvalid: true,
            invalidReason: .banned
        )
        let notFound = ChannelConfig(
            isAutoRecordEnabled: true,
            username: "missing-room",
            isInvalid: true
        )

        let decodedBanned = try JSONDecoder().decode(
            ChannelConfig.self,
            from: JSONEncoder().encode(banned)
        )
        let decodedNotFound = try JSONDecoder().decode(
            ChannelConfig.self,
            from: JSONEncoder().encode(notFound)
        )
        XCTAssertEqual(decodedBanned.invalidReason, .banned)
        XCTAssertEqual(decodedNotFound.invalidReason, .notFound)
    }

    private func assertRoomStatus(_ status: String, classifiedAs expected: ChaturbateError) async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }
        server.setRoomStatus(status)

        var config = AppConfig()
        config.domain = "http://127.0.0.1:\(port)/"
        let client = ChaturbateClient(config: config)

        do {
            _ = try await client.getStream(username: "status-test")
            XCTFail("Expected room status \(status) to fail stream resolution")
        } catch let error as ChaturbateError {
            XCTAssertEqual(error.localizedDescription, expected.localizedDescription, "Status: \(status)")
        }
    }

    private func waitForChannel(_ channel: Channel, attempts: Int = 100, predicate: (ChannelInfo) -> Bool) async -> Bool {
        for _ in 0..<attempts {
            if predicate(await channel.getInfo()) { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }
}
