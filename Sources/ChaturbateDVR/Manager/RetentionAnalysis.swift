import Foundation

struct RetentionAnalysisOptions: Codable {
    let appFolder: String
    let maximumAgeDays: Int?
    let maximumBytesPerChannel: Int64?
    let maximumDurationSecondsPerChannel: Double?
    let protectedChannels: [String]
}

struct RetentionAnalysisResult: Codable {
    struct Channel: Codable, Identifiable {
        let name: String
        let recordingCount: Int
        let deleteCount: Int
        let totalBytes: Int64
        let deleteBytes: Int64
        let totalDurationSeconds: Double
        let deleteDurationSeconds: Double
        let retainedBytes: Int64
        let retainedDurationSeconds: Double
        var id: String { name }
    }

    struct Candidate: Codable, Identifiable {
        let id: String
        let path: String
        let channel: String
        let recordedAt: String
        let sizeBytes: Int64
        let durationSeconds: Double
        let reasons: [String]
    }

    let generatedAt: String
    let policyDescription: String
    let recordingCount: Int
    let candidateCount: Int
    let totalBytes: Int64
    let deleteBytes: Int64
    let totalDurationSeconds: Double
    let deleteDurationSeconds: Double
    let channels: [Channel]
    let candidates: [Candidate]
    let report: String
}

struct RetentionSweepResult: Sendable {
    let analysis: RetentionAnalysisResult
    let movedPaths: [String]
    let failures: [String: String]
}

enum RetentionAnalysis {
    static func analyze(options: RetentionAnalysisOptions, now: Date = Date()) async throws -> RetentionAnalysisResult {
        try validate(options)
        let ledger = RecordingLedger(
            appFolder: URL(fileURLWithPath: options.appFolder, isDirectory: true),
            readOnly: true
        )
        let entries = await ledger.fetchLibraryEntries()
        return analyze(entries: entries, options: options, now: now)
    }

    static func analyze(
        entries: [RecordingLedgerEntry],
        options: RetentionAnalysisOptions,
        now: Date = Date()
    ) -> RetentionAnalysisResult {
        let protectedChannels = Set(options.protectedChannels.map { $0.lowercased() })
        let eligible = entries.filter {
            $0.fileExists && !$0.isActive && !$0.isFinalizing && !$0.isDiscarded
                && !protectedChannels.contains($0.channelUsername.lowercased())
        }
        let cutoff = options.maximumAgeDays.map {
            Calendar.current.date(byAdding: .day, value: -$0, to: now) ?? .distantPast
        }
        let groups = Dictionary(grouping: eligible, by: \.channelUsername)
        var summaries: [RetentionAnalysisResult.Channel] = []
        var candidates: [RetentionCandidate] = []

        for (channel, channelEntries) in groups {
            let totalBytes = channelEntries.reduce(Int64(0)) { $0 + max(0, $1.fileSizeBytes) }
            let totalDuration = channelEntries.reduce(0.0) { $0 + duration(for: $1) }
            var retainedBytes = totalBytes
            var retainedDuration = totalDuration
            let sorted = channelEntries.sorted {
                let lhsDate = recordingDate($0)
                let rhsDate = recordingDate($1)
                return lhsDate == rhsDate ? $0.path < $1.path : lhsDate < rhsDate
            }
            for entry in sorted {
                if entry.isFavorite {
                    continue
                }
                let ageExpired = cutoff.map { recordingDate(entry) < $0 } == true
                let bytesWouldExceed = options.maximumBytesPerChannel.map { retainedBytes > $0 } == true
                let durationWouldExceed = options.maximumDurationSecondsPerChannel.map {
                    retainedDuration > $0
                } == true
                if !ageExpired && !bytesWouldExceed && !durationWouldExceed {
                    continue
                }
                var reasons: [String] = []
                if ageExpired {
                    reasons.append("older than \(options.maximumAgeDays!) days")
                } else {
                    if bytesWouldExceed {
                        reasons.append("per-channel storage cap")
                    }
                    if durationWouldExceed {
                        reasons.append("per-channel recorded-time cap")
                    }
                }
                let size = max(0, entry.fileSizeBytes)
                let duration = duration(for: entry)
                retainedBytes -= size
                retainedDuration -= duration
                candidates.append(RetentionCandidate(entry: entry, reasons: reasons))
            }

            let channelCandidates = candidates.filter { $0.entry.channelUsername == channel }
            summaries.append(RetentionAnalysisResult.Channel(
                name: channel,
                recordingCount: channelEntries.count,
                deleteCount: channelCandidates.count,
                totalBytes: totalBytes,
                deleteBytes: channelCandidates.reduce(Int64(0)) { $0 + max(0, $1.entry.fileSizeBytes) },
                totalDurationSeconds: totalDuration,
                deleteDurationSeconds: channelCandidates.reduce(0.0) { $0 + duration(for: $1.entry) },
                retainedBytes: retainedBytes,
                retainedDurationSeconds: max(0, retainedDuration)
            ))
        }

        summaries.sort {
            $0.deleteBytes == $1.deleteBytes
                ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                : $0.deleteBytes > $1.deleteBytes
        }
        candidates.sort {
            let lhs = recordingDate($0.entry)
            let rhs = recordingDate($1.entry)
            return lhs == rhs ? $0.entry.path < $1.entry.path : lhs < rhs
        }

        let timestampFormatter = DateFormatter()
        timestampFormatter.locale = Locale(identifier: "en_US_POSIX")
        timestampFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        let resultCandidates = candidates.map {
            RetentionAnalysisResult.Candidate(
                id: $0.entry.path,
                path: $0.entry.path,
                channel: $0.entry.channelUsername,
                recordedAt: timestampFormatter.string(from: recordingDate($0.entry)),
                sizeBytes: max(0, $0.entry.fileSizeBytes),
                durationSeconds: duration(for: $0.entry),
                reasons: $0.reasons
            )
        }
        let deleteBytes = resultCandidates.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let deleteDuration = resultCandidates.reduce(0.0) { $0 + $1.durationSeconds }
        let totalBytes = summaries.reduce(Int64(0)) { $0 + $1.totalBytes }
        let totalDuration = summaries.reduce(0.0) { $0 + $1.totalDurationSeconds }
        let policy = policyDescription(options)
        let report = buildReport(
            generatedAt: timestampFormatter.string(from: now),
            policy: policy,
            channels: summaries,
            candidates: resultCandidates,
            recordingCount: eligible.count,
            totalBytes: totalBytes,
            totalDuration: totalDuration
        )
        return RetentionAnalysisResult(
            generatedAt: timestampFormatter.string(from: now),
            policyDescription: policy,
            recordingCount: eligible.count,
            candidateCount: resultCandidates.count,
            totalBytes: totalBytes,
            deleteBytes: deleteBytes,
            totalDurationSeconds: totalDuration,
            deleteDurationSeconds: deleteDuration,
            channels: summaries,
            candidates: resultCandidates,
            report: report
        )
    }

    private struct RetentionCandidate {
        let entry: RecordingLedgerEntry
        let reasons: [String]
    }

    private static func validate(_ options: RetentionAnalysisOptions) throws {
        guard options.maximumAgeDays.map({ $0 > 0 }) ?? true,
              options.maximumBytesPerChannel.map({ $0 > 0 }) ?? true,
              options.maximumDurationSecondsPerChannel.map({ $0 > 0 }) ?? true,
              (
            options.maximumAgeDays != nil
                || options.maximumBytesPerChannel != nil
                || options.maximumDurationSecondsPerChannel != nil
              ) else {
            throw ToolProcessError.invalidRequest
        }
    }

    private static func recordingDate(_ entry: RecordingLedgerEntry) -> Date {
        entry.endedAt ?? entry.startedAt ?? entry.modifiedAt
    }

    private static func duration(for entry: RecordingLedgerEntry) -> Double {
        max(0, entry.mediaDurationSeconds ?? entry.durationSeconds)
    }

    private static func policyDescription(_ options: RetentionAnalysisOptions) -> String {
        var rules: [String] = []
        if let days = options.maximumAgeDays {
            rules.append("age > \(days) days")
        }
        if let bytes = options.maximumBytesPerChannel {
            rules.append("storage > \(formatBytes(bytes)) per channel")
        }
        if let duration = options.maximumDurationSecondsPerChannel {
            rules.append("recorded time > \(formatDuration(duration)) per channel")
        }
        return rules.joined(separator: "; ")
    }

    private static func buildReport(
        generatedAt: String,
        policy: String,
        channels: [RetentionAnalysisResult.Channel],
        candidates: [RetentionAnalysisResult.Candidate],
        recordingCount: Int,
        totalBytes: Int64,
        totalDuration: Double
    ) -> String {
        let deleteBytes = candidates.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let deleteDuration = candidates.reduce(0.0) { $0 + $1.durationSeconds }
        var lines = [
            "ChaturbateDVR retention analysis",
            "Generated: \(generatedAt) (local time)",
            "Policy simulation: \(policy)",
            "Recordings analyzed: \(recordingCount); storage: \(formatBytes(totalBytes)); recorded time: \(formatDuration(totalDuration))",
            "Would delete: \(candidates.count); storage freed: \(formatBytes(deleteBytes)); recorded time removed: \(formatDuration(deleteDuration))",
            "Dry run only: no files or ledger rows were changed.",
            "",
            "By channel:"
        ]
        for channel in channels {
            lines.append(
                "- \(channel.name): delete \(channel.deleteCount)/\(channel.recordingCount), "
                    + "\(formatBytes(channel.deleteBytes))/\(formatBytes(channel.totalBytes)), "
                    + "\(formatDuration(channel.deleteDurationSeconds))/\(formatDuration(channel.totalDurationSeconds)); "
                    + "retain \(formatBytes(channel.retainedBytes)), \(formatDuration(channel.retainedDurationSeconds))"
            )
        }
        lines.append("")
        lines.append("Deletion candidates (oldest first):")
        for candidate in candidates {
            lines.append(
                "- \(candidate.recordedAt) [\(candidate.channel)] \(candidate.path) "
                    + "(\(formatBytes(candidate.sizeBytes)), \(formatDuration(candidate.durationSeconds)); "
                    + "\(candidate.reasons.joined(separator: ", ")))"
            )
        }
        return lines.joined(separator: "\n")
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return formatter.string(from: seconds) ?? "0m"
    }
}
