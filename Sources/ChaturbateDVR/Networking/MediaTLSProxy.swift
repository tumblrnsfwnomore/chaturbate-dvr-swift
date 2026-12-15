import Foundation
import Darwin

actor MediaTLSProxy {
    static let shared = MediaTLSProxy()

    struct FetchResult {
        let data: Data
        let statusCode: Int
        let headers: [String: String]
    }

    enum ProxyError: Error {
        case helperUnavailable
        case helperStartFailed
        case invalidHelperURL
        case upstreamUnavailable
    }

    private let helperName = "ChaturbateDVRMediaTLSHelper"
    private let session: URLSession
    private var process: Process?
    private var baseURL: URL?
    private var lastStartAttemptAt = Date.distantPast
    private var lastLoggedFailureAt = Date.distantPast
    private var loggedProtocols: Set<String> = []

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 35
        configuration.timeoutIntervalForResource = 40
        session = URLSession(configuration: configuration)
    }

    func fetch(upstreamURL: URL, range: String? = nil) async throws -> FetchResult {
        let baseURL = try await startIfNeeded()
        guard var components = URLComponents(url: baseURL.appendingPathComponent("fetch"), resolvingAgainstBaseURL: false) else {
            throw ProxyError.invalidHelperURL
        }
        components.queryItems = [URLQueryItem(name: "url", value: upstreamURL.absoluteString)]
        guard let requestURL = components.url else {
            throw ProxyError.invalidHelperURL
        }

        var request = URLRequest(url: requestURL)
        request.setValue(range, forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProxyError.upstreamUnavailable
        }
        guard httpResponse.statusCode != 502 else {
            throw ProxyError.upstreamUnavailable
        }

        var headers: [String: String] = [:]
        for (key, value) in httpResponse.allHeaderFields {
            guard let key = key as? String, let value = value as? String else { continue }
            headers[key] = value
        }
        if (200..<300).contains(httpResponse.statusCode),
           let protocolName = headers.first(where: {
               $0.key.caseInsensitiveCompare("X-Media-Upstream-Protocol") == .orderedSame
           })?.value,
           ["HTTP/2.0", "HTTP/3.0"].contains(protocolName),
           loggedProtocols.insert(protocolName).inserted {
            await FileLogger.shared.log("[media-tls] successful media request using \(protocolName)")
        }
        return FetchResult(data: data, statusCode: httpResponse.statusCode, headers: headers)
    }

    func stop() async {
        let helper = process
        process = nil
        baseURL = nil
        loggedProtocols.removeAll()
        if let helper {
            await terminateAndWait(helper)
        }
    }

    private func startIfNeeded() async throws -> URL {
        if let process, process.isRunning, let baseURL {
            return baseURL
        }
        process = nil
        baseURL = nil

        guard Date().timeIntervalSince(lastStartAttemptAt) >= 60 else {
            throw ProxyError.helperUnavailable
        }
        lastStartAttemptAt = Date()

        guard let executableURL = helperExecutableURL() else {
            try await logStartFailure("helper binary not found")
            throw ProxyError.helperUnavailable
        }

        let readyFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("chaturbate-dvr-media-tls-\(UUID().uuidString).url")
        defer { try? FileManager.default.removeItem(at: readyFileURL) }

        let helper = Process()
        helper.executableURL = executableURL
        helper.arguments = [
            "--profile", "chrome",
            "--ready-file", readyFileURL.path,
            "--parent-pid", String(ProcessInfo.processInfo.processIdentifier)
        ]
        helper.standardOutput = Pipe()
        helper.standardError = Pipe()

        do {
            try helper.run()
        } catch {
            try await logStartFailure("helper launch failed: \(error.localizedDescription)")
            throw ProxyError.helperStartFailed
        }
        process = helper

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !helper.isRunning {
                try await logStartFailure("helper exited during startup")
                process = nil
                throw ProxyError.helperStartFailed
            }
            if let text = try? String(contentsOf: readyFileURL, encoding: .utf8),
               let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
               url.host == "127.0.0.1" {
                baseURL = url
                await FileLogger.shared.log("[media-tls] browser-fingerprint helper started")
                return url
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        await terminateAndWait(helper)
        process = nil
        try await logStartFailure("helper startup timed out")
        throw ProxyError.helperStartFailed
    }

    private func terminateAndWait(_ helper: Process) async {
        guard helper.isRunning else { return }
        helper.terminate()
        let deadline = Date().addingTimeInterval(2)
        while helper.isRunning, Date() < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        guard helper.isRunning else { return }

        await FileLogger.shared.log(
            "[media-tls] helper did not exit after SIGTERM; sending SIGKILL",
            level: "WARN"
        )
        if Darwin.kill(helper.processIdentifier, SIGKILL) != 0 {
            await FileLogger.shared.log(
                "[media-tls] helper SIGKILL failed",
                level: "WARN"
            )
            return
        }
        let killDeadline = Date().addingTimeInterval(1)
        while helper.isRunning, Date() < killDeadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func helperExecutableURL() -> URL? {
        if let configured = ProcessInfo.processInfo.environment["CHATURBATURDVR_MEDIA_TLS_HELPER"],
           FileManager.default.isExecutableFile(atPath: configured) {
            return URL(fileURLWithPath: configured)
        }
        if let bundleURL = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent(helperName),
           FileManager.default.isExecutableFile(atPath: bundleURL.path) {
            return bundleURL
        }
        let developmentURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/media-tls-helper/\(helperName)")
        return FileManager.default.isExecutableFile(atPath: developmentURL.path) ? developmentURL : nil
    }

    private func logStartFailure(_ message: String) async throws {
        guard Date().timeIntervalSince(lastLoggedFailureAt) >= 60 else { return }
        lastLoggedFailureAt = Date()
        await FileLogger.shared.log("[media-tls] \(message); using URLSession fallback", level: "WARN")
    }
}
