import Foundation

final class HTTPBackoffEscalationHandler: @unchecked Sendable {
    static let shared = HTTPBackoffEscalationHandler()

    private let lock = NSLock()
    private var handler: (@Sendable (Int) -> Void)?

    func set(_ handler: (@Sendable (Int) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func notify(failureRounds: Int) {
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(failureRounds)
    }
}

final class HTTPNetworkGate: @unchecked Sendable {
    static let shared = HTTPNetworkGate()

    private let lock = NSLock()
    private var offline = false

    func setOffline(_ value: Bool) {
        lock.lock()
        offline = value
        lock.unlock()
    }

    func checkAccess() throws {
        lock.lock()
        let offline = offline
        lock.unlock()
        guard !offline else {
            throw ChaturbateError.offlineMode
        }
    }
}

actor HTTPRequestBackoff {
    struct State: Equatable {
        let blockedUntil: Date
        let consecutiveFailureRounds: Int
        let recoveryProbeInFlight: Bool
    }

    private let baseDelay: TimeInterval
    private let maximumDelay: TimeInterval
    private var blockedUntil: Date = .distantPast
    private var consecutiveFailureRounds = 0
    private var recoveryProbeInFlight = false
    private var automaticOfflineNotified = false
    private let automaticOfflineFailureThreshold = 6

    init(baseDelay: TimeInterval = 10, maximumDelay: TimeInterval = 30 * 60) {
        self.baseDelay = baseDelay
        self.maximumDelay = maximumDelay
    }

    func waitIfNeeded() async throws -> Int {
        while true {
            let remaining = blockedUntil.timeIntervalSinceNow
            if remaining <= 0 {
                guard recoveryProbeInFlight else {
                    recoveryProbeInFlight = consecutiveFailureRounds > 0
                    return consecutiveFailureRounds
                }
                let nanoseconds = UInt64(1_000_000_000)
                try await Task.sleep(nanoseconds: nanoseconds)
                continue
            }
            let nanoseconds = (min(remaining, 60) * 1_000_000_000).rounded(.up)
            try await Task.sleep(nanoseconds: UInt64(nanoseconds))
        }
    }

    func recordRejection(
        after failureRound: Int = 0,
        at now: Date = Date(),
        retryAfter: TimeInterval? = nil
    ) -> TimeInterval? {
        guard now >= blockedUntil, failureRound == consecutiveFailureRounds else { return nil }
        consecutiveFailureRounds += 1
        let exponent = min(consecutiveFailureRounds - 1, 20)
        let exponentialDelay = baseDelay * pow(2, Double(exponent))
        let delay = min(maximumDelay, max(exponentialDelay, retryAfter ?? 0))
        blockedUntil = now.addingTimeInterval(delay)
        recoveryProbeInFlight = false
        return delay
    }

    func recordSuccessfulResponse(after failureRound: Int) {
        guard failureRound == consecutiveFailureRounds else { return }
        blockedUntil = .distantPast
        consecutiveFailureRounds = 0
        recoveryProbeInFlight = false
        automaticOfflineNotified = false
    }

    func recordRecoveryFailure(after failureRound: Int, at now: Date = Date()) -> TimeInterval? {
        guard failureRound > 0, failureRound == consecutiveFailureRounds else { return nil }
        return recordRejection(after: failureRound, at: now)
    }

    func automaticOfflineFailureCount() -> Int? {
        guard consecutiveFailureRounds >= automaticOfflineFailureThreshold,
              !automaticOfflineNotified else {
            return nil
        }
        automaticOfflineNotified = true
        return consecutiveFailureRounds
    }

    func state() -> State {
        State(
            blockedUntil: blockedUntil,
            consecutiveFailureRounds: consecutiveFailureRounds,
            recoveryProbeInFlight: recoveryProbeInFlight
        )
    }
}

actor HTTPClient {
    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 10.0
        configuration.timeoutIntervalForResource = 30.0
        // Keep connection growth bounded for long-running sessions.
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()
    private static let sharedBackoff = HTTPRequestBackoff()
    private static let anonymousSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10.0
        configuration.timeoutIntervalForResource = 30.0
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.waitsForConnectivity = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()
    nonisolated static func currentBackoffState() async -> HTTPRequestBackoff.State {
        await sharedBackoff.state()
    }

    nonisolated static func setAutomaticOfflineHandler(_ handler: (@Sendable (Int) -> Void)?) {
        HTTPBackoffEscalationHandler.shared.set(handler)
    }

    private let session: URLSession
    private let config: AppConfig
    private let includesSessionCookies: Bool
    
    init(config: AppConfig, includeSessionCookies: Bool = true) {
        self.session = includeSessionCookies ? Self.sharedSession : Self.anonymousSession
        self.config = config
        self.includesSessionCookies = includeSessionCookies
    }
    
    func get(_ url: String) async throws -> String {
        let (data, _) = try await getDataWithStatus(url)
        return String(data: data, encoding: .utf8) ?? ""
    }

    func getHTML(_ url: String) async throws -> String {
        guard let url = URL(string: url) else {
            throw ChaturbateError.networkError("Invalid URL: \(url)")
        }
        var request = URLRequest(url: url)
        // Plain browser-style request — no XHR header, so the server returns full HTML
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let userAgent = config.getUserAgent()
        if !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        if includesSessionCookies,
           Self.shouldAttachSessionCookies(to: url, appDomain: config.domain) {
            let cookies = await config.getCookies()
            if !cookies.isEmpty {
                request.setValue(cookies, forHTTPHeaderField: "Cookie")
            }
        }

        let (data, httpResponse) = try await execute(request: request)
        let body = String(data: data, encoding: .utf8) ?? ""
        await FileLogger.shared.log("[http] getHTML status=\(httpResponse.statusCode) url=\(httpResponse.url?.absoluteString ?? "nil") bytes=\(body.count) title=\(body.components(separatedBy: "<title>").dropFirst().first?.components(separatedBy: "</title>").first ?? "none")")

        if let finalURL = httpResponse.url {
            if let loginError = classifyLoginRedirect(url: finalURL, body: body) {
                throw loginError
            }
        }
        return body
    }
    
    /// Returns the room slug the username's page redirects to, or nil if it stays put.
    func redirectedRoomSlug(for username: String) async throws -> String? {
        guard let url = URL(string: "\(config.domain)\(username)/") else { return nil }
        let request = await buildRequest(url: url)
        let (_, httpResponse) = try await execute(request: request)
        guard let finalURL = httpResponse.url else { return nil }
        let slug = finalURL.pathComponents.first { $0 != "/" }?.lowercased() ?? ""
        guard !slug.isEmpty, slug != username.lowercased(), slug != "roomlogin" else { return nil }
        return slug
    }

    func getData(_ url: String) async throws -> Data {
        let (data, _) = try await getDataWithStatus(url)
        return data
    }

    func authenticatedSessionIsValid() async throws -> Bool {
        guard let url = URL(string: "\(config.domain)followed-cams/") else {
            throw ChaturbateError.networkError("Invalid authentication URL")
        }
        let request = await buildRequest(url: url)
        let (_, response) = try await execute(request: request)
        if response.statusCode == 401 {
            return false
        }
        return !Self.isAuthenticationRedirect(response.url)
    }

    func getDataWithStatus(_ url: String) async throws -> (Data, Int) {
        guard let url = URL(string: url) else {
            throw ChaturbateError.networkError("Invalid URL: \(url)")
        }
        let request = await buildRequest(url: url)
        let (data, httpResponse) = try await execute(request: request)
        if httpResponse.statusCode != 200 {
            await Self.logNonOKResponse(httpResponse, body: data)
        }
        let bodyString = String(data: data, encoding: .utf8) ?? ""

        if let finalURL = httpResponse.url {
            if let loginError = classifyLoginRedirect(url: finalURL, body: bodyString) {
                throw loginError
            }
        }

        if httpResponse.statusCode == 401 {
            if Self.isMediaURL(httpResponse.url) {
                throw ChaturbateError.channelOffline
            }
            throw ChaturbateError.authenticationRequired
        }

        if httpResponse.statusCode == 403 {
            if Self.isMediaURL(httpResponse.url) {
                if Self.isViewerRestricted(bodyString) {
                    throw ChaturbateError.streamAccessExpired
                }
                throw ChaturbateError.cloudflareBlocked
            }
            // Active private and hidden rooms return a room dossier with their
            // explicit room_status. A bare room-page 403 is not evidence of an
            // active private show.
            throw ChaturbateError.channelOffline
        }
        
        if bodyString.contains("<title>Just a moment...</title>") {
            throw ChaturbateError.cloudflareBlocked
        }
        
        if bodyString.contains("Verify your age") {
            throw ChaturbateError.ageVerification
        }

        return (data, httpResponse.statusCode)
    }

    private func classifyLoginRedirect(url: URL, body: String) -> ChaturbateError? {
        if url.path.lowercased().hasPrefix("/roomlogin/") {
            return .channelOffline
        }
        guard Self.isAuthenticationRedirect(url) else { return nil }
        let nextPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "next" })?
            .value?
            .lowercased()
        if nextPath?.hasPrefix("/roomlogin/") == true {
            return .channelOffline
        }
        return classifyRoomLogin(body: body)
    }

    private func classifyRoomLogin(body: String) -> ChaturbateError {
        let lowerBody = body.lowercased()

        // Password-gated rooms are offline for recording purposes, not active
        // private shows with a currently broadcasting performer.
        if lowerBody.contains("this room requires a password")
            || (lowerBody.contains("password:") && lowerBody.contains("login to room")) {
            return .channelOffline
        }

        // Generic login prompts indicate missing/expired session auth.
        if lowerBody.contains("sign in") || lowerBody.contains("log in") {
            return .authenticationRequired
        }

        // A /roomlogin/ destination without a recognized account sign-in form
        // is room access gated and not a public stream.
        return .channelOffline
    }

    private func buildRequest(url: URL) async -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        
        // Accept typical HLS media types (segments, playlists, init segments)
        request.setValue("application/vnd.apple.mpegurl, application/x-mpegURL, video/mp2t, video/mp4, */*", forHTTPHeaderField: "Accept")
        
        // Force cache revalidation for media segment downloads to prevent CDN from serving
        // stale error responses (e.g., "cache_expired" errors). Segment URLs have time-sensitive
        // session tokens that may expire, and we need fresh validation on each request.
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")

        let userAgent = config.getUserAgent()
        if !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        if includesSessionCookies,
           Self.shouldAttachSessionCookies(to: url, appDomain: config.domain) {
            let cookies = await config.getCookies()
            if !cookies.isEmpty {
                request.setValue(cookies, forHTTPHeaderField: "Cookie")
            }
        }

        return request
    }

    private func execute(request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try HTTPNetworkGate.shared.checkAccess()
        let failureRound = try await Self.sharedBackoff.waitIfNeeded()
        try HTTPNetworkGate.shared.checkAccess()

        let data: Data
        let response: URLResponse
        if let requestURL = request.url, Self.isMMCDNURL(requestURL) {
            do {
                let result = try await MediaTLSProxy.shared.fetch(
                    upstreamURL: requestURL,
                    range: request.value(forHTTPHeaderField: "Range")
                )
                guard let httpResponse = HTTPURLResponse(
                    url: requestURL,
                    statusCode: result.statusCode,
                    httpVersion: "HTTP/2",
                    headerFields: result.headers
                ) else {
                    throw URLError(.badServerResponse)
                }
                data = result.data
                response = httpResponse
            } catch {
                (data, response) = try await fetchWithFallback(request: request, failureRound: failureRound)
            }
        } else {
            (data, response) = try await fetchWithFallback(request: request, failureRound: failureRound)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ChaturbateError.networkError("Invalid response")
        }

        let isPlaylist = httpResponse.url?.path.lowercased().hasSuffix(".m3u8") == true
        let responseBody = String(data: data, encoding: .utf8) ?? ""
        let isCDNForbidden = httpResponse.statusCode == 403
            && isPlaylist
            && !Self.isViewerRestricted(responseBody)
        if isCDNForbidden || httpResponse.statusCode == 429 {
            let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After")
                .flatMap(Double.init)
            if let delay = await Self.sharedBackoff.recordRejection(
                after: failureRound,
                retryAfter: retryAfter
            ) {
                await FileLogger.shared.log(
                    "[http] global backoff started status=\(httpResponse.statusCode) "
                        + "delay_s=\(Int(delay.rounded())) "
                        + "path=\(Self.loggablePath(httpResponse.url))",
                    level: "WARN"
                )
                await notifyAutomaticOfflineIfNeeded()
            }
        } else if httpResponse.statusCode < 500 {
            await Self.sharedBackoff.recordSuccessfulResponse(after: failureRound)
        } else if let delay = await Self.sharedBackoff.recordRecoveryFailure(after: failureRound) {
            await FileLogger.shared.log(
                "[http] recovery probe server failure; global backoff continues "
                    + "delay_s=\(Int(delay.rounded())) status=\(httpResponse.statusCode) "
                    + "path=\(Self.loggablePath(httpResponse.url))",
                level: "WARN"
            )
            await notifyAutomaticOfflineIfNeeded()
        }

        return (data, httpResponse)
    }

    private func fetchWithFallback(
        request: URLRequest,
        failureRound: Int
    ) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch let error as URLError {
            await FileLogger.shared.log("[http] transport error code=\(error.code.rawValue) (\(error.localizedDescription)) path=\(Self.loggablePath(request.url))", level: "WARN")
            if let delay = await Self.sharedBackoff.recordRecoveryFailure(after: failureRound) {
                await FileLogger.shared.log(
                    "[http] recovery probe transport failure; global backoff continues "
                        + "delay_s=\(Int(delay.rounded())) path=\(Self.loggablePath(request.url))",
                    level: "WARN"
                )
                await notifyAutomaticOfflineIfNeeded()
            }
            throw error
        }
    }

    private func notifyAutomaticOfflineIfNeeded() async {
        if let failureCount = await Self.sharedBackoff.automaticOfflineFailureCount() {
            HTTPBackoffEscalationHandler.shared.notify(failureRounds: failureCount)
        }
    }

    /// Path only: query strings carry signed tokens and should not be logged.
    static func loggablePath(_ url: URL?) -> String {
        guard let url else { return "nil" }
        return "\(url.host ?? "")\(url.path)"
    }

    nonisolated static func setOfflineMode(_ enabled: Bool) {
        HTTPNetworkGate.shared.setOffline(enabled)
    }

    nonisolated static func isMediaURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        let path = url.path.lowercased()
        return path.hasSuffix(".m3u8")
            || path.hasSuffix(".ts")
            || path.hasSuffix(".m4s")
            || path.hasSuffix(".mp4")
            || path.contains("/hls/")
    }

    nonisolated static func isViewerRestricted(_ body: String) -> Bool {
        body.trimmingCharacters(in: .whitespacesAndNewlines) == "w3: viewer_restricted"
    }

    nonisolated static func isMMCDNURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "live.mmcdn.com" || host.hasSuffix(".live.mmcdn.com")
    }

    nonisolated static func shouldAttachSessionCookies(to requestURL: URL, appDomain: String) -> Bool {
        guard let appHost = URL(string: appDomain)?.host?.lowercased(),
              let requestHost = requestURL.host?.lowercased() else {
            return false
        }
        return requestHost == appHost
            || requestHost.hasSuffix(".\(appHost)")
    }

    nonisolated static func isAuthenticationRedirect(_ url: URL?) -> Bool {
        guard let path = url?.path.lowercased() else { return false }
        return path.hasPrefix("/auth/login") || path.hasPrefix("/login")
    }

    nonisolated static func isPasswordRoomLoginRedirect(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.path.lowercased().hasPrefix("/roomlogin/") {
            return true
        }
        guard isAuthenticationRedirect(url) else { return false }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "next" })?
            .value?
            .lowercased()
            .hasPrefix("/roomlogin/") == true
    }

    /// Logs non-200 media responses with the headers that distinguish CDN throttling, expiry, and auth.
    static func logNonOKResponse(_ httpResponse: HTTPURLResponse, body: Data) async {
        let server = httpResponse.value(forHTTPHeaderField: "Server") ?? "-"
        let cfRay = httpResponse.value(forHTTPHeaderField: "CF-RAY") ?? "-"
        let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After") ?? "-"
        let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "-"
        let snippet = String(data: body.prefix(120), encoding: .utf8)?
            .replacingOccurrences(of: "\n", with: " ") ?? "non-text"
        await FileLogger.shared.log("[http] status=\(httpResponse.statusCode) path=\(loggablePath(httpResponse.url)) server=\(server) cf-ray=\(cfRay) retry-after=\(retryAfter) content-type=\(contentType) bytes=\(body.count) body=\"\(snippet)\"", level: "WARN")
    }

}
