import Foundation

struct ToolsAuditOptions: Codable {
    let logDirectory: String
    let days: Int
    let allSessions: Bool
}

enum OCRLogAudit {
    private struct Event {
        let timestamp: String
        let channel: String
        let session: String?
        let message: String
    }

    private struct Row {
        var started = 0
        var completed = 0
        var skipped = 0
        var timeouts = 0
        var failures = 0
        var matched = 0
        var circuit = 0
        var saved = 0
        var templateMatches = 0
        var elapsed: [Int] = []
    }

    static func generate(options: ToolsAuditOptions, now: Date = Date()) throws -> String {
        guard (1...31).contains(options.days) else { throw ToolProcessError.invalidRequest }
        let directory = URL(fileURLWithPath: options.logDirectory, isDirectory: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        var events: [Event] = []
        var files = 0
        var totalBytes: Int64 = 0
        for day in 0..<options.days {
            guard let date = Calendar.current.date(byAdding: .day, value: -day, to: now) else { continue }
            let dateString = formatter.string(from: date)
            let file = directory.appendingPathComponent("chaturbate-dvr-ocr-\(dateString).log")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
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
                if let event = parse(String(line), date: dateString) { events.append(event) }
            }
        }
        guard files > 0 else { return "No OCR logs found for the selected period." }
        let newestSession = events.filter { $0.session != nil }.max { $0.timestamp < $1.timestamp }?.session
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
            if message.hasPrefix("started ") {
                row.started += 1
                if let value = field("contention_ms", in: message).flatMap(Int.init), value > 0 { contention.append(value) }
            } else if message.hasPrefix("completed ") {
                row.completed += 1
                if let elapsed = field("elapsed_ms", in: message).flatMap(Int.init) { row.elapsed.append(elapsed) }
                if field("matched", in: message) == "true" { row.matched += 1 }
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
        var lines = ["OCR audit: last \(options.days) day(s), \(scope)", "",
                     "Channel | Started | Completed | Avg / p95 / max | Matches | Skips | Timeouts | Failures | Circuit | Templates saved/matched"]
        for name in rows.keys.sorted() {
            guard let row = rows[name] else { continue }
            let elapsed = row.elapsed.sorted()
            let average = elapsed.isEmpty ? 0 : elapsed.reduce(0, +) / elapsed.count
            let p95 = elapsed.isEmpty ? 0 : elapsed[max(0, Int(Double(elapsed.count) * 0.95) - 1)]
            lines.append("\(name) | \(row.started) | \(row.completed) | \(average)/\(p95)/\(elapsed.last ?? 0) ms | \(row.matched) | \(row.skipped) | \(row.timeouts) | \(row.failures) | \(row.circuit) | \(row.saved)/\(row.templateMatches)")
        }
        let starts = rows.values.reduce(0) { $0 + $1.started }
        let skips = rows.values.reduce(0) { $0 + $1.skipped }
        let attempts = starts + skips
        let percent = attempts == 0 ? 0 : 100 * Double(skips) / Double(attempts)
        lines += ["", "Live attempts: \(attempts); skips: \(skips) (\(String(format: "%.1f", percent))%); timeouts: \(rows.values.reduce(0) { $0 + $1.timeouts }); failures: \(rows.values.reduce(0) { $0 + $1.failures }).",
                  "Timing averages and maxima include completed live requests only. Preflight diagnostic events: \(preflight)."]
        if !configurations.isEmpty {
            lines.append("Observed build and settings:")
            lines.append(contentsOf: configurations.sorted().prefix(20))
            if configurations.count > 20 { lines.append("Showing 20 of \(configurations.count) configurations.") }
        }
        let late = timeouts.compactMap { id, _ in finished[id] }
        if !timeouts.isEmpty {
            lines.append("Timed-out requests with observed Vision completion: \(late.count)/\(timeouts.count); longest execution: \(late.max() ?? 0) ms. Missing completions may still be running or outside the selected period.")
        }
        if let max = handlerDelays.max() { lines.append("Longest timeout handler delay: \(max) ms.") }
        if let max = contention.max() { lines.append("Longest observed contention before a successful start: \(max) ms.") }
        if !timeouts.isEmpty {
            lines.append("")
            lines.append("Recent timeout details (CPU is average app-process utilization; 100% is one core):")
            for (id, event) in timeouts.sorted(by: { $0.value.timestamp > $1.value.timestamp }).prefix(30) {
                let message = event.message
                let execution = finished[id].map { "\($0)ms" } ?? "not observed"
                lines.append("\(event.timestamp) \(event.channel) source=\(field("source", in: message) ?? "?") execution=\(execution) handler_delay=\(field("handler_delay_ms", in: message) ?? "?")ms cpu=\(field("process_cpu_pct", in: message) ?? "?")% resident_bytes=\(field("resident_bytes", in: message) ?? "?") automatic_slots=\(field("automatic_slots", in: message) ?? "?") manual_slots=\(field("manual_slots", in: message) ?? "?") request=\(id)")
            }
            if timeouts.count > 30 { lines.append("Showing 30 of \(timeouts.count) timeouts.") }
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
        let timestamp = "\(date) \(line.prefix(12))"
        var message = String(line[line.index(after: end)...]).trimmingCharacters(in: .whitespaces)
        var session: String?
        if message.hasPrefix("version=") {
            let fields = message.split(separator: " ", maxSplits: 2)
            guard fields.count == 3, fields[1].hasPrefix("session=") else { return nil }
            session = String(fields[1].dropFirst("session=".count))
            message = String(fields[2])
        }
        return Event(timestamp: timestamp, channel: channel, session: session, message: message)
    }
}
