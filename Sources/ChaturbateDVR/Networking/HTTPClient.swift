import Foundation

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

    private let session: URLSession
    private let config: AppConfig
    
    init(config: AppConfig) {
        self.session = Self.sharedSession
        self.config = config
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

        let cookies = await config.getCookies()
        if !cookies.isEmpty {
            request.setValue(cookies, forHTTPHeaderField: "Cookie")
        }

        let (data, httpResponse) = try await execute(request: request)
        let body = String(data: data, encoding: .utf8) ?? ""
        await FileLogger.shared.log("[http] getHTML status=\(httpResponse.statusCode) url=\(httpResponse.url?.absoluteString ?? "nil") bytes=\(body.count) title=\(body.components(separatedBy: "<title>").dropFirst().first?.components(separatedBy: "</title>").first ?? "none")")

        // /roomlogin/ can mean password-protected room OR expired auth.
        if let finalURL = httpResponse.url, finalURL.path.hasPrefix("/roomlogin/") {
            throw classifyRoomLogin(body: body)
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

    func getDataWithStatus(_ url: String) async throws -> (Data, Int) {
        guard let url = URL(string: url) else {
            throw ChaturbateError.networkError("Invalid URL: \(url)")
        }
        let request = await buildRequest(url: url)
        let (data, httpResponse) = try await execute(request: request)
        let bodyString = String(data: data, encoding: .utf8) ?? ""

        // /roomlogin/ can mean password-protected room OR expired auth.
        if let finalURL = httpResponse.url, finalURL.path.hasPrefix("/roomlogin/") {
            throw classifyRoomLogin(body: bodyString)
        }

        if httpResponse.statusCode == 401 {
            throw ChaturbateError.authenticationRequired
        }

        if httpResponse.statusCode == 403 {
            throw ChaturbateError.privateStream
        }
        
        if bodyString.contains("<title>Just a moment...</title>") {
            throw ChaturbateError.cloudflareBlocked
        }
        
        if bodyString.contains("Verify your age") {
            throw ChaturbateError.ageVerification
        }

        return (data, httpResponse.statusCode)
    }

    private func classifyRoomLogin(body: String) -> ChaturbateError {
        let lowerBody = body.lowercased()

        // Password-gated rooms should stay in private/offline classification.
        if lowerBody.contains("this room requires a password")
            || (lowerBody.contains("password:") && lowerBody.contains("login to room")) {
            return .privateStream
        }

        // Generic login prompts indicate missing/expired session auth.
        if lowerBody.contains("sign in") || lowerBody.contains("log in") {
            return .authenticationRequired
        }

        // Fail closed to privateStream to avoid false auth-expired spam.
        return .privateStream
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

        let cookies = await config.getCookies()
        if !cookies.isEmpty {
            request.setValue(cookies, forHTTPHeaderField: "Cookie")
        }

        return request
    }

    private func execute(request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ChaturbateError.networkError("Invalid response")
        }

        return (data, httpResponse)
    }
}
