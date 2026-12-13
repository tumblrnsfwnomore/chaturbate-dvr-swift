import Foundation

enum RecordingStoragePolicy {
    struct Status: Equatable, Sendable {
        let availableBytes: Int64
        let minimumBytes: Int64

        var isBlocked: Bool {
            minimumBytes > 0 && availableBytes < minimumBytes
        }
    }

    static func check(outputDirectory: String, minimumFreeSpaceGB: Int) throws -> Status {
        let minimumBytes = minimumFreeSpaceBytes(for: minimumFreeSpaceGB)
        let requestedURL = URL(fileURLWithPath: outputDirectory).standardizedFileURL
        var url = requestedURL
        while !FileManager.default.fileExists(atPath: url.path) {
            let parent = url.deletingLastPathComponent().standardizedFileURL
            guard parent.path != url.path else { break }
            url = parent
        }
        let values = try url.resourceValues(forKeys: [
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ])
        let availableBytes: Int64
        if let importantUsage = values.volumeAvailableCapacityForImportantUsage {
            availableBytes = importantUsage
        } else if let volumeCapacity = values.volumeAvailableCapacity {
            availableBytes = Int64(volumeCapacity)
        } else {
            throw ChaturbateError.storageCapacityUnavailable(requestedURL.path)
        }

        return Status(availableBytes: availableBytes, minimumBytes: minimumBytes)
    }

    static func minimumFreeSpaceBytes(for gigabytes: Int) -> Int64 {
        let maximumGigabytes = Int64.max / 1_073_741_824
        let clamped = min(max(Int64(clamping: gigabytes), 0), maximumGigabytes)
        return clamped * 1_073_741_824
    }

    static func isBlocked(availableBytes: Int64, minimumFreeSpaceGB: Int) -> Bool {
        Status(
            availableBytes: availableBytes,
            minimumBytes: minimumFreeSpaceBytes(for: minimumFreeSpaceGB)
        ).isBlocked
    }
}
