import Foundation

enum CamSiteError: LocalizedError {
    case invalidChannel
    case channelOffline
    case authenticationRequired
    case cloudflareBlocked
    case ageVerification
    case privateStream
    case paused
    case networkError(String)
    case parsingError(String)
    case fileError(String)
    case unsupportedSite(String)
    
    var errorDescription: String? {
        switch self {
        case .invalidChannel:
            return "Channel does not exist (404)"
        case .channelOffline:
            return "Channel is offline"
        case .authenticationRequired:
            return "Authentication required (session expired)"
        case .cloudflareBlocked:
            return "Channel was blocked by Cloudflare"
        case .ageVerification:
            return "Age verification required"
        case .privateStream:
            return "Private stream - authentication required"
        case .paused:
            return "Channel is paused"
        case .networkError(let message):
            return "Network error: \(message)"
        case .parsingError(let message):
            return "Parsing error: \(message)"
        case .fileError(let message):
            return "File error: \(message)"
        case .unsupportedSite(let siteID):
            return "Unsupported cam site: \(siteID)"
        }
    }
}

typealias ChaturbateError = CamSiteError
