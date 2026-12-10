import Foundation

enum ChaturbateError: LocalizedError {
    case invalidChannel
    case channelBanned
    case channelOffline
    case authenticationRequired
    case cloudflareBlocked
    case ageVerification
    case privateStream
    case channelAway
    case channelHidden
    case paused
    case networkError(String)
    case parsingError(String)
    case fileError(String)
    
    var errorDescription: String? {
        switch self {
        case .invalidChannel:
            return "Channel does not exist (404)"
        case .channelBanned:
            return "Channel is banned"
        case .channelOffline:
            return "Channel is offline"
        case .authenticationRequired:
            return "Authentication required (session expired)"
        case .cloudflareBlocked:
            return "Channel was blocked by Cloudflare"
        case .ageVerification:
            return "Age verification required"
        case .privateStream:
            return "Channel is private"
        case .channelAway:
            return "Performer is away"
        case .channelHidden:
            return "Channel is hidden"
        case .paused:
            return "Channel is paused"
        case .networkError(let message):
            return "Network error: \(message)"
        case .parsingError(let message):
            return "Parsing error: \(message)"
        case .fileError(let message):
            return "File error: \(message)"
        }
    }
}
