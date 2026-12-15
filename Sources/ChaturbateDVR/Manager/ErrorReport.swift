import Foundation

struct ErrorReportOptions: Codable {
    let logDirectory: String
    let days: Int
    let allSessions: Bool
}

struct ErrorReportResult: Codable {
    struct Count: Codable, Identifiable {
        let name: String
        let count: Int
        var id: String { name }
    }

    struct Entry: Codable, Identifiable {
        let id: Int
        let timestamp: String
        let channel: String?
        let category: String
        let description: String
        let isError: Bool
    }

    let text: String
    let eventCount: Int
    let errorCount: Int
    let scope: String
    let generated: String
    let notice: String?
    let coverageNotes: [String]
    let categories: [Count]
    let channels: [Count]
    let errors: [Entry]
    let timeline: [Entry]
}

enum ErrorReport {
    private struct Event {
        let date: Date
        let timestamp: String
        let channel: String?
        let category: String
        let description: String
        let isError: Bool
        let isLaunch: Bool
    }

    private static let maximumBytes = 32 * 1024 * 1024
    private static let maximumTimelineEvents = 300

    static func analyze(options: ErrorReportOptions, now: Date = Date(), byteLimit: Int = maximumBytes) throws -> ErrorReportResult {
        guard (1...31).contains(options.days),
              (1...maximumBytes).contains(byteLimit),
              let cutoff = Calendar.current.date(byAdding: .day, value: -options.days, to: now) else {
            throw ToolProcessError.invalidRequest
        }
        let scope = "Last \(options.days) day\(options.days == 1 ? "" : "s") · \(options.allSessions ? "All sessions" : "Latest session")"
        let directory = URL(fileURLWithPath: options.logDirectory, isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            let notice = "No application logs found for the selected period."
            return ErrorReportResult(text: notice, eventCount: 0, errorCount: 0, scope: scope, generated: "",
                                     notice: notice, coverageNotes: [], categories: [], channels: [], errors: [], timeline: [])
        }
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        dateFormatter.isLenient = false
        let cutoffDay = Calendar.current.startOfDay(for: cutoff)
        let today = Calendar.current.startOfDay(for: now)
        let prefix = "chaturbate-dvr-"
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ).filter { file in
            let name = file.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(".log") else { return false }
            let day = String(name.dropFirst(prefix.count).dropLast(4))
            guard day.count == 10, let date = dateFormatter.date(from: day),
                  dateFormatter.string(from: date) == day else { return false }
            return date >= cutoffDay && date <= today
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }

        var remaining = byteLimit
        var truncated = false
        var chunks: [(String, String)] = []
        for file in files {
            guard remaining > 0 else {
                truncated = true
                break
            }
            let values = try file.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            let count = min(UInt64(remaining), size)
            let offset = size - count
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: Int(count)) ?? Data()
            remaining -= data.count
            var content = String(decoding: data, as: UTF8.self)
            if offset > 0 {
                if let newline = content.firstIndex(of: "\n") {
                    content = String(content[content.index(after: newline)...])
                } else {
                    content = ""
                }
            }
            let day = String(file.lastPathComponent.dropFirst(prefix.count).dropLast(4))
            if !options.allSessions,
               let launch = content.range(
                of: #"(?m)^[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3} \[INFO\] \[app\] launched v[0-9.]+ · [A-Za-z0-9_-]+"#,
                options: [.regularExpression, .backwards]
               ) {
                chunks.append((day, String(content[launch.lowerBound...])))
                break
            }
            if offset > 0 { truncated = true }
            chunks.append((day, content))
        }

        let timestampFormatter = DateFormatter()
        timestampFormatter.locale = Locale(identifier: "en_US_POSIX")
        timestampFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        timestampFormatter.isLenient = false
        var events: [Event] = []
        for (day, content) in chunks.reversed() {
            for line in content.split(separator: "\n") {
                if let event = parse(String(line), day: day, formatter: timestampFormatter), event.date <= now {
                    events.append(event)
                }
            }
        }
        let latestLaunch = events.lastIndex(where: \.isLaunch)
        let sessionEvents: ArraySlice<Event>
        if !options.allSessions, let latestLaunch {
            sessionEvents = events[latestLaunch...]
        } else {
            sessionEvents = events[...]
        }
        let selected = sessionEvents.filter { $0.date >= cutoff }
        let errors = selected.filter(\.isError)
        var counts: [String: Int] = [:]
        for event in errors {
            counts[event.category, default: 0] += 1
        }
        var channelCounts: [String: Int] = [:]
        for event in errors {
            if let channel = event.channel {
                channelCounts[channel, default: 0] += 1
            }
        }
        let categories = counts.keys.sorted().map { ErrorReportResult.Count(name: $0, count: counts[$0]!) }
        let channels = channelCounts.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(50).map { ErrorReportResult.Count(name: $0.key, count: $0.value) }
        let generated = timestampFormatter.string(from: now)
        var coverageNotes: [String] = []
        if truncated {
            coverageNotes.append("Coverage limited to the newest \(byteLimit) bytes of selected logs; older events may be missing.")
        }
        if !options.allSessions && latestLaunch == nil {
            coverageNotes.append("No launch marker found in the scanned logs; session boundaries are unknown.")
        }
        var lines = [
            "Error report",
            "Scope: last \(options.days) day(s), \(options.allSessions ? "all sessions" : "latest session")",
            "Generated: \(generated) (local time)",
            "Events: \(selected.count); warning/error events: \(errors.count)"
        ]
        lines.append(contentsOf: coverageNotes)
        lines.append("Recognized events and other warnings are included; unrecognized warning details are omitted for privacy.")
        lines.append("Related relay and player failures are separate events, not additional HTTP responses.")
        if !counts.isEmpty {
            lines.append("")
            lines.append("Warning/error events by category:")
            for item in categories {
                lines.append("- \(item.name): \(item.count)")
            }
            if !channels.isEmpty {
                lines.append("")
                lines.append("Warning/error events by channel (up to 50):")
                for item in channels {
                    lines.append("- \(item.name): \(item.count)")
                }
            }
            lines.append("")
            lines.append("Recent warnings and errors (up to 100):")
            for event in errors.suffix(100) {
                let channel = event.channel.map { " [\($0)]" } ?? ""
                lines.append("\(event.timestamp)\(channel) \(event.description)")
            }
        }
        lines.append("")
        lines.append("Recent timeline (up to \(maximumTimelineEvents) events):")
        if selected.isEmpty {
            lines.append("No recognized events found in the selected scope.")
        } else {
            for event in selected.suffix(maximumTimelineEvents) {
                let channel = event.channel.map { " [\($0)]" } ?? ""
                lines.append("\(event.timestamp)\(channel) \(event.description)")
            }
            if selected.count > maximumTimelineEvents {
                lines.append("Earlier events omitted from the timeline; totals include all scanned events.")
            }
        }
        func entries(_ events: [Event]) -> [ErrorReportResult.Entry] {
            events.reversed().enumerated().map { index, event in
                ErrorReportResult.Entry(id: index, timestamp: event.timestamp, channel: event.channel,
                                        category: event.category, description: event.description, isError: event.isError)
            }
        }
        return ErrorReportResult(text: lines.joined(separator: "\n"), eventCount: selected.count, errorCount: errors.count,
                                 scope: scope, generated: generated, notice: nil, coverageNotes: coverageNotes,
                                 categories: categories, channels: channels,
                                 errors: entries(Array(errors.suffix(100))),
                                 timeline: entries(Array(selected.suffix(maximumTimelineEvents))))
    }

    private static func match(_ pattern: String, _ text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func parse(_ line: String, day: String, formatter: DateFormatter) -> Event? {
        guard line.count >= 13,
              line.contains("[WARN]") || line.contains("[ERROR]") || [
                "[app] launched", "[stream-diagnostic]", "[live-player]",
                "Attempting to refresh thumbnail from live stream", "Live thumbnail: ✓ updated",
                "Starting to record", "Recording slot acquired", "Recording file created", "Stopped recording",
                "Single-pass ffmpeg started", "Single-pass ffmpeg exited", "unavailable from CDN",
                "[recording] finalized", "Background check: channel is now online",
                "Channel is offline, trying again", "[media-tls] successful media request using HTTP/"
              ].contains(where: line.contains) else { return nil }
        let time = String(line.prefix(12))
        let timestamp = "\(day) \(time)"
        guard let date = formatter.date(from: timestamp),
              formatter.string(from: date) == timestamp else { return nil }
        let channelPattern = #"^\S+ \[(?:INFO|WARN|ERROR)\] \[([A-Za-z0-9_]{1,64})\] "#
        let reserved = Set(["app", "http", "hls", "manager", "media", "stream", "live"])
        var channel = match(channelPattern, line)
        if let value = channel, reserved.contains(value.lowercased()) { channel = nil }
        if channel == nil {
            channel = match(#"origin\.([A-Za-z0-9_]{1,64})\."#, line)
                ?? match(#"path=chaturbate\.com/([A-Za-z0-9_]{1,64})(?:[ /]|$)"#, line)
        }

        func event(_ category: String, _ description: String, error: Bool = false, launch: Bool = false) -> Event {
            Event(date: date, timestamp: timestamp, channel: channel, category: category,
                  description: description, isError: error, isLaunch: launch)
        }
        if line.contains("[app] launched") {
            let build = match(#"launched (v[0-9.]+ · [A-Za-z0-9_-]+)"#, line) ?? "unknown build"
            return event("App", "App launched: \(build)", launch: true)
        }
        if line.contains("[stream-diagnostic] mode=") {
            let mode = line.contains("mode=Player only") ? "Player only" :
                line.contains("mode=Player and thumbnails") ? "Player and thumbnails" : "Off"
            return event("Diagnostics", "Stream diagnostics: \(mode)")
        }
        if line.contains("[stream-diagnostic] event="),
           let name = match(#"event=([a-z_]+)"#, line),
           ["source_acquired", "paused_thumbnail_start", "paused_thumbnail_end", "waiting_thumbnail_start",
            "waiting_thumbnail_end", "recording_start", "recording_end", "recording_source_changed",
            "player_start", "player_end", "player_ready", "player_failure"].contains(name),
           let source = match(#"source=([0-9A-Fa-f-]{36})(?: |$)"#, line),
           UUID(uuidString: source) != nil {
            return event("Diagnostics", "Diagnostic: \(name) source=\(source)")
        }
        if line.contains("[http] global backoff started status=429") {
            let delay = match(#"delay_s=([0-9]{1,9})"#, line).map { " delay=\($0)s" } ?? ""
            return event("HTTP 429", "HTTP 429; global backoff\(delay)", error: true)
        }
        if line.contains("[http] status="),
           let code = match(#"status=([0-9]{3})"#, line),
           let status = Int(code), status >= 400 {
            let reasons = ["session_duplicated", "session_missed", "claims_denied", "viewer_restricted"]
            let reason = reasons.first { line.contains("body=\"w3: \($0)\"") }
            let detail = reason.map { " (\($0))" } ?? ""
            return event("HTTP \(code)", "HTTP \(code)\(detail)", error: true)
        }
        if line.contains("[http] transport error"),
           let code = match(#"code=(-?[0-9]{1,8})"#, line) {
            return event("Transport", "Transport error code=\(code)", error: true)
        }
        if line.contains("[hls-relay] upstream") {
            let consumer = match(#"consumer=(player|recording|unspecified)"#, line).map { " \($0)" } ?? ""
            return event("Relay", "HLS relay\(consumer) upstream failure", error: true)
        }
        if line.contains("[stream] HTML fallback failed; keeping XHR classification") {
            return nil
        }
        if line.contains("[stream] HTML fallback request failed; keeping XHR classification") {
            return event("Status fallback", "Status HTML fallback request failed; initial classification retained", error: true)
        }
        if line.contains("[live-player]") {
            if line.contains("source refresh failed") {
                return event("Player", "Player source refresh failed; cached URL not reused", error: true)
            }
            if line.contains("player item failed") || line.contains("failed to play") || line.contains("playback stalled")
                || line.contains("relay startup failed") || line.contains("relay URL failed") || line.contains("invalid stream URL") {
                let code = match(#"code=(-?[0-9]{1,8})"#, line).map { " code=\($0)" } ?? ""
                let label = line.contains("playback stalled") ? "Player stalled" : "Player failed"
                return event("Player", "\(label)\(code)", error: true)
            }
            for (marker, label) in [
                ("[live-player] started", "Player started"),
                ("[live-player] ready", "Player ready"),
                ("[live-player] stopped", "Player stopped"),
                ("[live-player] recovery requested", "Player recovery requested"),
                ("[live-player] recovery URL available", "Player recovery received a URL"),
                ("[live-player] recovery URL unavailable", "Player recovery did not receive a URL"),
                ("[live-player] recovery suppressed in diagnostics", "Player recovery suppressed in diagnostics")
            ] where line.contains(marker) {
                return event("Player", label)
            }
        }
        if line.contains("Single-pass ffmpeg exited"),
           let code = match(#"exited with status (-?[0-9]{1,8})"#, line),
           let status = Int(code) {
            return event("Recording", "Recording process exited status=\(status)", error: status != 0)
        }
        if line.contains("unavailable from CDN") {
            return event("Recording", "Recording segment unavailable from CDN", error: true)
        }
        for (marker, label) in [
            ("Attempting to refresh thumbnail from live stream", "Thumbnail extraction started"),
            ("Live thumbnail: ✓ updated", "Thumbnail updated"),
            ("Starting to record", "Recording requested"),
            ("Recording slot acquired", "Recording slot acquired"),
            ("Recording file created", "Recording file created"),
            ("Stopped recording", "Recording stopped"),
            ("Single-pass ffmpeg started", "Recording started"),
            ("[recording] finalized", "Recording finalized"),
            ("Background check: channel is now online", "Channel reported online"),
            ("Channel is offline, trying again", "Channel reported offline")
        ] where line.contains(marker) {
            return event("Activity", label)
        }
        if line.contains("Live thumbnail: ✗ failed") {
            return event("Thumbnail", "Thumbnail failed", error: true)
        }
        if line.contains("[media-tls] successful media request using HTTP/3.0") {
            return event("Transport", "Media request succeeded using HTTP/3")
        }
        if line.contains("[media-tls] successful media request using HTTP/2.0") {
            return event("Transport", "Media request succeeded using HTTP/2")
        }
        if line.contains("[http] media 403") {
            let transport: String
            if line.contains("transport=media-helper-HTTP/3.0") {
                transport = "HTTP/3"
            } else if line.contains("transport=media-helper-HTTP/2.0") {
                transport = "HTTP/2"
            } else if line.contains("transport=urlsession-fallback") {
                transport = "URLSession fallback"
            } else {
                transport = "unknown"
            }
            return event("Transport", "Media HTTP 403 transport: \(transport)")
        }
        if line.contains("[WARN]") || line.contains("[ERROR]") {
            let subsystem = ["recording", "manager", "webserver", "media-tls", "http", "preview"]
                .first { line.contains("[\($0)]") }
            let detail = subsystem.map { " (\($0))" } ?? ""
            return event("Other warning", "Other warning\(detail); details omitted", error: true)
        }
        return nil
    }
}
