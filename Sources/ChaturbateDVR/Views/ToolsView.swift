import SwiftUI
import AppKit

struct ToolsView: View {
    @ObservedObject var manager: ChannelManager
    @ObservedObject var scanner: BreakScreenScanModel
    @ObservedObject var audit: OCRAuditModel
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
    @State private var selectedTool = "Break screens"
    @State private var auditDays = 1
    @State private var auditAllSessions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Tools").font(.title2.weight(.semibold))
            Picker("Tool", selection: $selectedTool) {
                Text("Break screens").tag("Break screens")
                Text("OCR audit").tag("OCR audit")
            }
            .pickerStyle(.segmented)
            .frame(width: 300)
            if selectedTool == "OCR audit" {
                auditView
            } else {
                breakScreenView
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var auditView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review OCR timing, contention and failures without modifying logs.")
                .foregroundStyle(.secondary)
            HStack {
                Stepper("Days: \(auditDays)", value: $auditDays, in: 1...31)
                    .frame(width: 135)
                    .disabled(audit.isRunning)
                Toggle("All sessions", isOn: $auditAllSessions)
                    .disabled(audit.isRunning)
                if audit.isRunning {
                    Button("Cancel") { audit.cancel() }
                    ProgressView().controlSize(.small)
                } else {
                    Button("Run OCR Audit") { audit.start(days: auditDays, allSessions: auditAllSessions) }
                }
                Spacer()
            }
            Text("Runs in the separate Tools worker. The default is the newest session in the selected period.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical]) {
                Text(audit.report).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var breakScreenView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Find possible break screens in recent recordings. Review each result before saving it.")
                .foregroundStyle(.secondary)
            HStack {
                Picker("Channel", selection: $channel) {
                    Text("All channels").tag("")
                    ForEach(channelNames.sorted(), id: \.self) { name in Text(name).tag(name) }
                }
                .frame(width: 220)
                Stepper("Recordings: \(limit)", value: $limit, in: 1...500, step: 10)
                    .frame(width: 180)
                Stepper("Tail: \(tail)s", value: $tail, in: 120...1800, step: 60)
                    .frame(width: 160)
                Stepper("Interval: \(interval)s", value: $interval, in: 5...60, step: 5)
                    .frame(width: 170)
                Toggle("Rescan", isOn: $force)
            }
            .disabled(scanner.isRunning)
            HStack {
                if scanner.isRunning {
                    Button("Cancel Scan") { scanner.cancel() }
                    ProgressView(value: scanner.progress).frame(width: 160)
                } else {
                    Button("Scan Recordings") {
                        savedIDs.removeAll()
                        scanner.start(manager: manager, channel: channel.isEmpty ? nil : channel,
                                      limit: limit, tail: tail, interval: interval, force: force)
                    }
                }
                Text(scanner.status).font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Spacer()
            }
            Text("Scans run read-only in a separate Tools process. Results are cached until the app exits. Saving replaces the channel's existing template; a moving break video may not match a single saved frame.")
                .font(.caption).foregroundStyle(.secondary)
            if scanner.candidates.isEmpty {
                ContentUnavailableView("No candidates to review", systemImage: "magnifyingglass")
            } else {
                List(scanner.candidates) { candidate in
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
                    }.padding(.vertical, 4)
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert("Template not saved", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        )) {
            Button("OK") { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
    }
}
