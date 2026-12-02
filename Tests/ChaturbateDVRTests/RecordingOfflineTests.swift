import Foundation
import Network
import XCTest
@testable import ChaturbateDVR

private final class RoomStatusServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var online = false
    private var banned = false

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
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] _, _, _, _ in
                    guard let self else {
                        connection.cancel()
                        return
                    }
                    self.lock.lock()
                    let online = self.online
                    let banned = self.banned
                    self.lock.unlock()
                    let dossier = online
                        ? #"\u007b\u0022hls_source\u0022:\u0022http://127.0.0.1/live.m3u8\u0022\u007d"#
                        : #"\u007b\u0022room_status\u0022:\u0022offline\u0022\u007d"#
                    let body = banned
                        ? #"{"denied_message":"Access denied. This room has been banned."}"#
                        : #"window.initialRoomDossier = ""# + dossier + #"";"#
                    let response = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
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
        lock.unlock()
    }

    func setBanned(_ value: Bool = true) {
        lock.lock()
        banned = value
        lock.unlock()
    }

    func stop() {
        listener.cancel()
    }
}

final class RecordingOfflineTests: XCTestCase {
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
        await channel.shutdownForTermination()
    }

    func testMedia403IsNotClassifiedAsPrivateRoomStatus() {
        XCTAssertTrue(HTTPClient.isMediaURL(URL(string: "https://edge.example/live/playlist.m3u8")))
        XCTAssertTrue(HTTPClient.isMediaURL(URL(string: "https://edge.example/hls/segment.ts")))
        XCTAssertFalse(HTTPClient.isMediaURL(URL(string: "https://chaturbate.example/roomname")))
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

    func testEndedManualMonitorDoesNotOverwriteLaterOnlineStatus() async throws {
        let server = try RoomStatusServer()
        let port = try await server.start()
        defer { server.stop() }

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
            recordingLedger: RecordingLedger(appFolder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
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

        server.setOnline()
        await channel.refreshChannelStatus()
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

    private func waitForChannel(_ channel: Channel, attempts: Int = 100, predicate: (ChannelInfo) -> Bool) async -> Bool {
        for _ in 0..<attempts {
            if predicate(await channel.getInfo()) { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }
}
