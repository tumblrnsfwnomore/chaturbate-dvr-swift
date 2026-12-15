import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ToolsView: View {
    enum Tool: String, CaseIterable, Identifiable {
        case breakScreens = "Break screens"
        case ocrAudit = "OCR audit"
        case errorReport = "Error report"
        case retention = "Retention analysis"
        var id: String { rawValue }
    }

    @ObservedObject var manager: ChannelManager
    @ObservedObject var scanner: BreakScreenScanModel
    @ObservedObject var audit: OCRAuditModel
    @ObservedObject var errorReport: ErrorReportModel
    @ObservedObject var retentionAnalysis: RetentionAnalysisModel
    let channelNames: [String]
    let onOpenRecording: (String, String) -> Void

    @State private var channel = ""
    @State private var limit = 50
    @State private var tail = 300
    @State private var interval = 15
    @State private var force = false
    @State private var savingID: UUID?
    @State private var savedIDs: Set<UUID> = []
    @State private var saveError: String?
    @State private var selectedTool = Tool.breakScreens
    @State private var auditDays = 1
    @State private var auditAllSessions = false
    @State private var showOutcomes = true
    @State private var errorReportDays = 1
    @State private var errorReportAllSessions = false
    @State private var showErrorCategories = true
    @State private var showErrorChannels = false
    @State private var showIncidents = true
    @State private var showRecentErrors = true
    @State private var showErrorTimeline = false
    @State private var retentionAgeEnabled = true
    @State private var retentionAgeDays = 90
    @State private var retentionStorageEnabled = false
    @State private var retentionStorageGB = 100
    @State private var retentionDurationEnabled = false
    @State private var retentionDurationHours = 100
    @State private var showRetentionChannels = true
    @State private var showRetentionCandidates = true
    @State private var showingRetentionApplyConfirmation = false
    @State private var retentionApplyStatus: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Tools").font(.title2.weight(.semibold))
                Spacer()
                Picker("Tool", selection: $selectedTool) {
                    ForEach(Tool.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            switch selectedTool {
            case .breakScreens: breakScreenView
            case .ocrAudit: auditView
            case .errorReport: errorReportView
            case .retention: retentionView
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert("Template not saved", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("OK") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
        .alert("Enable this retention policy?", isPresented: $showingRetentionApplyConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Enable and Sweep", role: .destructive) {
                applyRetentionPolicy()
            }
        } message: {
            Text("The policy will be saved and immediately evaluated. Matching recordings will be moved to the macOS Trash; favorites, active/finalizing recordings, missing files, and discarded items are excluded.")
        }
    }

    // MARK: Shared pieces

    private func banner(icon: String, tint: Color, title: String, detail: String? = nil,
                        progress: Double? = nil, copyText: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint).font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let progress {
                    ProgressView(value: progress)
                }
            }
            Spacer()
            if let copyText {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(copyText, forType: .string)
                }
            }
        }
        .padding(12)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }

    private func statCard(_ title: String, _ value: String, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title2.weight(.semibold)).foregroundStyle(tint)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(minWidth: 110, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: Retention analysis

    private var retentionView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Simulate retention using the recording ledger. Candidates are selected oldest first per channel; this tool never deletes or modifies recordings.")
                .foregroundStyle(.secondary)
            if let retentionApplyStatus {
                banner(icon: "checkmark.circle", tint: .green, title: retentionApplyStatus)
            }
            HStack(alignment: .top, spacing: 18) {
                retentionControl(
                    "Age",
                    enabled: $retentionAgeEnabled,
                    value: $retentionAgeDays,
                    range: 1...3650,
                    step: 30,
                    suffix: "days"
                )
                retentionControl(
                    "Storage per channel",
                    enabled: $retentionStorageEnabled,
                    value: $retentionStorageGB,
                    range: 1...5000,
                    step: 25,
                    suffix: "GB"
                )
                retentionControl(
                    "Recorded time per channel",
                    enabled: $retentionDurationEnabled,
                    value: $retentionDurationHours,
                    range: 1...5000,
                    step: 24,
                    suffix: "hours"
                )
                Spacer()
                if let result = retentionAnalysis.result, retentionAnalysis.phase == .finished {
                    Button("Copy Report") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.report, forType: .string)
                    }
                    Button("Apply Policy…") {
                        showingRetentionApplyConfirmation = true
                    }
                }
                if retentionAnalysis.isRunning {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { retentionAnalysis.cancel() }
                } else {
                    Button("Analyze") { startRetentionAnalysis() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!retentionAgeEnabled && !retentionStorageEnabled && !retentionDurationEnabled)
                }
            }
            switch retentionAnalysis.phase {
            case .idle:
                ContentUnavailableView(
                    "No retention analysis yet",
                    systemImage: "chart.bar.xaxis",
                    description: Text("Choose one or more limits to preview the resulting deletion set.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .running:
                banner(icon: "hourglass", tint: .blue, title: "Analyzing recording ledger…")
                Spacer()
            case .cancelled:
                banner(icon: "xmark.circle", tint: .orange, title: "Analysis cancelled")
                Spacer()
            case .failed(let message):
                banner(icon: "exclamationmark.triangle.fill", tint: .red,
                       title: "Analysis failed", detail: message, copyText: message)
                Spacer()
            case .finished:
                if let result = retentionAnalysis.result {
                    retentionResultView(result)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func retentionControl(
        _ title: String,
        enabled: Binding<Bool>,
        value: Binding<Int>,
        range: ClosedRange<Int>,
        step: Int,
        suffix: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(title, isOn: enabled)
                .disabled(retentionAnalysis.isRunning)
            Stepper(
                "\(value.wrappedValue) \(suffix)",
                value: value,
                in: range,
                step: step
            )
            .disabled(!enabled.wrappedValue || retentionAnalysis.isRunning)
        }
        .fixedSize()
    }

    private func startRetentionAnalysis() {
        Task { @MainActor in
            let appFolder = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            )[0].appendingPathComponent("ChaturbateDVR")
            let protectedChannels = await manager.retentionProtectedChannelNames()
            retentionAnalysis.start(options: RetentionAnalysisOptions(
                appFolder: appFolder.path,
                maximumAgeDays: retentionAgeEnabled ? retentionAgeDays : nil,
                maximumBytesPerChannel: retentionStorageEnabled
                    ? Int64(retentionStorageGB) * 1_000_000_000
                    : nil,
                maximumDurationSecondsPerChannel: retentionDurationEnabled
                    ? Double(retentionDurationHours) * 3600
                    : nil,
                protectedChannels: protectedChannels
            ))
        }
    }

    private func applyRetentionPolicy() {
        Task { @MainActor in
            guard let options = retentionAnalysis.lastOptions else { return }
            let result = await manager.updateRetentionPolicy(
                enabled: true,
                ageDays: options.maximumAgeDays,
                maximumBytes: options.maximumBytesPerChannel,
                maximumDurationSeconds: options.maximumDurationSecondsPerChannel,
                runImmediately: true
            )
            if let result {
                retentionApplyStatus =
                    "Moved \(result.movedPaths.count) recordings to Trash; \(result.failures.count) failed."
                startRetentionAnalysis()
            }
        }
    }

    @ViewBuilder
    private func retentionResultView(_ result: RetentionAnalysisResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("\(result.policyDescription) · Dry run · \(result.generatedAt)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    statCard("Recordings", "\(result.recordingCount)")
                    statCard(
                        "Would delete",
                        "\(result.candidateCount)",
                        tint: result.candidateCount > 0 ? .orange : .primary
                    )
                    statCard("Would free", formatBytes(result.deleteBytes), tint: .orange)
                    statCard(
                        "Time removed",
                        formatDuration(result.deleteDurationSeconds),
                        tint: .orange
                    )
                }
                Text("Policies are combined. Age removes expired recordings first, then the oldest remaining recordings are selected until every enabled per-channel cap is satisfied.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                DisclosureGroup("Per-channel impact", isExpanded: $showRetentionChannels) {
                    Table(result.channels) {
                        TableColumn("Channel", value: \.name)
                        TableColumn("Recordings") { Text("\($0.deleteCount) / \($0.recordingCount)") }
                        TableColumn("Would free") { Text(formatBytes($0.deleteBytes)) }
                        TableColumn("Retained") { Text(formatBytes($0.retainedBytes)) }
                        TableColumn("Time freed") { Text(formatDuration($0.deleteDurationSeconds)) }
                        TableColumn("Time retained") { Text(formatDuration($0.retainedDurationSeconds)) }
                    }
                    .frame(height: min(360, CGFloat(result.channels.count) * 24 + 36))
                }
                DisclosureGroup(
                    "Deletion candidates (\(result.candidates.count), oldest first)",
                    isExpanded: $showRetentionCandidates
                ) {
                    Table(result.candidates) {
                        TableColumn("Date", value: \.recordedAt).width(min: 165, ideal: 175)
                        TableColumn("Channel", value: \.channel).width(min: 90, ideal: 120)
                        TableColumn("File") { candidate in
                            Text(URL(fileURLWithPath: candidate.path).lastPathComponent)
                                .textSelection(.enabled)
                                .help(candidate.path)
                        }
                        TableColumn("Size") { Text(formatBytes($0.sizeBytes)) }
                        TableColumn("Duration") { Text(formatDuration($0.durationSeconds)) }
                        TableColumn("Reason") { Text($0.reasons.joined(separator: ", ")) }
                    }
                    .frame(height: min(420, CGFloat(result.candidates.count) * 24 + 36))
                }
                if result.candidateCount == 0 {
                    Label("No recordings match this simulated policy.", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 8)
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return formatter.string(from: seconds) ?? "0m"
    }

    // MARK: Error report

    private var errorReportView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Summarize recognized errors and related activity. Reports include channel names, but not raw URLs, tokens, cookies, or file paths.")
                .foregroundStyle(.secondary)
            HStack {
                Stepper("Last \(errorReportDays) day\(errorReportDays == 1 ? "" : "s")", value: $errorReportDays, in: 1...31)
                    .fixedSize()
                    .disabled(errorReport.isRunning)
                Toggle("All sessions", isOn: $errorReportAllSessions)
                    .help("Include every session in the period instead of only the newest one.")
                    .disabled(errorReport.isRunning)
                Spacer()
                if let result = errorReport.result, errorReport.phase == .finished {
                    Button("Copy Agent Handoff") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.agentHandoff, forType: .string)
                    }
                    Button("Save Handoff…") { saveAgentHandoff(result.agentHandoff) }
                    Button("Copy Plain Report") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.text, forType: .string)
                    }
                }
                if errorReport.isRunning {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { errorReport.cancel() }
                } else {
                    Button("Run Report") {
                        errorReport.start(days: errorReportDays, allSessions: errorReportAllSessions)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            switch errorReport.phase {
            case .idle:
                ContentUnavailableView("No report yet", systemImage: "doc.text.magnifyingglass",
                                       description: Text("Choose a period and run the report."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .running:
                banner(icon: "hourglass", tint: .blue, title: "Reading application logs…")
                Spacer()
            case .cancelled:
                banner(icon: "xmark.circle", tint: .orange, title: "Report cancelled")
                Spacer()
            case .failed(let message):
                banner(icon: "exclamationmark.triangle.fill", tint: .red, title: "Report failed",
                       detail: message)
                Spacer()
            case .finished:
                if let result = errorReport.result {
                    errorReportResultView(result)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func errorReportResultView(_ result: ErrorReportResult) -> some View {
        if let notice = result.notice {
            ContentUnavailableView("Nothing to report", systemImage: "doc.text.magnifyingglass",
                                   description: Text(notice))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("\(result.scope) · Generated \(result.generated)")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        statCard("Events", "\(result.eventCount)")
                        statCard("Warnings and errors", "\(result.errorCount)",
                                 tint: result.errorCount > 0 ? .orange : .primary)
                    }
                    ForEach(result.coverageNotes, id: \.self) { note in
                        banner(icon: "exclamationmark.triangle", tint: .orange, title: "Limited coverage", detail: note)
                    }
                    Text("Related HTTP, relay, and player events can describe the same incident.")
                        .font(.caption).foregroundStyle(.secondary)
                    if !result.incidents.isEmpty {
                        DisclosureGroup("Likely incidents", isExpanded: $showIncidents) {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(result.incidents.suffix(20)) { incident in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(incident.channel.map { "\($0) · " } ?? "" + incident.summary)
                                            .fontWeight(.medium)
                                        Text(incident.timestamp)
                                            .font(.caption).foregroundStyle(.secondary)
                                        ForEach(incident.evidence, id: \.self) { item in
                                            Label(item, systemImage: "chevron.right")
                                                .font(.caption)
                                        }
                                        Label(incident.outcome, systemImage: "arrow.uturn.right")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    if incident.id != result.incidents.suffix(20).last?.id {
                                        Divider()
                                    }
                                }
                            }
                            .padding(.top, 6)
                        }
                    }
                    if result.errorCount == 0 {
                        Label("No warnings or errors in this scope", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    } else {
                        DisclosureGroup("Warnings and errors by category", isExpanded: $showErrorCategories) {
                            errorCountTable(result.categories, name: "Category")
                        }
                        if !result.channels.isEmpty {
                            DisclosureGroup("Warnings and errors by channel (up to 50)", isExpanded: $showErrorChannels) {
                                errorCountTable(result.channels, name: "Channel")
                            }
                        }
                        DisclosureGroup("Recent warnings and errors (\(result.errors.count) of \(result.errorCount))",
                                        isExpanded: $showRecentErrors) {
                            errorEventTable(result.errors)
                        }
                    }
                    DisclosureGroup("Recent timeline (\(result.timeline.count) of \(result.eventCount))",
                                    isExpanded: $showErrorTimeline) {
                        if result.timeline.isEmpty {
                            Text("No recognized events in this scope.").foregroundStyle(.secondary)
                        } else {
                            errorEventTable(result.timeline)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            }
        }
    }

    private func errorCountTable(_ counts: [ErrorReportResult.Count], name: String) -> some View {
        Table(counts) {
            TableColumn(name, value: \.name)
            TableColumn("Count") { Text("\($0.count)") }.width(min: 60, ideal: 80, max: 100)
        }
        .frame(height: min(250, CGFloat(counts.count) * 24 + 36))
    }

    private func saveAgentHandoff(_ text: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "chaturbate-dvr-troubleshooting-handoff.md"
        if let markdownType = UTType(filenameExtension: "md") {
            panel.allowedContentTypes = [markdownType]
        }
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Could not save troubleshooting handoff"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    private func errorEventTable(_ events: [ErrorReportResult.Entry]) -> some View {
        Table(events) {
            TableColumn("Time", value: \.timestamp).width(min: 165, ideal: 175)
            TableColumn("Channel") { Text($0.channel ?? "—") }.width(min: 90, ideal: 120)
            TableColumn("Event") { event in
                HStack {
                    if event.isError {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    }
                    Text(event.description).textSelection(.enabled).help(event.description)
                }
            }
        }
        .frame(height: min(360, CGFloat(events.count) * 24 + 36))
    }

    // MARK: OCR audit

    private var auditView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review OCR timing, contention and failures. Logs are never modified.")
                .foregroundStyle(.secondary)
            HStack {
                Stepper("Last \(auditDays) day\(auditDays == 1 ? "" : "s")", value: $auditDays, in: 1...31)
                    .fixedSize()
                    .disabled(audit.isRunning)
                Toggle("All sessions", isOn: $auditAllSessions)
                    .help("Include every session in the period instead of only the newest one.")
                    .disabled(audit.isRunning)
                Spacer()
                if let text = audit.result?.text, audit.phase == .finished {
                    Button("Copy Report") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
                if audit.isRunning {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { audit.cancel() }
                } else {
                    Button("Run Audit") { audit.start(days: auditDays, allSessions: auditAllSessions) }
                        .buttonStyle(.borderedProminent)
                }
            }
            switch audit.phase {
            case .idle:
                ContentUnavailableView("No audit yet", systemImage: "waveform.path.ecg",
                                       description: Text("Choose a period and run the audit."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .running:
                banner(icon: "hourglass", tint: .blue, title: "Reading OCR logs…")
                Spacer()
            case .cancelled:
                banner(icon: "xmark.circle", tint: .orange, title: "Audit cancelled")
                Spacer()
            case .failed(let message):
                banner(icon: "exclamationmark.triangle.fill", tint: .red, title: "Audit failed",
                       detail: message, copyText: message)
                Spacer()
            case .finished:
                if let result = audit.result { auditResultView(result) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func auditResultView(_ result: OCRAuditResult) -> some View {
        if let notice = result.notice {
            ContentUnavailableView("Nothing to report", systemImage: "doc.text.magnifyingglass",
                                   description: Text(notice))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(result.scope).font(.callout).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        statCard("OCR attempts", "\(result.attempts)")
                        statCard("Skipped", String(format: "%.1f%%", result.skipPercent))
                        statCard("Timeouts", "\(result.timeouts)", tint: result.timeouts > 0 ? .orange : .primary)
                        statCard("Failures", "\(result.failures)", tint: result.failures > 0 ? .red : .primary)
                    }
                    section("Channels") {
                        Table(result.channels) {
                            TableColumn("Channel", value: \.name)
                            TableColumn("Started") { Text("\($0.started)") }
                            TableColumn("Avg/p95/max") {
                                Text("\($0.averageMs)/\($0.p95Ms)/\($0.maxMs) ms")
                            }
                            TableColumn("Matches") { Text("\($0.matches)") }
                            TableColumn("Quality") {
                                Text("\($0.noText)/\($0.lowConfidence)/\($0.mediumConfidence)/\($0.highConfidence)")
                                    .help("No text / low / medium / high confidence")
                            }
                            TableColumn("Confidence") {
                                Text(String(format: "%.0f%%", $0.averageConfidence * 100))
                            }
                            TableColumn("Skips") { Text("\($0.skips)") }
                            TableColumn("Timeouts") { Text("\($0.timeouts)") }
                            TableColumn("Failures") { Text("\($0.failures)") }
                        }
                        .frame(height: min(360, CGFloat(result.channels.count) * 24 + 36))
                    }
                    if !result.timeoutDetails.isEmpty {
                        section("Timeouts (\(result.timeoutDetails.count) of \(result.timeoutDetailsTotal))") {
                            Table(result.timeoutDetails) {
                                TableColumn("Time", value: \.timestamp)
                                TableColumn("Channel", value: \.channel)
                                TableColumn("Source", value: \.source)
                                TableColumn("Run ms") { Text($0.executionMs.map(String.init) ?? "–") }
                                TableColumn("Delay ms") { Text($0.handlerDelayMs.map(String.init) ?? "–") }
                            }
                            .frame(height: min(360, CGFloat(result.timeoutDetails.count) * 24 + 36))
                        }
                    }
                    if !result.configurations.isEmpty {
                        section("Configurations (\(result.configurationsTotal))") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(result.configurations, id: \.self) {
                                    Text($0).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    // MARK: Break screens

    private var breakScreenView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Find possible break screens in recent recordings. Review each result before saving it.")
                .foregroundStyle(.secondary)
            HStack {
                Picker("Channel", selection: $channel) {
                    Text("All channels").tag("")
                    ForEach(channelNames.sorted(), id: \.self) { name in Text(name).tag(name) }
                }
                .fixedSize()
                Stepper("Recordings: \(limit)", value: $limit, in: 1...500, step: 10)
                    .fixedSize()
                Stepper("Tail: \(tail)s", value: $tail, in: 120...1800, step: 60)
                    .fixedSize()
                Stepper("Interval: \(interval)s", value: $interval, in: 5...60, step: 5)
                    .fixedSize()
                Toggle("Rescan", isOn: $force)
                Spacer()
                if scanner.isRunning {
                    Button("Cancel") { scanner.cancel() }
                } else {
                    Button("Scan Recordings") {
                        savedIDs.removeAll()
                        scanner.start(manager: manager, channel: channel.isEmpty ? nil : channel,
                                      limit: limit, tail: tail, interval: interval, force: force)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .disabled(false)
            .controlSize(.regular)

            scanBanner

            if scanner.phase == .idle {
                ContentUnavailableView("No scan yet", systemImage: "magnifyingglass",
                                       description: Text("Scans are read-only and run in a separate Tools process. Saving replaces the channel's existing template."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    candidateList.frame(minWidth: 420)
                    outcomeList.frame(minWidth: 260, idealWidth: 320)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var scanBanner: some View {
        switch scanner.phase {
        case .idle:
            EmptyView()
        case .running:
            banner(icon: "magnifyingglass", tint: .blue,
                   title: "Scanning… \(Int(scanner.progress * 100))%",
                   detail: scanner.activity.isEmpty ? nil : scanner.activity,
                   progress: scanner.progress)
        case .finished:
            let failed = scanner.failedOutcomes.count
            banner(icon: failed > 0 && scanner.reviewedCount == 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                   tint: failed > 0 ? .orange : .green,
                   title: scanner.summary,
                   detail: scanner.candidates.isEmpty && failed == 0
                       ? "Nothing matched a break keyword or a long static ending. This is a valid result." : nil)
        case .cancelled:
            banner(icon: "xmark.circle", tint: .orange, title: "Scan cancelled", detail: scanner.summary)
        case .failed(let message):
            banner(icon: "exclamationmark.triangle.fill", tint: .red, title: "Scan failed",
                   detail: message, copyText: message)
        }
    }

    private var candidateList: some View {
        Group {
            if scanner.candidates.isEmpty {
                ContentUnavailableView(scanner.isRunning ? "Looking for candidates…" : "No candidates",
                                       systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(scanner.candidates) { candidate in
                    candidateRow(candidate)
                }
                .listStyle(.inset)
            }
        }
    }

    private func candidateRow(_ candidate: BreakScreenCandidate) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if let image = NSImage(data: candidate.imageData) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: 240, height: 135)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(candidate.channel).font(.headline)
                Text(candidate.reason).font(.subheadline)
                Text("\(URL(fileURLWithPath: candidate.path).lastPathComponent) · \(Int(candidate.seconds / 60)):\(String(format: "%02d", Int(candidate.seconds) % 60))")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if !candidate.text.isEmpty {
                    Text(candidate.text).font(.caption).lineLimit(4).textSelection(.enabled)
                }
                HStack {
                    Button(savedIDs.contains(candidate.id) ? "Saved" : "Save as Break") {
                        savingID = candidate.id
                        Task {
                            let saved = await manager.approveBreakScreenTemplate(username: candidate.channel, signature: candidate.signature)
                            if saved {
                                for result in scanner.candidates where result.channel == candidate.channel {
                                    savedIDs.remove(result.id)
                                }
                                savedIDs.insert(candidate.id)
                            } else {
                                saveError = "Could not save the template for \(candidate.channel). The channel may be missing or the configuration could not be written. A failed write may leave the template active until the app restarts."
                            }
                            savingID = nil
                        }
                    }
                    .disabled(savingID != nil || savedIDs.contains(candidate.id))
                    Button("Open Recording") { onOpenRecording(candidate.path, candidate.channel) }
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private var outcomeList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Recordings").font(.headline)
                Spacer()
                let failures = scanner.failedOutcomes
                if !failures.isEmpty {
                    Button("Copy Failures") {
                        let text = failures.map { outcome -> String in
                            if case .failed(let reason) = outcome.result { return "\(outcome.channel)/\(outcome.fileName): \(reason)" }
                            return outcome.fileName
                        }.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }
            }
            List(scanner.outcomes) { outcome in
                HStack(alignment: .top, spacing: 8) {
                    outcomeIcon(outcome.result)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(outcome.fileName).font(.callout).lineLimit(1).truncationMode(.middle)
                        Text(outcomeText(outcome)).font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    @ViewBuilder
    private func outcomeIcon(_ result: BreakScreenScanModel.Outcome.Result) -> some View {
        switch result {
        case .pending: Image(systemName: "circle.dotted").foregroundStyle(.secondary)
        case .clean: Image(systemName: "checkmark.circle").foregroundStyle(.green)
        case .candidates: Image(systemName: "photo.badge.checkmark").foregroundStyle(.blue)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private func outcomeText(_ outcome: BreakScreenScanModel.Outcome) -> String {
        let suffix = outcome.cached ? " (cached)" : ""
        switch outcome.result {
        case .pending: return "\(outcome.channel) · waiting"
        case .clean: return "\(outcome.channel) · no break screen found\(suffix)"
        case .candidates(let count): return "\(outcome.channel) · \(count) candidate\(count == 1 ? "" : "s")\(suffix)"
        case .failed(let reason): return "\(outcome.channel) · \(reason)"
        }
    }
}
