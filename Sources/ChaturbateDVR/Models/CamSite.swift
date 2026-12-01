import Foundation

struct CamSiteID: RawRepresentable, Codable, Hashable, Sendable, Identifiable {
    let rawValue: String

    var id: String { rawValue }

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(String.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static let chaturbate = CamSiteID(rawValue: "chaturbate")
}

struct CamSiteDescriptor: Sendable {
    let id: CamSiteID
    let displayName: String
    let cookieDomain: String
    let baseURL: URL

    func channelURL(username: String) -> URL? {
        URL(string: username, relativeTo: baseURL)?.absoluteURL
    }
}

protocol CamSiteClient: Actor {
    func getStream(username: String) async throws -> Stream
    func validateChannel(username: String) async throws
    func getPlaylist(hlsSource: String, resolution: Int, framerate: Int) async throws -> Playlist
}

enum CamSiteRegistry {
    static let supportedSites: [CamSiteDescriptor] = [
        CamSiteDescriptor(
            id: .chaturbate,
            displayName: "Chaturbate",
            cookieDomain: "chaturbate.com",
            baseURL: URL(string: "https://chaturbate.com/")!
        )
    ]

    static func descriptor(for id: CamSiteID) -> CamSiteDescriptor? {
        supportedSites.first { $0.id == id }
    }

    static func channelURL(for id: CamSiteID, username: String) -> URL? {
        descriptor(for: id)?.channelURL(username: username)
    }

    static func makeClient(for id: CamSiteID, config: AppConfig) -> any CamSiteClient {
        switch id {
        case .chaturbate:
            return ChaturbateClient(config: config)
        default:
            return UnsupportedCamSiteClient(siteID: id)
        }
    }
}

private actor UnsupportedCamSiteClient: CamSiteClient {
    let siteID: CamSiteID

    init(siteID: CamSiteID) {
        self.siteID = siteID
    }

    func getStream(username: String) async throws -> Stream {
        throw CamSiteError.unsupportedSite(siteID.rawValue)
    }

    func validateChannel(username: String) async throws {
        throw CamSiteError.unsupportedSite(siteID.rawValue)
    }

    func getPlaylist(hlsSource: String, resolution: Int, framerate: Int) async throws -> Playlist {
        throw CamSiteError.unsupportedSite(siteID.rawValue)
    }
}
