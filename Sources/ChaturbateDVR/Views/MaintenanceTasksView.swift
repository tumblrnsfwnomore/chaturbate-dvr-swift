import SwiftUI

struct MaintenanceTasksView: View {
    @ObservedObject private var center = MaintenanceTaskCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if center.entries.isEmpty {
                emptyState
            } else {
                List {
                    section("Active", entries: center.activeEntries)
                    section("Queued", entries: center.queuedEntries)
                    section("Failed", entries: center.failedEntries)
                    section("Completed", entries: center.finishedEntries.filter { $0.state != .failed })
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

    private func row(for entry: MaintenanceTaskCenter.Entry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.fileName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(entry.kind.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(entry.channel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(stateLabel(for: entry))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(stateColor(for: entry.state))
                if center.canRetry(path: entry.id) {
                    Button("Retry") {
                        center.retry(path: entry.id)
                    }
                    .controlSize(.small)
                }
            }

            progressView(for: entry)

            HStack(spacing: 8) {
                Text(entry.stage.isEmpty ? " " : entry.stage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if entry.attempt > 0 {
                    Text("Attempt \(entry.attempt)/\(entry.maxAttempts)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if let lastError = entry.lastError, entry.state != .succeeded {
                Text(lastError)
                    .font(.caption)
                    .foregroundStyle(entry.state == .failed ? .red : .orange)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 4)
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
        case .skipped: return "Skipped"
        case .failed: return "Failed"
        }
    }

    private func stateColor(for state: MaintenanceTaskCenter.State) -> Color {
        switch state {
        case .queued, .skipped: return .secondary
        case .running: return .blue
        case .retrying: return .orange
        case .succeeded: return .green
        case .failed: return .red
        }
    }
}
