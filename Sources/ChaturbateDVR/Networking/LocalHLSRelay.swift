import Foundation
import Network

final class LocalHLSRelay: @unchecked Sendable {
    private let httpClient: HTTPClient
    private let queue = DispatchQueue(label: "com.chaturbatedvr.hls-relay", qos: .utility)
    private var listener: NWListener?
    private var port: UInt16?

    init(httpClient: HTTPClient) {
        self.httpClient = httpClient
    }

    func start() async throws -> URL {
        guard listener == nil else {
            guard let port else {
                throw URLError(.cannotConnectToHost)
            }
            return URL(string: "http://127.0.0.1:\(port)/")!
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue else {
                        listener.stateUpdateHandler = { _ in }
                        continuation.resume(throwing: URLError(.cannotConnectToHost))
                        return
                    }
                    listener.stateUpdateHandler = { _ in }
                    self?.port = port
                    continuation.resume(returning: port)
                case .failed(let error):
                    listener.stateUpdateHandler = { _ in }
                    continuation.resume(throwing: error)
                case .cancelled:
                    listener.stateUpdateHandler = { _ in }
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)/")!
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = nil
    }

    func localURL(for upstreamURL: String) throws -> String {
        guard let port,
              var components = URLComponents(string: "http://127.0.0.1:\(port)/stream.m3u8") else {
            throw URLError(.cannotConnectToHost)
        }
        components.queryItems = [URLQueryItem(name: "url", value: upstreamURL)]
        guard let url = components.url else {
            throw URLError(.badURL)
        }
        return url.absoluteString
    }

    static func rewritePlaylist(_ data: Data, upstreamURL: String, port: UInt16) -> Data? {
        guard let playlist = String(data: data, encoding: .utf8),
              playlist.contains("#EXTM3U") else {
            return nil
        }
        let uriPattern = try? NSRegularExpression(pattern: #"URI="([^"]+)""#)
        let lines = playlist.components(separatedBy: .newlines).map { line in
            if !line.isEmpty, !line.hasPrefix("#") {
                return localURL(for: line, relativeTo: upstreamURL, port: port)
            }
            guard let uriPattern else { return line }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            var rewritten = line
            for match in uriPattern.matches(in: line, range: range).reversed() {
                guard let valueRange = Range(match.range(at: 1), in: line) else { continue }
                let local = localURL(for: String(line[valueRange]), relativeTo: upstreamURL, port: port)
                rewritten.replaceSubrange(valueRange, with: local)
            }
            return rewritten
        }
        return (lines.joined(separator: "\n") + (playlist.hasSuffix("\n") ? "" : "\n")).data(using: .utf8)
    }

    private static func localURL(for uri: String, relativeTo baseURL: String, port: UInt16) -> String {
        guard let base = URL(string: baseURL),
              let upstream = URL(string: uri, relativeTo: base)?.absoluteURL,
              var components = URLComponents(string: "http://127.0.0.1:\(port)/") else {
            return uri
        }
        let pathExtension = upstream.pathExtension.lowercased()
        components.path = pathExtension == "m3u8" ? "/stream.m3u8" : "/media.\(pathExtension.isEmpty ? "ts" : pathExtension)"
        components.queryItems = [URLQueryItem(name: "url", value: upstream.absoluteString)]
        return components.url?.absoluteString ?? uri
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, !data.isEmpty else {
                connection.cancel()
                return
            }
            Task {
                await self.respond(to: data, connection: connection)
            }
        }
    }

    private func respond(to request: Data, connection: NWConnection) async {
        guard let text = String(data: request, encoding: .utf8),
              let requestLine = text.components(separatedBy: .newlines).first,
              let rawTarget = requestLine.split(separator: " ").dropFirst().first,
              let target = URLComponents(string: String(rawTarget)),
              let upstreamURL = target.queryItems?.first(where: { $0.name == "url" })?.value,
              let port else {
            send(status: 400, contentType: "text/plain", body: Data(), connection: connection)
            return
        }

        do {
            let data = try await httpClient.getData(upstreamURL)
            if let rewritten = Self.rewritePlaylist(data, upstreamURL: upstreamURL, port: port) {
                send(status: 200, contentType: "application/vnd.apple.mpegurl", body: rewritten, connection: connection)
            } else {
                send(status: 200, contentType: Self.contentType(for: upstreamURL), body: data, connection: connection)
            }
        } catch {
            send(status: 502, contentType: "text/plain", body: Data(), connection: connection)
        }
    }

    private static func contentType(for url: String) -> String {
        switch URL(string: url)?.pathExtension.lowercased() {
        case "m4s", "mp4":
            return "video/mp4"
        case "aac":
            return "audio/aac"
        default:
            return "video/mp2t"
        }
    }

    private func send(status: Int, contentType: String, body: Data, connection: NWConnection) {
        let statusText = status == 200 ? "OK" : status == 400 ? "Bad Request" : "Bad Gateway"
        var response = Data(
            "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8
        )
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
