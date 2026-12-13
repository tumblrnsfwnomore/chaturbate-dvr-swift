import Foundation

struct ToolsAuditOptions: Codable {
    let logDirectory: String
    let days: Int
    let allSessions: Bool
}

struct OCRAuditResult: Codable {
    struct ChannelRow: Codable, Identifiable {
        var id: String { name }
        var name: String
        var started = 0
        var queued = 0
        var completed = 0
        var averageMs = 0
        var p95Ms = 0
        var maxMs = 0
        var matches = 0
        var skips = 0
        var timeouts = 0
        var failures = 0
        var circuit = 0
        var templatesSaved = 0
        var templatesMatched = 0
        var averageConfidence = 0.0
        var p95Confidence = 0.0
        var noText = 0
        var lowConfidence = 0
        var mediumConfidence = 0
        var highConfidence = 0
        var accurateFallbacks = 0
    }

    struct TimeoutRow: Codable, Identifiable {
        var id: String { request }
        var timestamp: String
        var channel: String
        var source: String
        var executionMs: Int?
        var handlerDelayMs: Int?
        var cpuPercent: String?
        var residentBytes: String?
        var automaticSlots: String?
        var manualSlots: String?
        var request: String
    }

    var days = 1
    var scope = ""
    var notice: String?
    var channels: [ChannelRow] = []
    var attempts = 0
    var skips = 0
    var skipPercent = 0.0
    var timeouts = 0
    var failures = 0
    var preflightEvents = 0
    var configurations: [String] = []
    var configurationsTotal = 0
    var timeoutsWithCompletion = 0
    var longestExecutionMs: Int?
    var longestHandlerDelayMs: Int?
    var longestContentionMs: Int?
    var timeoutDetails: [TimeoutRow] = []
    var timeoutDetailsTotal = 0
    var text = ""
}

enum OCRLogAudit {
    private struct Event {
        let timestamp: String
        let occurredAt: Date
        let channel: String
        let session: String?
        let message: String
    }

    private struct Row {
        var started = 0
        var queued = 0
        var completed = 0
        var skipped = 0
        var timeouts = 0
        var failures = 0
        var matched = 0
        var circuit = 0
        var saved = 0
        var templateMatches = 0
        var confidence: [Double] = []
        var noText = 0
        var lowConfidence = 0
        var mediumConfidence = 0
        var highConfidence = 0
        var accurateFallbacks = 0
        var elapsed: [Int] = []
    }

    static func generate(options: ToolsAuditOptions, now: Date = Date()) throws -> String {
        try analyze(options: options, now: now).text
    }

    private static func notice(_ message: String, options: ToolsAuditOptions) -> OCRAuditResult {
        OCRAuditResult(days: options.days, scope: options.allSessions ? "all sessions" : "newest session",
                       notice: message, text: message)
    }

    static func analyze(options: ToolsAuditOptions, now: Date = Date()) throws -> OCRAuditResult {
        guard (1...31).contains(options.days) else { throw ToolProcessError.invalidRequest }
        let directory = URL(fileURLWithPath: options.logDirectory, isDirectory: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -options.days, to: now) else {
            throw ToolProcessError.failed("Cannot determine the OCR audit period")
        }
        let cutoffDate = Calendar.current.startOfDay(for: cutoff)
        let logPrefix = "chaturbate-dvr-ocr-"
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return notice("No OCR logs found for the selected period.", options: options)
        }
        let logFiles = (try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ))
        .filter { file in
            guard file.pathExtension == "log", file.lastPathComponent.hasPrefix(logPrefix) else { return false }
            let date = String(file.deletingPathExtension().lastPathComponent.dropFirst(logPrefix.count))
            return formatter.date(from: date).map { Calendar.current.startOfDay(for: $0) >= cutoffDate } ?? false
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var events: [Event] = []
        var files = 0
        var totalBytes: Int64 = 0
        for file in logFiles {
            let dateString = String(file.deletingPathExtension().lastPathComponent.dropFirst(logPrefix.count))
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard let size = attributes[.size] as? NSNumber else {
                throw ToolProcessError.failed("Cannot determine OCR log size")
            }
            totalBytes += size.int64Value
            guard totalBytes <= 32 * 1024 * 1024 else {
                throw ToolProcessError.failed("Selected OCR logs exceed the 32 MB audit limit; select fewer days")
            }
            files += 1
            let contents = try String(contentsOf: file, encoding: .utf8)
            for line in contents.split(separator: "\n") {
                if let event = parse(String(line), date: dateString), event.occurredAt >= cutoff {
                    events.append(event)
                }
            }
        }
        guard files > 0 else { return notice("No OCR logs found for the selected period.", options: options) }
        guard !events.isEmpty else { return notice("No OCR diagnostic events found for the selected period.", options: options) }
        let newestSession = events.filter { $0.session != nil }.max { $0.occurredAt < $1.occurredAt }?.session
        let selected = options.allSessions || newestSession == nil ? events : events.filter { $0.session == newestSession }
        var rows: [String: Row] = [:]
        var finished: [String: Int] = [:]
        var timeouts: [String: Event] = [:]
        var preflight = 0
        var handlerDelays: [Int] = []
        var contention: [Int] = []
        var configurations: Set<String> = []
        for event in selected {
            let message = event.message
            var row = rows[event.channel, default: Row()]
            if (message.hasPrefix("started ") || message.hasPrefix("preflight-ocr started ")),
               let build = field("build", in: message) {
                let keys = ["timeout_ms", "interval_s", "required_matches", "circuit_failures", "circuit_cooldown_s"]
                let settings = keys.compactMap { key in field(key, in: message).map { "\(key)=\($0)" } }
                configurations.insert("build=\(build) \(settings.joined(separator: " "))")
            }
            if message.hasPrefix("queued ") {
                row.queued += 1
            } else if message.hasPrefix("started ") {
                row.started += 1
                if let value = field("contention_ms", in: message).flatMap(Int.init), value > 0 { contention.append(value) }
            } else if message.hasPrefix("completed ") {
                row.completed += 1
                if let elapsed = field("elapsed_ms", in: message).flatMap(Int.init) { row.elapsed.append(elapsed) }
                if field("matched", in: message) == "true" { row.matched += 1 }
                if field("accurate_fallback", in: message) == "true" { row.accurateFallbacks += 1 }
                let observations = field("observations", in: message).flatMap(Int.init)
                let loggedConfidence = field("max_confidence", in: message).flatMap(Double.init)
                if observations == 0, (loggedConfidence ?? 0) == 0 {
                    row.noText += 1
                } else if let confidence = loggedConfidence {
                    row.confidence.append(confidence)
                    if confidence < 0.45 {
                        row.lowConfidence += 1
                    } else if confidence < 0.80 {
                        row.mediumConfidence += 1
                    } else {
                        row.highConfidence += 1
                    }
                }
            } else if message.hasPrefix("skipped ") {
                row.skipped += 1
            } else if message.hasPrefix("timeout ") {
                row.timeouts += 1
            } else if message.hasPrefix("failed ") {
                row.failures += 1
            } else if message.hasPrefix("circuit-open ") {
                row.circuit += 1
            } else if message.hasPrefix("template-saved ") {
                row.saved += 1
            } else if message.hasPrefix("template-match ") {
                row.templateMatches += 1
            } else if message.hasPrefix("preflight-ocr ") {
                preflight += 1
            } else if message.hasPrefix("vision-finished "),
                      let id = field("request", in: message), let ms = field("execution_ms", in: message).flatMap(Int.init) {
                finished[id] = ms
            } else if message.hasPrefix("timeout-context "), let id = field("request", in: message) {
                timeouts[id] = event
                if let delay = field("handler_delay_ms", in: message).flatMap(Int.init) { handlerDelays.append(delay) }
            }
            rows[event.channel] = row
        }
        let scope = options.allSessions || newestSession == nil ? "all sessions" : "session \(newestSession!)"
        var result = OCRAuditResult(days: options.days, scope: scope)
        for name in rows.keys.sorted() {
            guard let row = rows[name] else { continue }
            let elapsed = row.elapsed.sorted()
            let confidence = row.confidence.sorted()
            result.channels.append(OCRAuditResult.ChannelRow(
                name: name, started: row.started, queued: row.queued, completed: row.completed,
                averageMs: elapsed.isEmpty ? 0 : elapsed.reduce(0, +) / elapsed.count,
                p95Ms: elapsed.isEmpty ? 0 : elapsed[max(0, Int(Double(elapsed.count) * 0.95) - 1)],
                maxMs: elapsed.last ?? 0, matches: row.matched, skips: row.skipped,
                timeouts: row.timeouts, failures: row.failures, circuit: row.circuit,
                templatesSaved: row.saved, templatesMatched: row.templateMatches,
                averageConfidence: confidence.isEmpty ? 0 : confidence.reduce(0, +) / Double(confidence.count),
                p95Confidence: confidence.isEmpty ? 0 : confidence[max(0, Int(Double(confidence.count) * 0.95) - 1)],
                noText: row.noText, lowConfidence: row.lowConfidence,
                mediumConfidence: row.mediumConfidence, highConfidence: row.highConfidence,
                accurateFallbacks: row.accurateFallbacks))
        }
        let starts = rows.values.reduce(0) { $0 + max($1.queued, $1.started) }
        result.skips = rows.values.reduce(0) { $0 + $1.skipped }
        result.attempts = starts + result.skips
        result.skipPercent = result.attempts == 0 ? 0 : 100 * Double(result.skips) / Double(result.attempts)
        result.timeouts = rows.values.reduce(0) { $0 + $1.timeouts }
        result.failures = rows.values.reduce(0) { $0 + $1.failures }
        result.preflightEvents = preflight
        result.configurationsTotal = configurations.count
        result.configurations = Array(configurations.sorted().prefix(20))
        let late = timeouts.compactMap { id, _ in finished[id] }
        result.timeoutsWithCompletion = late.count
        result.longestExecutionMs = late.max()
        result.longestHandlerDelayMs = handlerDelays.max()
        result.longestContentionMs = contention.max()
        result.timeoutDetailsTotal = timeouts.count
        for (id, event) in timeouts.sorted(by: { $0.value.timestamp > $1.value.timestamp }).prefix(30) {
            let message = event.message
            result.timeoutDetails.append(OCRAuditResult.TimeoutRow(
                timestamp: event.timestamp, channel: event.channel, source: field("source", in: message) ?? "?",
                executionMs: finished[id], handlerDelayMs: field("handler_delay_ms", in: message).flatMap(Int.init),
                cpuPercent: field("process_cpu_pct", in: message), residentBytes: field("resident_bytes", in: message),
                automaticSlots: field("automatic_slots", in: message), manualSlots: field("manual_slots", in: message),
                request: id))
        }
        result.text = render(result)
        return result
    }

    private static func render(_ result: OCRAuditResult) -> String {
        var lines = ["OCR audit: last \(result.days) day(s), \(result.scope)", "",
                     "Channel | Queued | Started | Completed | Avg / p95 / max | Matches | Quality none/low/med/high | Confidence avg/p95 | Accurate fallback | Skips | Timeouts | Failures | Circuit | Templates saved/matched"]
        for row in result.channels {
            lines.append(
                "\(row.name) | \(max(row.queued, row.started)) | \(row.started) | \(row.completed) | "
                    + "\(row.averageMs)/\(row.p95Ms)/\(row.maxMs) ms | \(row.matches) | "
                    + "\(row.noText)/\(row.lowConfidence)/\(row.mediumConfidence)/\(row.highConfidence) | "
                    + "\(String(format: "%.2f/%.2f", row.averageConfidence, row.p95Confidence)) | "
                    + "\(row.accurateFallbacks) | \(row.skips) | \(row.timeouts) | \(row.failures) | "
                    + "\(row.circuit) | \(row.templatesSaved)/\(row.templatesMatched)"
            )
        }
        lines += ["", "Live attempts: \(result.attempts); skips: \(result.skips) (\(String(format: "%.1f", result.skipPercent))%); timeouts: \(result.timeouts); failures: \(result.failures).",
                  "Timing averages and maxima include completed live requests only. Preflight diagnostic events: \(result.preflightEvents)."]
        if !result.configurations.isEmpty {
            lines.append("Observed build and settings:")
            lines.append(contentsOf: result.configurations)
            if result.configurationsTotal > result.configurations.count {
                lines.append("Showing \(result.configurations.count) of \(result.configurationsTotal) configurations.")
            }
        }
        if result.timeoutDetailsTotal > 0 {
            lines.append("Timed-out requests with observed Vision completion: \(result.timeoutsWithCompletion)/\(result.timeoutDetailsTotal); longest execution: \(result.longestExecutionMs ?? 0) ms. Missing completions may still be running or outside the selected period.")
        }
        if let max = result.longestHandlerDelayMs { lines.append("Longest timeout handler delay: \(max) ms.") }
        if let max = result.longestContentionMs { lines.append("Longest observed contention before a successful start: \(max) ms.") }
        if result.timeoutDetailsTotal > 0 {
            lines.append("")
            lines.append("Recent timeout details (CPU is average app-process utilization; 100% is one core):")
            for row in result.timeoutDetails {
                let execution = row.executionMs.map { "\($0)ms" } ?? "not observed"
                lines.append("\(row.timestamp) \(row.channel) source=\(row.source) execution=\(execution) handler_delay=\(row.handlerDelayMs.map(String.init) ?? "?")ms cpu=\(row.cpuPercent ?? "?")% resident_bytes=\(row.residentBytes ?? "?") automatic_slots=\(row.automaticSlots ?? "?") manual_slots=\(row.manualSlots ?? "?") request=\(row.request)")
            }
            if result.timeoutDetailsTotal > result.timeoutDetails.count {
                lines.append("Showing \(result.timeoutDetails.count) of \(result.timeoutDetailsTotal) timeouts.")
            }
        } else {
            lines.append("Detailed request timing and load are available for newly logged timeouts.")
        }
        return lines.joined(separator: "\n")
    }

    private static func field(_ key: String, in message: String) -> String? {
        message.split(separator: " ").first { $0.hasPrefix("\(key)=") }.map { String($0.dropFirst(key.count + 1)) }
    }

    private static func parse(_ line: String, date: String) -> Event? {
        guard line.count >= 12, let marker = line.range(of: " [OCR] ["),
              let end = line[marker.upperBound...].firstIndex(of: "]") else { return nil }
        let channel = String(line[marker.upperBound..<end])
        let time = String(line.prefix(12))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        guard let occurredAt = formatter.date(from: "\(date) \(time)") else { return nil }
        let timestamp = "\(date) \(time)"
        var message = String(line[line.index(after: end)...]).trimmingCharacters(in: .whitespaces)
        var session: String?
        if message.hasPrefix("version=") {
            let fields = message.split(separator: " ", maxSplits: 2)
            guard fields.count == 3, fields[1].hasPrefix("session=") else { return nil }
            session = String(fields[1].dropFirst("session=".count))
            message = String(fields[2])
        }
        return Event(timestamp: timestamp, occurredAt: occurredAt, channel: channel, session: session, message: message)
    }
}
