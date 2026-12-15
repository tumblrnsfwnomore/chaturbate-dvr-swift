import Foundation

enum ChaturbateError: LocalizedError {
    case invalidChannel
    case offlineMode
    case channelBanned
    case channelOffline
    case authenticationRequired
    case streamAccessExpired
    case mediaForbidden
    case sessionMissed
    case rateLimited
    case cloudflareBlocked
    case ageVerification
    case privateStream
    case channelAway
    case channelHidden
    case recordingBreakHold(String)
    case paused
    case networkError(String)
    case parsingError(String)
    case fileError(String)
    case storageLimitReached(availableBytes: Int64, minimumBytes: Int64, path: String)
    case storageCapacityUnavailable(String)
    
    var errorDescription: String? {
        switch self {
        case .invalidChannel:
            return "Channel does not exist (404)"
        case .offlineMode:
            return "Network access is disabled in Offline Mode"
        case .channelBanned:
            return "Channel is banned"
        case .channelOffline:
            return "Channel is offline"
        case .authenticationRequired:
            return "Authentication required (session expired)"
        case .streamAccessExpired:
            return "Stream access expired"
        case .mediaForbidden:
            return "Media server returned HTTP 403"
        case .sessionMissed:
            return "Media server reported the stream session ended (session_missed)"
        case .rateLimited:
            return "Server rate limit reached (HTTP 429)"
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
        case .recordingBreakHold(let reason):
            return reason
        case .paused:
            return "Channel is paused"
        case .networkError(let message):
            return "Network error: \(message)"
        case .parsingError(let message):
            return "Parsing error: \(message)"
        case .fileError(let message):
            return "File error: \(message)"
        case .storageLimitReached(let availableBytes, let minimumBytes, let path):
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useGB, .useMB]
            formatter.countStyle = .file
            let available = formatter.string(fromByteCount: availableBytes)
            let minimum = formatter.string(fromByteCount: minimumBytes)
            return "Insufficient recording storage at \(path): \(available) available; \(minimum) must remain free"
        case .storageCapacityUnavailable(let path):
            return "Cannot determine available recording storage at \(path); recording was not started"
        }
    }
}
