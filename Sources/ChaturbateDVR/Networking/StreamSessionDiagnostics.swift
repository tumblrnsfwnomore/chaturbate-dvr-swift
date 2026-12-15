import CryptoKit
import Foundation

enum StreamSessionDiagnosticMode: String, Codable, CaseIterable, Identifiable {
    case off = "Off"
    case playerOnly = "Player only"
    case playerAndThumbnails = "Player and thumbnails"

    var id: String { rawValue }
}

final class StreamSessionDiagnostics: @unchecked Sendable {
    static let shared = StreamSessionDiagnostics()
    static var enabled: Bool { shared.currentMode != .off }
    static var pausedThumbnailsDisabled: Bool { shared.currentMode == .playerOnly }

    private let lock = NSLock()
    private var mode: StreamSessionDiagnosticMode
    private let key = SymmetricKey(size: .bits256)
    private var sources: [Data: String] = [:]
    private var sourceOrder: [Data] = []
    private let maximumSources = 1024

    init(mode: StreamSessionDiagnosticMode = .off) {
        self.mode = mode
    }

    var currentMode: StreamSessionDiagnosticMode {
        lock.lock()
        defer { lock.unlock() }
        return mode
    }

    func setMode(_ mode: StreamSessionDiagnosticMode) {
        lock.lock()
        self.mode = mode
        lock.unlock()
    }

    func sourceID(for source: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard mode != .off else { return nil }
        let digest = Data(HMAC<SHA256>.authenticationCode(for: Data(source.utf8), using: key))
        if let existing = sources[digest] {
            return existing
        }
        if sourceOrder.count == maximumSources {
            sources.removeValue(forKey: sourceOrder.removeFirst())
        }
        let id = UUID().uuidString
        sources[digest] = id
        sourceOrder.append(digest)
        return id
    }

    func event(_ name: String, channel: String, source: String) async {
        guard let id = sourceID(for: source) else { return }
        await FileLogger.shared.log("[stream-diagnostic] event=\(name) source=\(id)", channel: channel)
    }
}
