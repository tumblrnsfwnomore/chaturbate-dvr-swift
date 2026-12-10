import SwiftUI

struct MaintenanceTasksView: View {
    @ObservedObject private var center = MaintenanceTaskCenter.shared
    var onOpenRecording: ((String, String) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if center.entries.isEmpty {
                emptyState
            } else {
                List {
                    section("Active", entries: newestFirst(center.activeEntries))
                    section("Queued", entries: newestFirst(center.queuedEntries))
                    section("Needs attention", entries: newestFirst(center.warningEntries))
                    section("Failed", entries: newestFirst(center.failedEntries))
                    section("Cancelled", entries: newestFirst(center.cancelledEntries))
                    section("Completed", entries: newestFirst(center.finishedEntries.filter {
                        $0.state == .succeeded || $0.state == .skipped
                    }))
                }
                .listStyle(.inset)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Tasks")
                .font(.title2.weight(.semibold))
            Spacer()
            summaryBadge("Active", count: center.activeEntries.count, color: .blue)
            summaryBadge("Queued", count: center.queuedEntries.count, color: .secondary)
            summaryBadge("Failed", count: center.failedEntries.count, color: .red)
            summaryBadge("Cancelled", count: center.cancelledEntries.count, color: .secondary)
            Button("Clear Completed") {
                center.clearCompleted()
            }
            .disabled(!center.hasFinishedEntries)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("No maintenance tasks")
                .font(.headline)
            Text("Finalizing, repairing, and audio sync jobs appear here while they run.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func summaryBadge(_ title: String, count: Int, color: Color) -> some View {
        Text("\(title): \(count)")
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    @ViewBuilder
    private func section(_ title: String, entries: [MaintenanceTaskCenter.Entry]) -> some View {
        if !entries.isEmpty {
            Section(title) {
                ForEach(entries) { entry in
                    row(for: entry)
                }
            }
        }
    }

    @ViewBuilder
    private func row(for entry: MaintenanceTaskCenter.Entry) -> some View {
        let content = HStack(alignment: .top, spacing: 12) {
            Image(systemName: kindSymbol(for: entry.kind))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(stateColor(for: entry.state))
                .frame(width: 34, height: 34)
                .background(stateColor(for: entry.state).opacity(0.12), in: RoundedRectangle(cornerRadius: 9))

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(entry.fileName)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(stateLabel(for: entry))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .foregroundStyle(stateColor(for: entry.state))
                        .background(stateColor(for: entry.state).opacity(0.12), in: Capsule())
                    if center.canRetry(path: entry.id) {
                        Button("Retry") {
                            center.retry(path: entry.id)
                        }
                        .controlSize(.small)
                    }
                    if entry.state.isFinished {
                        Button("Clear") {
                            center.clear(path: entry.id)
                        }
                        .help("Clear this task")
                    }
                    if center.canCancel(path: entry.id) {
                        Button("Cancel", role: .destructive) {
                            center.cancel(path: entry.id)
                        }
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 10) {
                    Label(entry.kind.title, systemImage: kindSymbol(for: entry.kind))
                    Label(entry.channel, systemImage: "dot.radiowaves.left.and.right")
                    Label {
                        Text(entry.queuedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                    } icon: {
                        Image(systemName: "calendar.badge.clock")
                    }
                    if let duration = elapsedDuration(for: entry) {
                        Label(duration, systemImage: "stopwatch")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if !entry.state.isFinished {
                    progressView(for: entry)
                }

                HStack(spacing: 8) {
                    Text(entry.stage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if entry.attempt > 0 {
                        Text("Attempt \(entry.attempt)/\(entry.maxAttempts)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                if let lastError = entry.lastError, entry.state != .succeeded {
                    Text(lastError)
                        .font(.caption)
                        .foregroundStyle(entry.state == .failed ? .red : .orange)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }

                if let latestLogLine = entry.logLines.last, latestLogLine != entry.stage {
                    Text(latestLogLine)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        .padding(.vertical, 3)

        if entry.state == .succeeded || entry.state == .warning || entry.state == .skipped,
           let recordingPath = entry.recordingPath {
            Button {
                onOpenRecording?(recordingPath, entry.channel)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .help("Open \(entry.fileName)")
        } else {
            content
        }
    }

    private func newestFirst(_ entries: [MaintenanceTaskCenter.Entry]) -> [MaintenanceTaskCenter.Entry] {
        entries.sorted { $0.queuedAt > $1.queuedAt }
    }

    private func kindSymbol(for kind: MaintenanceTaskCenter.Kind) -> String {
        switch kind {
        case .finalize: return "checkmark.seal"
        case .repair: return "wrench.and.screwdriver"
        case .audioSync: return "waveform"
        case .trim: return "scissors"
        case .split: return "rectangle.split.2x1"
        case .combine: return "square.stack.3d.up"
        case .optimize: return "leaf.arrow.triangle.circlepath"
        case .breakScreenScan: return "magnifyingglass"
        }
    }

    private func elapsedDuration(for entry: MaintenanceTaskCenter.Entry) -> String? {
        guard let startedAt = entry.startedAt else { return nil }
        let end = entry.finishedAt ?? Date()
        let seconds = max(0, Int(end.timeIntervalSince(startedAt)))
        return formatDuration(seconds)
    }

    private func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 {
            return "\(seconds)s"
        }
        return "\(seconds / 60)m \(seconds % 60)s"
    }

    @ViewBuilder
    private func progressView(for entry: MaintenanceTaskCenter.Entry) -> some View {
        if entry.state.isFinished {
            EmptyView()
        } else if let progress = entry.progress {
            ProgressView(value: progress)
                .progressViewStyle(.linear)
        } else if entry.state == .running || entry.state == .retrying {
            ProgressView()
                .progressViewStyle(.linear)
        }
    }

    private func stateLabel(for entry: MaintenanceTaskCenter.Entry) -> String {
        switch entry.state {
        case .queued: return "Queued"
        case .running:
            if let progress = entry.progress {
                return "Running \(Int((progress * 100).rounded()))%"
            }
            return "Running"
        case .retrying: return "Retrying"
        case .succeeded: return "Done"
        case .warning: return "Needs review"
        case .skipped: return "Skipped"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    private func stateColor(for state: MaintenanceTaskCenter.State) -> Color {
        switch state {
        case .queued, .skipped: return .secondary
        case .running: return .blue
        case .retrying, .warning: return .orange
        case .succeeded: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }
}
