import Foundation

struct BioMetadata: Codable, Equatable {
    var gender: String? // e.g., "A Woman", "A Man"
    var followers: Int?
    var location: String?
    var body: String? // e.g., "36 / 23 / 37"
    var language: String?
    var tags: [String]?
    var lastBioRefresh: Int64? // timestamp of last bio fetch
    
    init(
        gender: String? = nil,
        followers: Int? = nil,
        location: String? = nil,
        body: String? = nil,
        language: String? = nil,
        tags: [String]? = nil,
        lastBioRefresh: Int64? = nil
    ) {
        self.gender = gender
        self.followers = followers
        self.location = location
        self.body = body
        self.language = language
        self.tags = tags
        self.lastBioRefresh = lastBioRefresh
    }
}

enum BreakScreenTemplateSource: String, Codable {
    case manual
    case ocr
}

struct BreakScreenTemplate: Codable, Equatable {
    let signature: [UInt8]
    let source: BreakScreenTemplateSource
    let capturedAt: Int64
}

enum ChannelInvalidReason: String, Codable {
    case notFound = "not_found"
    case banned = "banned"
}

struct ChannelConfig: Codable, Identifiable {
    var id: String { username }
    var isAutoRecordEnabled: Bool
    var username: String
    var outputDirectory: String
    var framerate: Int
    var resolution: Int
    var pattern: String
    var maxDuration: Int // minutes
    var maxFilesize: Int // MB
    var maxSessionDuration: Int // minutes, 0 = unlimited
    var maxSessionFilesize: Int // MB, 0 = unlimited
    var createdAt: Int64
    var lastOnlineAt: Int64?
    var recordingHistory: [String]
    var isInvalid: Bool
    var invalidReason: ChannelInvalidReason?
    var bioMetadata: BioMetadata?
    var aliases: [String] // former or alternate usernames that redirect to this channel
    var breakScreenTemplate: BreakScreenTemplate?
    var isFavorite: Bool = false
    var deletedAt: Int64?

    var isDeleted: Bool {
        deletedAt != nil
    }
    
    init(
        isAutoRecordEnabled: Bool = true,
        username: String,
        outputDirectory: String = "",
        framerate: Int = 30,
        resolution: Int = 1080,
        pattern: String = "{{.Username}}_{{.Year}}-{{.Month}}-{{.Day}}_{{.Hour}}-{{.Minute}}-{{.Second}}{{if .Sequence}}_{{.Sequence}}{{end}}",
        maxDuration: Int = 0,
        maxFilesize: Int = 0,
        maxSessionDuration: Int = 0,
        maxSessionFilesize: Int = 0,
        createdAt: Int64? = nil,
        lastOnlineAt: Int64? = nil,
        recordingHistory: [String] = [],
        isInvalid: Bool = false,
        invalidReason: ChannelInvalidReason? = nil,
        bioMetadata: BioMetadata? = nil,
        aliases: [String] = [],
        breakScreenTemplate: BreakScreenTemplate? = nil,
        isFavorite: Bool = false,
        deletedAt: Int64? = nil
    ) {
        self.isAutoRecordEnabled = isAutoRecordEnabled
        self.username = Self.sanitizeUsername(username)
        self.outputDirectory = outputDirectory
        self.framerate = framerate
        self.resolution = resolution
        self.pattern = pattern
        self.maxDuration = maxDuration
        self.maxFilesize = maxFilesize
        self.maxSessionDuration = maxSessionDuration
        self.maxSessionFilesize = maxSessionFilesize
        self.createdAt = createdAt ?? Int64(Date().timeIntervalSince1970)
        self.lastOnlineAt = lastOnlineAt
        self.recordingHistory = recordingHistory
        self.isInvalid = isInvalid
        self.invalidReason = invalidReason ?? (isInvalid ? .notFound : nil)
        self.bioMetadata = bioMetadata
        self.aliases = Self.normalizeAliases(aliases, excluding: self.username)
        self.breakScreenTemplate = breakScreenTemplate
        self.isFavorite = isFavorite
        self.deletedAt = deletedAt
    }

    private enum CodingKeys: String, CodingKey {
        case isAutoRecordEnabled
        case isPaused // legacy key for backward compatibility
        case username
        case outputDirectory
        case framerate
        case resolution
        case pattern
        case maxDuration
        case maxFilesize
        case maxSessionDuration
        case maxSessionFilesize
        case createdAt
        case lastOnlineAt
        case recordingHistory
        case isInvalid
        case invalidReason
        case bioMetadata
        case aliases
        case breakScreenTemplate
        case isFavorite
        case deletedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Support both new and legacy keys for backward compatibility
        if container.contains(.isAutoRecordEnabled) {
            isAutoRecordEnabled = try container.decode(Bool.self, forKey: .isAutoRecordEnabled)
        } else if container.contains(.isPaused) {
            // Legacy: isPaused was inverted logic, so invert it back
            let wasPaused = try container.decode(Bool.self, forKey: .isPaused)
            isAutoRecordEnabled = !wasPaused
        } else {
            isAutoRecordEnabled = true // default to enabled if neither key exists
        }
        username = Self.sanitizeUsername(try container.decode(String.self, forKey: .username))
        outputDirectory = try container.decodeIfPresent(String.self, forKey: .outputDirectory) ?? ""
        framerate = try container.decode(Int.self, forKey: .framerate)
        resolution = try container.decode(Int.self, forKey: .resolution)
        pattern = try container.decode(String.self, forKey: .pattern)
        maxDuration = try container.decode(Int.self, forKey: .maxDuration)
        maxFilesize = try container.decode(Int.self, forKey: .maxFilesize)
        maxSessionDuration = try container.decodeIfPresent(Int.self, forKey: .maxSessionDuration) ?? 0
        maxSessionFilesize = try container.decodeIfPresent(Int.self, forKey: .maxSessionFilesize) ?? 0
        createdAt = try container.decode(Int64.self, forKey: .createdAt)
        lastOnlineAt = try container.decodeIfPresent(Int64.self, forKey: .lastOnlineAt)
        recordingHistory = try container.decodeIfPresent([String].self, forKey: .recordingHistory) ?? []
        isInvalid = try container.decodeIfPresent(Bool.self, forKey: .isInvalid) ?? false
        invalidReason = try container.decodeIfPresent(ChannelInvalidReason.self, forKey: .invalidReason)
            ?? (isInvalid ? .notFound : nil)
        bioMetadata = try container.decodeIfPresent(BioMetadata.self, forKey: .bioMetadata)
        aliases = Self.normalizeAliases(try container.decodeIfPresent([String].self, forKey: .aliases) ?? [], excluding: username)
        breakScreenTemplate = try container.decodeIfPresent(BreakScreenTemplate.self, forKey: .breakScreenTemplate)
        isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        deletedAt = try container.decodeIfPresent(Int64.self, forKey: .deletedAt)
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isAutoRecordEnabled, forKey: .isAutoRecordEnabled)
        try container.encode(username, forKey: .username)
        try container.encode(outputDirectory, forKey: .outputDirectory)
        try container.encode(framerate, forKey: .framerate)
        try container.encode(resolution, forKey: .resolution)
        try container.encode(pattern, forKey: .pattern)
        try container.encode(maxDuration, forKey: .maxDuration)
        try container.encode(maxFilesize, forKey: .maxFilesize)
        try container.encode(maxSessionDuration, forKey: .maxSessionDuration)
        try container.encode(maxSessionFilesize, forKey: .maxSessionFilesize)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(lastOnlineAt, forKey: .lastOnlineAt)
        try container.encode(recordingHistory, forKey: .recordingHistory)
        try container.encode(isInvalid, forKey: .isInvalid)
        try container.encodeIfPresent(invalidReason, forKey: .invalidReason)
        try container.encodeIfPresent(bioMetadata, forKey: .bioMetadata)
        try container.encode(aliases, forKey: .aliases)
        try container.encodeIfPresent(breakScreenTemplate, forKey: .breakScreenTemplate)
        try container.encode(isFavorite, forKey: .isFavorite)
        try container.encodeIfPresent(deletedAt, forKey: .deletedAt)
    }
    
    private static func sanitizeUsername(_ username: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        return username.components(separatedBy: allowed.inverted).joined()
            .trimmingCharacters(in: .whitespaces)
    }

    /// Sanitizes, de-duplicates (case-insensitively), and drops the canonical username from an alias list.
    static func normalizeAliases(_ aliases: [String], excluding canonical: String) -> [String] {
        var seen = Set<String>([canonical.lowercased()])
        var result: [String] = []
        for alias in aliases {
            let cleaned = sanitizeUsername(alias)
            guard !cleaned.isEmpty, seen.insert(cleaned.lowercased()).inserted else { continue }
            result.append(cleaned)
        }
        return result
    }
}

struct ChannelInfo: Identifiable {
    var id: String { username }
    var isOnline: Bool
    var isPrivate: Bool
    var isAway: Bool
    var isHidden: Bool
    var isAutoRecordEnabled: Bool
    var isFavorite: Bool
    var isRecordingSessionBlocked: Bool
    var isPausedBySessionLimit: Bool
    var isActivelyRecording: Bool
    var isManualRecording: Bool  // True if this recording was started by a manual "Record Now" request
    var username: String
    var duration: String
    var filesize: String
    var filename: String?
    var streamedAt: String?
    var lastOnlineAt: String?
    var lastOnlineAtUnix: Int64?
    var onlineSinceAt: String?
    var onlineSinceAtUnix: Int64?
    var recordings: [String]
    var recordingsDirectory: String
    var maxDuration: String
    var maxFilesize: String
    var createdAt: Int64
    var logs: [String]
    var thumbnailPath: String?
    var liveStreamURL: String?
    var isChecking: Bool
    var isWaitingForRecordingSlot: Bool
    var isInvalid: Bool
    var invalidReason: ChannelInvalidReason?
    var cloudflareBlockCount: Int
    var isPersonDetected: Bool?
    var isNoPersonDetected: Bool
    var noPersonDurationSeconds: Int
    var segmentRetryCount: Int
    var consecutiveSegmentFailures: Int
    var lastSegmentFailureAt: String?
    var timelineMismatchCount: Int
    var lastTimelineMismatchAt: String?
    var bioMetadata: BioMetadata?
    var globalRecordingEnabled: Bool
    var isManualBreakOverrideActive: Bool
}

struct RuntimeDiagnostics {
    var activeRequests: Int
    var queuedRequests: Int
    var maxConcurrentRequests: Int
    var requestQueueSaturated: Bool
    var averageQueueWaitMs: Int
    var maxQueueWaitMs: Int
    var checkingChannels: Int
    var degradedChannels: Int
    var cloudflareBlockedChannels: Int
    var globalBackoffSecondsRemaining: Int
    var globalBackoffFailureRounds: Int
    var globalRecoveryProbeInFlight: Bool
    var activeRecordings: Int
    var queuedRecordings: Int
    var maxConcurrentRecordings: Int
    var activeManualRecordings: Int  // Separate count for manual recordings
    var activeAutomaticRecordings: Int  // Separate count for automatic recordings

    static let empty = RuntimeDiagnostics(
        activeRequests: 0,
        queuedRequests: 0,
        maxConcurrentRequests: 0,
        requestQueueSaturated: false,
        averageQueueWaitMs: 0,
        maxQueueWaitMs: 0,
        checkingChannels: 0,
        degradedChannels: 0,
        cloudflareBlockedChannels: 0,
        globalBackoffSecondsRemaining: 0,
        globalBackoffFailureRounds: 0,
        globalRecoveryProbeInFlight: false,
        activeRecordings: 0,
        queuedRecordings: 0,
        maxConcurrentRecordings: 0,
        activeManualRecordings: 0,
        activeAutomaticRecordings: 0
    )
}

enum AuthMode: String, Codable, CaseIterable, Identifiable {
    case inAppWebView = "In-App Login"
    case browserCookies = "Browser Cookies (Legacy)"

    var id: String { rawValue }
}

enum SleepMode: String, Codable, CaseIterable, Identifiable {
    case off = "Off"
    case timer = "Sleep timer"
    case auto = "Auto sleep"

    var id: String { rawValue }
}

struct AppConfig: Codable {
    static let defaultBreakScreenOCRKeywords: [String] = [
        "BRB",
        "Be right back",
        "Back soon",
        "Back later",
        "On break",
        "Taking a break",
        "Break time",
        "Show is over",
        "Stream is over",
        "Livestream ending",
        "Live stream ending",
        "Stream ending",
        "Broadcast is over",
        "End of show",
        "End of stream",
        "Livestream ended",
        "Live stream ended",
        "Stream ended",
        "Thanks for watching",
        "Thank you for watching",
        "See you next time",
        "See you tomorrow",
        "See you soon",
        "See you later",
        "Goodnight",
        "Signing off",
        "Going offline",
        "I'm offline",
        "Offline for the night"
    ]

    var framerate: Int = 30
    var resolution: Int = 1080
    var outputDirectory: String = ""
    var minimumFreeSpaceGB: Int = 10
    var pattern: String = "{{.Username}}_{{.Year}}-{{.Month}}-{{.Day}}_{{.Hour}}-{{.Minute}}-{{.Second}}{{if .Sequence}}_{{.Sequence}}{{end}}"
    var maxDuration: Int = 0
    var maxFilesize: Int = 0
    var interval: Int = 1 // minutes
    var authMode: AuthMode = .inAppWebView
    var selectedBrowser: SupportedBrowser = .none
    var inAppCookies: [String: String] = [:]
    var inAppUserAgent: String = ""
    var loggedInUsername: String = ""
    var hasCompletedOnboarding: Bool = false
    var domain: String = "https://chaturbate.com/"
    var maxConcurrentRequests: Int = 4 // max concurrent API requests across all channels
    var maxConcurrentRecordings: Int = 0 // 0 means unlimited concurrent recordings
    var maxConcurrentFinalizations: Int = 1
    var breakStaticThresholdMinutes: Int = 10
    var breakNoPersonNoMotionThresholdMinutes: Int = 3
    var breakAnalysisIntervalSeconds: Int = 10
    // OCR requests are optional, rate-limited, and isolated from person detection.
    var breakScreenOCREnabled: Bool = true
    var breakScreenOCRIntervalSeconds: Int = 30
    var breakScreenOCRTimeoutSeconds: Int = 5
    var breakScreenOCRRequiredMatches: Int = 2
    var breakScreenOCRCircuitFailures: Int = 3
    var breakScreenOCRCircuitCooldownMinutes: Int = 15
    var breakScreenOCRKeywords: [String] = AppConfig.defaultBreakScreenOCRKeywords
    var breakScreenOCRSuggestedKeywords: [String] = []
    var webServerEnabled: Bool = false
    var webServerPort: Int = 8888
    var offlineMode: Bool = false
    var recordingEnabled: Bool = true
    var sleepMode: SleepMode = .off
    var sleepTimerMinutes: Int = 60
    var sleepTimerEndsAt: Int64? = nil
    var logRetentionDays: Int = 30
    var streamSessionDiagnosticMode: StreamSessionDiagnosticMode = .off
    // Record with one ffmpeg process instead of segment-by-segment writes.
    var singlePassRecordingEnabled: Bool = true
    var retentionEnabled: Bool = false
    var retentionUseMaximumAge: Bool = true
    var retentionMaximumAgeDays: Int = 90
    var retentionMaximumBytesPerChannel: Int64? = nil
    var retentionMaximumDurationSecondsPerChannel: Double? = nil
    var retentionLastSweepAt: Int64? = nil
    
    // Custom decoding to handle missing selectedBrowser from old configs
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        framerate = try container.decodeIfPresent(Int.self, forKey: .framerate) ?? 30
        resolution = try container.decodeIfPresent(Int.self, forKey: .resolution) ?? 1080
        outputDirectory = try container.decodeIfPresent(String.self, forKey: .outputDirectory) ?? ""
        minimumFreeSpaceGB = try container.decodeIfPresent(Int.self, forKey: .minimumFreeSpaceGB) ?? 10
        pattern = try container.decodeIfPresent(String.self, forKey: .pattern) ?? "{{.Username}}_{{.Year}}-{{.Month}}-{{.Day}}_{{.Hour}}-{{.Minute}}-{{.Second}}{{if .Sequence}}_{{.Sequence}}{{end}}"
        maxDuration = try container.decodeIfPresent(Int.self, forKey: .maxDuration) ?? 0
        maxFilesize = try container.decodeIfPresent(Int.self, forKey: .maxFilesize) ?? 0
        interval = try container.decodeIfPresent(Int.self, forKey: .interval) ?? 1
        selectedBrowser = try container.decodeIfPresent(SupportedBrowser.self, forKey: .selectedBrowser) ?? .none
        authMode = try container.decodeIfPresent(AuthMode.self, forKey: .authMode)
            ?? (selectedBrowser == .none ? .inAppWebView : .browserCookies)
        inAppCookies = try container.decodeIfPresent([String: String].self, forKey: .inAppCookies) ?? [:]
        inAppUserAgent = try container.decodeIfPresent(String.self, forKey: .inAppUserAgent) ?? ""
        loggedInUsername = try container.decodeIfPresent(String.self, forKey: .loggedInUsername) ?? ""
        hasCompletedOnboarding = try container.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? true
        domain = try container.decodeIfPresent(String.self, forKey: .domain) ?? "https://chaturbate.com/"
        maxConcurrentRequests = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentRequests) ?? 4
        maxConcurrentRecordings = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentRecordings) ?? 0
        maxConcurrentFinalizations = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentFinalizations) ?? 1
        breakStaticThresholdMinutes = try container.decodeIfPresent(Int.self, forKey: .breakStaticThresholdMinutes) ?? 10
        breakNoPersonNoMotionThresholdMinutes = try container.decodeIfPresent(Int.self, forKey: .breakNoPersonNoMotionThresholdMinutes) ?? 3
        breakAnalysisIntervalSeconds = try container.decodeIfPresent(Int.self, forKey: .breakAnalysisIntervalSeconds) ?? 10
        breakScreenOCREnabled = try container.decodeIfPresent(Bool.self, forKey: .breakScreenOCREnabled) ?? true
        breakScreenOCRIntervalSeconds = try container.decodeIfPresent(Int.self, forKey: .breakScreenOCRIntervalSeconds) ?? 30
        breakScreenOCRTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .breakScreenOCRTimeoutSeconds) ?? 5
        breakScreenOCRRequiredMatches = try container.decodeIfPresent(Int.self, forKey: .breakScreenOCRRequiredMatches) ?? 2
        breakScreenOCRCircuitFailures = try container.decodeIfPresent(Int.self, forKey: .breakScreenOCRCircuitFailures) ?? 3
        breakScreenOCRCircuitCooldownMinutes = try container.decodeIfPresent(Int.self, forKey: .breakScreenOCRCircuitCooldownMinutes) ?? 15
        let decodedKeywords = try container.decodeIfPresent([String].self, forKey: .breakScreenOCRKeywords)
        breakScreenOCRKeywords = (decodedKeywords?.isEmpty == false)
            ? decodedKeywords!
            : AppConfig.defaultBreakScreenOCRKeywords
        breakScreenOCRSuggestedKeywords = try container.decodeIfPresent([String].self, forKey: .breakScreenOCRSuggestedKeywords) ?? []
        webServerEnabled = try container.decodeIfPresent(Bool.self, forKey: .webServerEnabled) ?? false
        webServerPort = try container.decodeIfPresent(Int.self, forKey: .webServerPort) ?? 8888
        offlineMode = try container.decodeIfPresent(Bool.self, forKey: .offlineMode) ?? false
        recordingEnabled = try container.decodeIfPresent(Bool.self, forKey: .recordingEnabled) ?? true
        sleepMode = try container.decodeIfPresent(SleepMode.self, forKey: .sleepMode) ?? .off
        sleepTimerMinutes = try container.decodeIfPresent(Int.self, forKey: .sleepTimerMinutes) ?? 60
        sleepTimerEndsAt = try container.decodeIfPresent(Int64.self, forKey: .sleepTimerEndsAt)
        logRetentionDays = try container.decodeIfPresent(Int.self, forKey: .logRetentionDays) ?? 30
        streamSessionDiagnosticMode = try container.decodeIfPresent(StreamSessionDiagnosticMode.self, forKey: .streamSessionDiagnosticMode) ?? .off
        singlePassRecordingEnabled = try container.decodeIfPresent(Bool.self, forKey: .singlePassRecordingEnabled) ?? true
        retentionEnabled = try container.decodeIfPresent(Bool.self, forKey: .retentionEnabled) ?? false
        retentionUseMaximumAge = try container.decodeIfPresent(Bool.self, forKey: .retentionUseMaximumAge) ?? true
        retentionMaximumAgeDays = try container.decodeIfPresent(Int.self, forKey: .retentionMaximumAgeDays) ?? 90
        retentionMaximumBytesPerChannel = try container.decodeIfPresent(Int64.self, forKey: .retentionMaximumBytesPerChannel)
        retentionMaximumDurationSecondsPerChannel = try container.decodeIfPresent(Double.self, forKey: .retentionMaximumDurationSecondsPerChannel)
        retentionLastSweepAt = try container.decodeIfPresent(Int64.self, forKey: .retentionLastSweepAt)
    }
    
    init() {
        // Default initializer for new instances
    }
    
    private enum CodingKeys: String, CodingKey {
        case framerate, resolution, outputDirectory, minimumFreeSpaceGB, pattern
        case maxDuration, maxFilesize, interval
        case authMode, selectedBrowser
        case inAppCookies, inAppUserAgent, loggedInUsername, hasCompletedOnboarding
        case domain, maxConcurrentRequests
        case maxConcurrentRecordings
        case maxConcurrentFinalizations
        case breakStaticThresholdMinutes
        case breakNoPersonNoMotionThresholdMinutes
        case breakAnalysisIntervalSeconds
        case breakScreenOCREnabled
        case breakScreenOCRIntervalSeconds
        case breakScreenOCRTimeoutSeconds
        case breakScreenOCRRequiredMatches
        case breakScreenOCRCircuitFailures
        case breakScreenOCRCircuitCooldownMinutes
        case breakScreenOCRKeywords
        case breakScreenOCRSuggestedKeywords
        case webServerEnabled
        case webServerPort
        case offlineMode
        case recordingEnabled
        case sleepMode
        case sleepTimerMinutes
        case sleepTimerEndsAt
        case logRetentionDays
        case streamSessionDiagnosticMode
        case singlePassRecordingEnabled
        case retentionEnabled
        case retentionUseMaximumAge
        case retentionMaximumAgeDays
        case retentionMaximumBytesPerChannel
        case retentionMaximumDurationSecondsPerChannel
        case retentionLastSweepAt
    }
    
    func getOutputPath() -> String {
        if outputDirectory.isEmpty {
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            return documents.appendingPathComponent("ChaturbateDVR").path
        }
        return outputDirectory
    }
    
    func getUserAgent() -> String {
        if authMode == .inAppWebView, !inAppUserAgent.isEmpty {
            return inAppUserAgent
        }
        return selectedBrowser.userAgent
    }
    
    func getCookies() async -> String {
        if authMode == .inAppWebView {
            if inAppCookies.isEmpty {
                return ""
            }
            return inAppCookies.keys.sorted().compactMap { name in
                guard let value = inAppCookies[name], !value.isEmpty else { return nil }
                return "\(name)=\(value)"
            }.joined(separator: "; ")
        }

        let extractor = BrowserCookieExtractor()
        return await extractor.extractCookies(for: selectedBrowser, domain: "chaturbate.com")
    }

    func hasValidInAppSession() -> Bool {
        !inAppCookies["sessionid", default: ""].isEmpty
            && !inAppCookies["csrftoken", default: ""].isEmpty
    }

    func isAuthenticated() -> Bool {
        switch authMode {
        case .inAppWebView:
            return hasValidInAppSession()
        case .browserCookies:
            return selectedBrowser != .none
        }
    }
}
