import SwiftUI
import AppKit
import AVKit
import AVFoundation
import ImageIO

private enum DetailTab: String, CaseIterable {
    case allChannels
    case channel
    case recordings
    case recording
    case tasks
    case tools

    var title: String {
        switch self {
        case .allChannels: "All Channels"
        case .channel: "Channel"
        case .recordings: "Recordings"
        case .recording: "Recording"
        case .tasks: "Tasks"
        case .tools: "Tools"
        }
    }

}

enum ChannelStatusFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case online = "Online"
    case privateRoom = "Private"
    case away = "Away"
    case hidden = "Hidden"
    case recording = "Recording"
    case paused = "Paused"
    case autoRecordEnabled = "Auto Record"
    case limitReached = "Limit Reached"
    case offline = "Offline"
    case invalid = "Invalid"

    var id: String { rawValue }
}

enum ChannelSortOption: String, CaseIterable, Identifiable {
    case `default` = "Default"
    case nameAscending = "Name (A–Z)"
    case nameDescending = "Name (Z–A)"
    case onlineSince = "Online Since"
    case lastOnline = "Last Online"
    case lastRecorded = "Last Recorded"
    case mostFollowers = "Most Followers"

    var id: String { rawValue }
}

private func formatFollowerCount(_ count: Int) -> String {
    count.formatted(.number.notation(.compactName))
}

private struct ChannelTagFilterMenu: View {
    let availableTags: [String]
    @Binding var selectedTags: Set<String>

    var body: some View {
        Menu {
            if !selectedTags.isEmpty {
                Button("Clear Tag Filters") {
                    selectedTags.removeAll()
                }
                Divider()
            }

            ForEach(availableTags, id: \.self) { tag in
                Button {
                    if selectedTags.contains(tag) {
                        selectedTags.remove(tag)
                    } else {
                        selectedTags.insert(tag)
                    }
                } label: {
                    if selectedTags.contains(tag) {
                        Label(tag, systemImage: "checkmark")
                    } else {
                        Text(tag)
                    }
                }
            }
        } label: {
            Label(selectedTags.isEmpty ? "Tags" : "Tags (\(selectedTags.count))", systemImage: "tag")
        }
        .disabled(availableTags.isEmpty)
        .help("Show channels matching any selected tag")
    }
}

enum ChannelListOrdering {
    static func filteredAndSorted(
        _ channelInfos: [ChannelInfo],
        searchText: String,
        statusFilter: ChannelStatusFilter,
        genderFilter: String?,
        tagFilters: Set<String>,
        sortOption: ChannelSortOption,
        lastRecordedAtByUsername: [String: Int64],
        favoritesOnly: Bool = false
    ) -> [ChannelInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = channelInfos.filter { info in
            let matchesSearchText = matchesSearch(info, query: query)
            let matchesStatus = matchesStatusFilter(info, filter: statusFilter)
            let matchesGender = matchesGenderFilter(info, filter: genderFilter)
            let matchesTags = matchesTagFilter(info, filters: tagFilters)
            let matchesFavorite = !favoritesOnly || info.isFavorite
            return matchesSearchText && matchesStatus && matchesGender && matchesTags && matchesFavorite
        }

        switch sortOption {
        case .default:
            return filtered
        case .nameAscending:
            return filtered.sorted(by: nameAscending)
        case .nameDescending:
            return filtered.sorted { nameAscending($1, $0) }
        case .onlineSince:
            return filtered.sorted {
                newestFirst($0.onlineSinceAtUnix, $1.onlineSinceAtUnix, lhs: $0, rhs: $1)
            }
        case .lastOnline:
            return filtered.sorted {
                newestFirst($0.lastOnlineAtUnix, $1.lastOnlineAtUnix, lhs: $0, rhs: $1)
            }
        case .lastRecorded:
            return filtered.sorted {
                newestFirst(
                    lastRecordedAtByUsername[$0.username],
                    lastRecordedAtByUsername[$1.username],
                    lhs: $0,
                    rhs: $1
                )
            }
        case .mostFollowers:
            return filtered.sorted {
                highestFirst($0.bioMetadata?.followers, $1.bioMetadata?.followers, lhs: $0, rhs: $1)
            }
        }
    }

    static func matchesStatusFilter(_ info: ChannelInfo, filter: ChannelStatusFilter) -> Bool {
        switch filter {
        case .all:
            return true
        case .online:
            return info.isOnline && !info.isInvalid
        case .privateRoom:
            return info.isPrivate && !info.isInvalid
        case .away:
            return info.isAway && !info.isInvalid
        case .hidden:
            return info.isHidden && !info.isInvalid
        case .recording:
            return info.isActivelyRecording && !info.isInvalid
        case .paused:
            return info.isOnline && !info.isAutoRecordEnabled && !info.isPausedBySessionLimit && !info.isInvalid
        case .autoRecordEnabled:
            return info.isAutoRecordEnabled && !info.isInvalid
        case .limitReached:
            return info.isPausedBySessionLimit && !info.isInvalid
        case .offline:
            return !info.isOnline && !info.isPrivate && !info.isAway && !info.isHidden && !info.isPausedBySessionLimit && !info.isInvalid
        case .invalid:
            return info.isInvalid
        }
    }

    private static func matchesGenderFilter(_ info: ChannelInfo, filter: String?) -> Bool {
        guard let filter, !filter.isEmpty else { return true }
        guard let gender = info.bioMetadata?.gender else { return false }
        return gender.localizedCaseInsensitiveContains(filter)
    }

    static func matchesTagFilter(_ info: ChannelInfo, filters: Set<String>) -> Bool {
        guard !filters.isEmpty else { return true }
        let channelTags = Set((info.bioMetadata?.tags ?? []).map { $0.lowercased() })
        return filters.allSatisfy { channelTags.contains($0.lowercased()) }
    }

    private static func matchesSearch(_ info: ChannelInfo, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let normalizedQuery = query.hasPrefix("#") ? String(query.dropFirst()) : query
        return info.username.localizedCaseInsensitiveContains(query)
            || (!normalizedQuery.isEmpty
                && (info.bioMetadata?.tags ?? []).contains { $0.localizedCaseInsensitiveContains(normalizedQuery) })
    }

    private static func nameAscending(_ lhs: ChannelInfo, _ rhs: ChannelInfo) -> Bool {
        let comparison = lhs.username.localizedStandardCompare(rhs.username)
        return comparison == .orderedSame ? lhs.username < rhs.username : comparison == .orderedAscending
    }

    private static func newestFirst(
        _ lhsTimestamp: Int64?,
        _ rhsTimestamp: Int64?,
        lhs: ChannelInfo,
        rhs: ChannelInfo
    ) -> Bool {
        switch (lhsTimestamp, rhsTimestamp) {
        case let (lhsTimestamp?, rhsTimestamp?) where lhsTimestamp != rhsTimestamp:
            return lhsTimestamp > rhsTimestamp
        case (nil, nil):
            return nameAscending(lhs, rhs)
        case (nil, _):
            return false
        case (_, nil):
            return true
        default:
            return nameAscending(lhs, rhs)
        }
    }

    private static func highestFirst(
        _ lhsValue: Int?,
        _ rhsValue: Int?,
        lhs: ChannelInfo,
        rhs: ChannelInfo
    ) -> Bool {
        switch (lhsValue, rhsValue) {
        case let (lhsValue?, rhsValue?) where lhsValue != rhsValue:
            return lhsValue > rhsValue
        case (nil, nil):
            return nameAscending(lhs, rhs)
        case (nil, _):
            return false
        case (_, nil):
            return true
        default:
            return nameAscending(lhs, rhs)
        }
    }
}

private func formatNoPersonDuration(_ seconds: Int) -> String {
    let clamped = max(0, seconds)
    let hours = clamped / 3600
    let minutes = (clamped % 3600) / 60
    let remainingSeconds = clamped % 60

    if hours > 0 {
        return String(format: "%dh %02dm", hours, minutes)
    }
    return String(format: "%d:%02d", minutes, remainingSeconds)
}

private enum RecordingDurationAuditStatus {
    case insufficientData
    case ok
    case mismatch
}

private func recordingDurationAuditStatus(ledgerDurationSeconds: Double, startedAt: Date?, endedAt: Date?, recordingStatus: String? = nil) -> RecordingDurationAuditStatus {
    if let recordingStatus,
       recordingStatus.lowercased().contains("backfill") {
        return .ok
    }

    guard ledgerDurationSeconds > 0,
          let startedAt,
          let endedAt else {
        return .insufficientData
    }

    let periodSeconds = endedAt.timeIntervalSince(startedAt)
    guard periodSeconds > 0 else {
        return .insufficientData
    }

    // Recording period can include stalled/retry windows; only flag if ledger
    // duration exceeds wall-clock period beyond tolerance.
    let toleranceSeconds = 5.0
    return ledgerDurationSeconds > (periodSeconds + toleranceSeconds) ? .mismatch : .ok
}

private struct TrimPlayerHeightLimit: ViewModifier {
    let maxVideoHeight: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let maxVideoHeight {
            content.frame(maxHeight: maxVideoHeight, alignment: .top)
        } else {
            content
        }
    }
}

struct ContentView: View {
    @ObservedObject var manager: ChannelManager
    @ObservedObject private var maintenanceTaskCenter = MaintenanceTaskCenter.shared
    @StateObject private var breakScreenScanner = BreakScreenScanModel()
    @StateObject private var ocrAudit = OCRAuditModel()
    @StateObject private var errorReport = ErrorReportModel()
    @StateObject private var retentionAnalysis = RetentionAnalysisModel()
    @State private var showingAddChannel = false
    @State private var showingImportChannels = false
    @State private var showingSettings = false
    @State private var showingEditChannel = false
    @State private var selectedChannel: String?
    @State private var selectedDetailTab: DetailTab = .allChannels
    @State private var lastNonRecordingDetailTab: DetailTab = .allChannels
    @State private var selectedRecordingPath: String?
    @State private var recordingNavigationPaths: [String] = []
    @State private var recordingsRefreshGeneration: Int = 0
    @State private var errorMessage: String?
    @State private var showingError = false
    @State private var channelInfos: [ChannelInfo] = []
    @State private var channelInfoTimer: Timer?
    @State private var isRefreshingChannelInfos = false
    @State private var searchText: String = ""
    @State private var statusFilter: ChannelStatusFilter = .all
    @State private var genderFilter: String? = nil
    @State private var selectedTagFilters: Set<String> = []
    @State private var channelsFavoritesOnly = false
    @State private var channelSortOption: ChannelSortOption = .default
    @State private var lastRecordedAtByUsername: [String: Int64] = [:]
    @State private var lastRecordedSortDataRefreshAt = Date.distantPast
    @State private var recordingsSearchText: String = ""
    @State private var recordingsSelectedChannelFilter: String = "All Channels"
    @State private var recordingsIsDateFilterEnabled: Bool = false
    @State private var recordingsSelectedDateFilter: Date = Date()
    @State private var recordingsRepairFilter: RecordingRepairFilter = .all
    @State private var recordingsSortOption: RecordingSortOption = .newest
    @State private var recordingsFavoritesOnly = false
    @State private var recordingsCurrentPage: Int = 0
    @State private var recordingsLibraryCount: Int = 0
    @State private var recordingsIsGroupedByChannel: Bool = UserDefaults.standard.bool(forKey: "recordings.isGroupedByChannel")
    @State private var recordingsSelectedChannelGroup: String?

    private func persistRecordingGroupingPreference() {
        UserDefaults.standard.set(
            recordingsIsGroupedByChannel,
            forKey: "recordings.isGroupedByChannel"
        )
    }
    
    var body: some View {
        NavigationSplitView {
            ActivitySidebarView(
                manager: manager,
                channelInfos: channelInfos,
                onSelectChannel: { username in
                    selectedChannel = username
                    selectedRecordingPath = nil
                    recordingNavigationPaths = []
                    selectedDetailTab = .channel
                }
            )
        } detail: {
            VStack(spacing: 0) {
                if manager.appConfig.offlineMode {
                    HStack(spacing: 8) {
                        Image(systemName: "wifi.slash")
                            .foregroundColor(.orange)
                        Text(manager.networkNotice
                             ?? "Offline Mode is enabled. All network activity is stopped; local recordings and tools remain available.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.08))
                }
                if !manager.appConfig.recordingEnabled {
                    HStack(spacing: 8) {
                        Image(systemName: "record.circle")
                            .foregroundColor(.orange)
                        Text("Recording is globally paused. Channels are monitored but nothing is being recorded.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Resume") {
                            manager.appConfig.recordingEnabled = true
                            manager.saveAppConfig()
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.08))
                }

                detailTabPicker
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                Divider()

                detailContent
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button(action: { showingAddChannel = true }) {
                    Label("Add Channel", systemImage: "plus")
                }

                Button(action: { showingImportChannels = true }) {
                    Label("Import", systemImage: "square.and.arrow.down")
                }

                Button(action: { showingSettings = true }) {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
        .sheet(isPresented: $showingAddChannel) {
            AddChannelView(
                manager: manager,
                errorMessage: $errorMessage,
                showingError: $showingError,
                onChannelCreated: { username in
                    selectedChannel = username
                    selectedRecordingPath = nil
                    recordingNavigationPaths = []
                    selectedDetailTab = .allChannels
                    updateChannelInfos()
                }
            )
        }
        .sheet(isPresented: $showingImportChannels) {
            ImportChannelsView(manager: manager)
        }
        .sheet(isPresented: $showingEditChannel) {
            if let username = selectedChannel {
                EditChannelView(
                    manager: manager,
                    username: username,
                    errorMessage: $errorMessage,
                    showingError: $showingError,
                    onRenamed: { newUsername in
                        selectedChannel = newUsername
                    }
                )
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(manager: manager)
        }
        .alert("Error", isPresented: $showingError) {
            Button("OK") { }
        } message: {
            Text(errorMessage ?? "Unknown error")
        }
        .frame(minWidth: 1200, minHeight: 820)
        .onAppear {
            startChannelInfoTimer()
        }
        .onChange(of: selectedDetailTab) { _, newTab in
            if newTab != .recording {
                lastNonRecordingDetailTab = newTab
            }
            if newTab == .allChannels {
                lastRecordedSortDataRefreshAt = .distantPast
            }
        }
        .onChange(of: channelSortOption) { _, _ in
            lastRecordedSortDataRefreshAt = .distantPast
        }
        .onChange(of: recordingsIsGroupedByChannel) { _, _ in
            persistRecordingGroupingPreference()
        }
        .onDisappear {
            channelInfoTimer?.invalidate()
            breakScreenScanner.cancel()
            ocrAudit.cancel()
            persistRecordingGroupingPreference()
        }
    }

    private var orderedChannelUsernames: [String] {
        channelInfos.map { $0.username }
    }

    private var detailTabPicker: some View {
        HStack(spacing: 12) {
            Text("View")
                .foregroundStyle(.secondary)

            Spacer()

            HStack(spacing: 0) {
                ForEach(DetailTab.allCases, id: \.self) { tab in
                    Button {
                        selectedDetailTab = tab
                    } label: {
                        HStack(spacing: 5) {
                            Text(tab.title)
                            if let badge = detailTabBadge(for: tab) {
                                Text(badge.text)
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: tab == .recording ? 180 : nil, alignment: .leading)
                                    .foregroundStyle(selectedDetailTab == tab ? .white : .secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        selectedDetailTab == tab
                                            ? Color.white.opacity(0.25)
                                            : Color.secondary.opacity(0.16),
                                        in: Capsule()
                                    )
                            }
                        }
                        .font(.body.weight(.medium))
                        .foregroundStyle(selectedDetailTab == tab ? .white : .primary)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background {
                        if selectedDetailTab == tab {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(Color.accentColor)
                        }
                    }
                    .accessibilityLabel(
                        detailTabAccessibilityLabel(for: tab)
                    )
                }
            }
            .padding(2)
            .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))

            Spacer()
        }
    }

    private func detailTabBadge(for tab: DetailTab) -> (text: String, accessibility: String)? {
        switch tab {
        case .allChannels:
            return channelInfos.isEmpty ? nil : ("\(channelInfos.count)", "\(channelInfos.count) channels")
        case .channel:
            guard let username = selectedChannel else { return nil }
            let recordingCount = channelInfos.first { $0.username == username }?.recordings.count ?? 0
            return (username, "\(username), \(recordingCount) recordings")
        case .recordings:
            let count = recordingsLibraryCount
            return count > 0 ? ("\(count)", "\(count) recordings") : nil
        case .recording:
            guard let selectedRecordingPath else { return nil }
            let filename = URL(fileURLWithPath: selectedRecordingPath).lastPathComponent
            return (filename, filename)
        case .tasks:
            let count = maintenanceTaskCenter.pendingCount
            return count > 0 ? ("\(count)", "\(count) pending") : nil
        case .tools:
            return nil
        }
    }

    private func detailTabAccessibilityLabel(for tab: DetailTab) -> String {
        guard let badge = detailTabBadge(for: tab) else {
            return tab.title
        }
        return "\(tab.title), \(badge.accessibility)"
    }

    private var recordingBackLabel: String {
        switch lastNonRecordingDetailTab {
        case .recordings:
            return "Back to Recordings"
        case .tasks:
            return "Back to Tasks"
        case .tools:
            return "Back to Tools"
        default:
            return "Back to Channel"
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if selectedDetailTab == .allChannels {
            AllChannelsGridView(
                manager: manager,
                selectedChannel: $selectedChannel,
                channelInfos: channelInfos,
                searchText: $searchText,
                statusFilter: $statusFilter,
                genderFilter: $genderFilter,
                selectedTagFilters: $selectedTagFilters,
                favoritesOnly: $channelsFavoritesOnly,
                sortOption: $channelSortOption,
                lastRecordedAtByUsername: lastRecordedAtByUsername,
                onOpenChannel: {
                    selectedRecordingPath = nil
                    recordingNavigationPaths = []
                    selectedDetailTab = .channel
                }
            )
        } else if selectedDetailTab == .tools {
            ToolsView(manager: manager, scanner: breakScreenScanner, audit: ocrAudit,
                      errorReport: errorReport, retentionAnalysis: retentionAnalysis,
                      channelNames: channelInfos.map(\.username)) { path, channel in
                selectedChannel = channel
                selectedRecordingPath = path
                recordingNavigationPaths = [path]
                lastNonRecordingDetailTab = .tools
                selectedDetailTab = .recording
            }
        } else if selectedDetailTab == .tasks {
            MaintenanceTasksView { path, channel in
                selectedChannel = channel
                selectedRecordingPath = path
                recordingNavigationPaths = [path]
                lastNonRecordingDetailTab = .tasks
                selectedDetailTab = .recording
            }
        } else if selectedDetailTab == .recordings {
            RecordingsLibraryView(
                manager: manager,
                refreshGeneration: recordingsRefreshGeneration,
                channelInfos: channelInfos,
                searchText: $recordingsSearchText,
                selectedChannelFilter: $recordingsSelectedChannelFilter,
                selectedTagFilters: $selectedTagFilters,
                isDateFilterEnabled: $recordingsIsDateFilterEnabled,
                selectedDateFilter: $recordingsSelectedDateFilter,
                repairFilter: $recordingsRepairFilter,
                sortOption: $recordingsSortOption,
                favoritesOnly: $recordingsFavoritesOnly,
                currentPage: $recordingsCurrentPage,
                libraryCount: $recordingsLibraryCount,
                isGroupedByChannel: $recordingsIsGroupedByChannel,
                selectedChannelGroup: $recordingsSelectedChannelGroup,
                onOpenRecording: { path, channelUsername, navigationPaths in
                    selectedChannel = channelUsername
                    selectedRecordingPath = path
                    recordingNavigationPaths = navigationPaths
                    lastNonRecordingDetailTab = .recordings
                    selectedDetailTab = .recording
                },
                onOpenTasks: {
                    selectedDetailTab = .tasks
                }
            )
        } else if selectedDetailTab == .recording,
                  let recordingPath = selectedRecordingPath {
            RecordingDetailView(
                manager: manager,
                recordingPath: recordingPath,
                preferredChannelUsername: selectedChannel,
                navigationPaths: recordingNavigationPaths,
                backLabel: recordingBackLabel,
                onBack: {
                    selectedDetailTab = lastNonRecordingDetailTab == .recording ? .channel : lastNonRecordingDetailTab
                },
                onOpenChannel: { channelUsername in
                    selectedChannel = channelUsername
                    selectedDetailTab = .channel
                },
                onSelectRecording: { path, channelUsername in
                    selectedRecordingPath = path
                    if let channelUsername {
                        selectedChannel = channelUsername
                    }
                },
                onOpenTasks: {
                    selectedDetailTab = .tasks
                },
                onMoveToTrash: { deletedPath in
                    recordingNavigationPaths.removeAll { $0 == deletedPath }
                    recordingsRefreshGeneration &+= 1
                    if selectedRecordingPath == deletedPath {
                        selectedRecordingPath = nil
                    }
                }
            )
            .id(recordingPath)
        } else if selectedDetailTab == .recording {
            VStack(spacing: 20) {
                Image(systemName: "film.stack")
                    .font(.system(size: 60))
                    .foregroundColor(.secondary)
                Text("No Recording Selected")
                    .font(.title2)
                    .foregroundColor(.secondary)
                Text("Open a recording from a channel or from the recordings library")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let username = selectedChannel {
            ChannelDetailView(
                manager: manager,
                username: username,
                initialInfo: channelInfos.first(where: { $0.username == username }),
                refreshGeneration: recordingsRefreshGeneration,
                onPrevious: previousChannelUsername == nil ? nil : {
                    if let previousChannelUsername {
                        selectedChannel = previousChannelUsername
                    }
                },
                onNext: nextChannelUsername == nil ? nil : {
                    if let nextChannelUsername {
                        selectedChannel = nextChannelUsername
                    }
                },
                canGoPrevious: previousChannelUsername != nil,
                canGoNext: nextChannelUsername != nil,
                onEdit: { showingEditChannel = true },
                onDeleted: { selectedChannel = nil },
                onOpenRecording: { recordingPath, navigationPaths in
                    selectedRecordingPath = recordingPath
                    recordingNavigationPaths = navigationPaths
                    lastNonRecordingDetailTab = .channel
                    selectedDetailTab = .recording
                },
                onViewAllRecordings: {
                    recordingsSelectedChannelFilter = username
                    selectedDetailTab = .recordings
                },
                onSelectTag: { tag in
                    selectedTagFilters = [tag]
                    selectedDetailTab = .allChannels
                }
            )
            .id(username)
        } else {
            VStack(spacing: 20) {
                Image(systemName: "tv")
                    .font(.system(size: 60))
                    .foregroundColor(.secondary)
                Text("No Channel Selected")
                    .font(.title2)
                    .foregroundColor(.secondary)
                Text("Open a channel from the All Channels grid")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var filteredSortedChannelInfos: [ChannelInfo] {
        ChannelListOrdering.filteredAndSorted(
            channelInfos,
            searchText: searchText,
            statusFilter: statusFilter,
            genderFilter: genderFilter,
            tagFilters: selectedTagFilters,
            sortOption: channelSortOption,
            lastRecordedAtByUsername: lastRecordedAtByUsername,
            favoritesOnly: channelsFavoritesOnly
        )
    }

    private var navigationChannelUsernames: [String] {
        filteredSortedChannelInfos.map(\.username)
    }

    private var selectedChannelIndex: Int? {
        guard let selectedChannel else { return nil }
        return navigationChannelUsernames.firstIndex(of: selectedChannel)
    }

    private var previousChannelUsername: String? {
        guard let selectedChannelIndex, selectedChannelIndex > 0 else { return nil }
        return navigationChannelUsernames[selectedChannelIndex - 1]
    }

    private var nextChannelUsername: String? {
        guard let selectedChannelIndex,
              selectedChannelIndex < navigationChannelUsernames.count - 1 else { return nil }
        return navigationChannelUsernames[selectedChannelIndex + 1]
    }

    private func startChannelInfoTimer() {
        updateChannelInfos()
        channelInfoTimer?.invalidate()
        channelInfoTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            updateChannelInfos()
        }
    }

    private func updateChannelInfos() {
        guard !isRefreshingChannelInfos else { return }
        isRefreshingChannelInfos = true

        Task { @MainActor in
            defer { isRefreshingChannelInfos = false }
            channelInfos = await manager.getAllChannelInfo()

            if selectedDetailTab == .allChannels,
               channelSortOption == .lastRecorded,
               Date().timeIntervalSince(lastRecordedSortDataRefreshAt) >= 30 {
                lastRecordedAtByUsername = await manager.getLatestRecordingTimestampsByChannel()
                lastRecordedSortDataRefreshAt = Date()
            }

            if let selectedChannel,
               !orderedChannelUsernames.contains(selectedChannel) {
                self.selectedChannel = nil
            }
        }
    }
}

struct AllChannelsGridView: View {
    private struct StatusCounts {
        let total: Int
        let online: Int
        let privateRoom: Int
        let away: Int
        let hidden: Int
        let recording: Int
        let paused: Int
        let autoRecordEnabled: Int
        let limitReached: Int
        let offline: Int
        let invalid: Int
    }

    @ObservedObject var manager: ChannelManager
    @Binding var selectedChannel: String?
    let channelInfos: [ChannelInfo]
    @Binding var searchText: String
    @Binding var statusFilter: ChannelStatusFilter
    @Binding var genderFilter: String?
    @Binding var selectedTagFilters: Set<String>
    @Binding var favoritesOnly: Bool
    @Binding var sortOption: ChannelSortOption
    let lastRecordedAtByUsername: [String: Int64]
    var onOpenChannel: (() -> Void)? = nil

    private let gridColumns = [GridItem(.adaptive(minimum: 260), spacing: 14)]

    var body: some View {
        Group {
            if channelInfos.isEmpty {
                if manager.isHydratingChannels {
                    VStack(spacing: 12) {
                        ProgressView()
                            .scaleEffect(1.1)
                        Text("Loading channels...")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        Text("Fetching your channel list")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "rectangle.grid.2x2")
                            .font(.system(size: 40))
                            .foregroundColor(.secondary)
                        Text("No Channels")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        Text("Add a channel to populate the preview grid")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    VStack(spacing: 8) {
                        HStack(alignment: .center, spacing: 10) {
                            TextField("Filter by username or tag", text: $searchText)
                                .textFieldStyle(.roundedBorder)
                                .frame(minWidth: 240, idealWidth: 380, maxWidth: 520)

                            if selectedTagFilters.isEmpty {
                                Spacer(minLength: 0)
                            } else {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 6) {
                                        ForEach(selectedTagFilters.sorted(), id: \.self) { tag in
                                            TagPill(tag: tag, isSelected: true, showsRemoveIcon: true) {
                                                selectedTagFilters.remove(tag)
                                            }
                                        }
                                        Button("Clear") {
                                            selectedTagFilters.removeAll()
                                        }
                                        .font(.caption)
                                        .buttonStyle(.plain)
                                        .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 2)
                                }
                                .frame(maxWidth: .infinity, alignment: .trailing)
                            }

                            ChannelTagFilterMenu(
                                availableTags: availableTags,
                                selectedTags: $selectedTagFilters
                            )

                            Toggle(isOn: $favoritesOnly) {
                                Label("Favorites Only", systemImage: favoritesOnly ? "star.fill" : "star")
                            }
                            .toggleStyle(.button)

                            Picker("Sort", selection: $sortOption) {
                                ForEach(ChannelSortOption.allCases) { option in
                                    Text(option.rawValue).tag(option)
                                }
                            }
                            .pickerStyle(.menu)
                        }

                        HStack(spacing: 8) {
                            countChip("Total", count: statusCounts.total, tint: .primary) {
                                statusFilter = .all
                            }
                            countChip("Online", count: statusCounts.online, tint: .mint) {
                                statusFilter = .online
                            }
                            countChip("Private", count: statusCounts.privateRoom, tint: .purple) {
                                statusFilter = .privateRoom
                            }
                            countChip("Away", count: statusCounts.away, tint: .orange) {
                                statusFilter = .away
                            }
                            countChip("Hidden", count: statusCounts.hidden, tint: .indigo) {
                                statusFilter = .hidden
                            }
                            countChip("Recording", count: statusCounts.recording, tint: .green) {
                                statusFilter = .recording
                            }
                            countChip("Paused", count: statusCounts.paused, tint: .orange) {
                                statusFilter = .paused
                            }
                            countChip("Auto Record", count: statusCounts.autoRecordEnabled, tint: .blue) {
                                statusFilter = .autoRecordEnabled
                            }
                            countChip("Limit Reached", count: statusCounts.limitReached, tint: .yellow) {
                                statusFilter = .limitReached
                            }
                            countChip("Offline", count: statusCounts.offline, tint: .secondary) {
                                statusFilter = .offline
                            }
                            countChip("Invalid", count: statusCounts.invalid, tint: .red) {
                                statusFilter = .invalid
                            }
                            countChip("Showing", count: filteredChannelInfos.count, tint: .blue) {
                                statusFilter = .all
                            }
                            
                            Spacer(minLength: 0)
                        }

                        HStack(spacing: 8) {
                            Button(action: { genderFilter = nil }) {
                                HStack(spacing: 4) {
                                    Text("All")
                                        .font(.caption)
                                        .lineLimit(1)
                                    if genderFilter == nil {
                                        Image(systemName: "checkmark")
                                            .font(.caption2)
                                    }
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(GenderFilterButtonStyle(isSelected: genderFilter == nil))
                            
                            if availableGenders.isEmpty {
                                Text("Fetching bio...")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            } else {
                                ForEach(availableGenders, id: \.self) { gender in
                                    Button(action: { genderFilter = gender }) {
                                        HStack(spacing: 4) {
                                            Text(gender)
                                                .font(.caption)
                                                .lineLimit(1)
                                            if genderFilter == gender {
                                                Image(systemName: "checkmark")
                                                    .font(.caption2)
                                            }
                                        }
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                    }
                                    .buttonStyle(GenderFilterButtonStyle(isSelected: genderFilter == gender))
                                }
                            }
                            
                            Spacer(minLength: 0)
                        }

                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                    if filteredChannelInfos.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "line.3.horizontal.decrease.circle")
                                .font(.title2)
                                .foregroundColor(.secondary)
                            Text("No matching channels")
                                .font(.headline)
                                .foregroundColor(.secondary)
                            Text("Adjust the search text or status filter")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            LazyVGrid(columns: gridColumns, spacing: 14) {
                                ForEach(filteredChannelInfos) { info in
                                    ChannelPreviewCard(
                                        manager: manager,
                                        info: info,
                                        isSelected: selectedChannel == info.username,
                                        selectedTags: selectedTagFilters,
                                        onToggleTag: { tag in
                                            if selectedTagFilters.contains(tag) {
                                                selectedTagFilters.remove(tag)
                                            } else {
                                                selectedTagFilters.insert(tag)
                                            }
                                        }
                                    )
                                    .onTapGesture {
                                        selectedChannel = info.username
                                        onOpenChannel?()
                                    }
                                }
                            }
                            .padding(16)
                        }
                    }
                }
            }
        }
    }

    private var filteredChannelInfos: [ChannelInfo] {
        ChannelListOrdering.filteredAndSorted(
            channelInfos,
            searchText: searchText,
            statusFilter: statusFilter,
            genderFilter: genderFilter,
            tagFilters: selectedTagFilters,
            sortOption: sortOption,
            lastRecordedAtByUsername: lastRecordedAtByUsername,
            favoritesOnly: favoritesOnly
        )
    }

    private var statusCounts: StatusCounts {
        StatusCounts(
            total: channelInfos.count,
            online: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .online) }.count,
            privateRoom: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .privateRoom) }.count,
            away: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .away) }.count,
            hidden: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .hidden) }.count,
            recording: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .recording) }.count,
            paused: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .paused) }.count,
            autoRecordEnabled: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .autoRecordEnabled) }.count,
            limitReached: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .limitReached) }.count,
            offline: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .offline) }.count,
            invalid: channelInfos.filter { ChannelListOrdering.matchesStatusFilter($0, filter: .invalid) }.count
        )
    }

    private var availableGenders: [String] {
        let genders = Set(channelInfos.compactMap { $0.bioMetadata?.gender })
        return genders.sorted()
    }

    private var availableTags: [String] {
        Set(channelInfos.flatMap { $0.bioMetadata?.tags ?? [] }).sorted()
    }

    private func countChip(_ title: String, count: Int, tint: Color, action: (() -> Void)? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
                .lineLimit(1)
            Text("\(count)")
                .font(.caption)
                .fontWeight(.semibold)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(tint.opacity(0.12))
        .foregroundColor(tint)
        .clipShape(Capsule())
        .onTapGesture {
            action?()
        }
    }
}

private struct ManualQueuePlannerSheet: View {
    @ObservedObject var manager: ChannelManager
    let channelInfos: [ChannelInfo]

    @Environment(\.dismiss) private var dismiss

    @State private var plannerOrder: [String] = []
    @State private var activeRecordings: [String] = []
    @State private var slotCapacity: Int = 1
    @State private var recordingEnabledAtLoad = true
    @State private var isLoading = true
    @State private var isApplying = false
    @State private var autoRefreshTimer: Timer?

    private var infoByUsername: [String: ChannelInfo] {
        Dictionary(uniqueKeysWithValues: channelInfos.map { ($0.username, $0) })
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Use arrows to change priority. Changes apply immediately: top rows are slot targets, rows below are queue order.")
                    .font(.callout)
                    .foregroundColor(.secondary)

                HStack(spacing: 8) {
                    queueStatChip("Slots", value: "\(slotCapacity)", color: .blue)
                    queueStatChip("Recording", value: "\(activeRecordings.count)", color: .green)
                    queueStatChip("Waiting", value: "\(max(0, plannerOrder.count - slotCapacity))", color: .orange)
                    if !recordingEnabledAtLoad {
                        queueStatChip("Global Recording", value: "Paused", color: .red)
                    }
                    Spacer()

                    if isApplying {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button {
                        Task {
                            await loadSnapshot()
                        }
                    } label: {
                        Label("Reload", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isLoading || isApplying)
                }

                if !recordingEnabledAtLoad {
                    Text("Global recording is paused. Queue order and slot targets will still be applied, but recordings will not start until recording is resumed.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Loading queue state...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("Slot assignment order")
                        .font(.headline)

                    List {
                        ForEach(Array(plannerOrder.enumerated()), id: \.element) { index, username in
                            unifiedPlannerRow(index: index, username: username)
                        }
                    }
                    .frame(minHeight: 360)

                    Text("Tip: move a waiting-live channel into the top \(slotCapacity) rows to rotate it into a slot. Recording channels moved below slot rows are rotated out automatically.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(16)
            .navigationTitle("Manage Recording Slots")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .disabled(isApplying)
                }
            }
        }
        .frame(minWidth: 840, minHeight: 560)
        .task {
            await loadSnapshot()
            startAutoRefreshTimer()
        }
        .onDisappear {
            autoRefreshTimer?.invalidate()
            autoRefreshTimer = nil
        }
    }

    private func loadSnapshot() async {
        isLoading = true
        let snapshot = await manager.getRecordingQueueSnapshot()
        recordingEnabledAtLoad = snapshot.recordingEnabled
        activeRecordings = snapshot.activeUsernames
        slotCapacity = max(1, snapshot.maxConcurrent == 0 ? snapshot.activeUsernames.count : snapshot.maxConcurrent)

        var merged: [String] = []
        for username in snapshot.activeUsernames + snapshot.waitingUsernames {
            if !merged.contains(username) {
                merged.append(username)
            }
        }
        plannerOrder = merged

        isLoading = false
    }

    private func startAutoRefreshTimer() {
        autoRefreshTimer?.invalidate()
        autoRefreshTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { _ in
            guard !isApplying else { return }
            Task {
                await loadSnapshot()
            }
        }
    }

    private func movePriority(username: String, direction: Int) {
        guard !isApplying else { return }
        guard let currentIndex = plannerOrder.firstIndex(of: username) else { return }

        let targetIndex = currentIndex + direction
        guard plannerOrder.indices.contains(targetIndex) else { return }

        plannerOrder.swapAt(currentIndex, targetIndex)

        Task {
            await applyPlanLive()
        }
    }

    private func applyPlanLive() async {
        isApplying = true
        let desiredInSlots = Array(plannerOrder.prefix(slotCapacity))
        let desiredSlotSet = Set(desiredInSlots)
        let activeSet = Set(activeRecordings)

        let rotateOut = activeRecordings.filter { !desiredSlotSet.contains($0) }
        let waitingOrder = plannerOrder.filter { !activeSet.contains($0) }

        await manager.applyManualRecordingQueue(
            waitingOrder: waitingOrder,
            rotateOutRecordings: rotateOut,
            releaseHoldAfterApply: false
        )

        isApplying = false
        await loadSnapshot()
    }

    @ViewBuilder
    private func unifiedPlannerRow(index: Int, username: String) -> some View {
        let inSlot = index < slotCapacity
        let showsBoundary = index == slotCapacity && slotCapacity > 0 && slotCapacity < plannerOrder.count

        VStack(spacing: 6) {
            if showsBoundary {
                HStack(spacing: 8) {
                    Divider()
                    Text("Queue starts below")
                        .font(.caption2)
                        .foregroundColor(.orange)
                    Divider()
                }
                .padding(.vertical, 2)
            }

            HStack(spacing: 8) {
                Text(inSlot ? "Slot \(index + 1)" : "Queue \(index - slotCapacity + 1)")
                    .font(.caption)
                    .foregroundColor(inSlot ? .green : .orange)
                    .frame(width: 64, alignment: .leading)

                Text(username)
                    .font(.body.monospaced())
                    .lineLimit(1)
                Spacer()

                if let info = infoByUsername[username] {
                    if activeRecordings.contains(username) {
                        Text("Recording")
                            .font(.caption)
                            .foregroundColor(.green)
                    } else if info.isOnline {
                        Text("Waiting Live")
                            .font(.caption)
                            .foregroundColor(.blue)
                    } else {
                        Text("Waiting Offline")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    if info.isNoPersonDetected {
                        Text(formatNoPersonDuration(info.noPersonDurationSeconds))
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                } else {
                    Text("Unknown")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                HStack(spacing: 4) {
                    Button {
                        movePriority(username: username, direction: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isApplying || index == 0)

                    Button {
                        movePriority(username: username, direction: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isApplying || index >= plannerOrder.count - 1)
                }
            }
            .contentShape(Rectangle())
        }
        .padding(.vertical, 1)
        .listRowBackground((inSlot ? Color.green.opacity(0.06) : Color.orange.opacity(0.05)))
    }

    private func queueStatChip(_ title: String, value: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption)
            Text(value)
                .font(.caption)
                .fontWeight(.semibold)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(color.opacity(0.13))
        .foregroundColor(color)
        .clipShape(Capsule())
    }
}

enum RecordingSortOption: String, CaseIterable, Identifiable {
    case newest = "Newest"
    case oldest = "Oldest"
    case largest = "Largest"
    case smallest = "Smallest"
    case filename = "Filename"
    case channelAZ = "Channel (A–Z)"
    case channelZA = "Channel (Z–A)"

    var id: String { rawValue }
}

struct RecordingChannelGroup<Item>: Identifiable {
    let channelName: String
    let items: [Item]
    var id: String { channelName }
}

enum RecordingChannelGrouping {
    static func groups<Item>(
        from items: [Item],
        channelName: (Item) -> String
    ) -> [RecordingChannelGroup<Item>] {
        var grouped: [String: [Item]] = [:]
        for item in items {
            let name = channelName(item)
            grouped[name, default: []].append(item)
        }
        return grouped.map { RecordingChannelGroup(channelName: $0.key, items: $0.value) }
    }

    static func sorted<Item>(
        _ groups: [RecordingChannelGroup<Item>],
        sortOption: RecordingSortOption,
        channelName: (Item) -> String,
        modifiedAt: (Item) -> Date,
        sizeBytes: (Item) -> Int64
    ) -> [RecordingChannelGroup<Item>] {
        groups.sorted { lhs, rhs in
            switch sortOption {
            case .newest:
                let lhsDate = lhs.items.map(modifiedAt).max() ?? .distantPast
                let rhsDate = rhs.items.map(modifiedAt).max() ?? .distantPast
                if lhsDate == rhsDate {
                    return lhs.channelName.localizedCaseInsensitiveCompare(rhs.channelName) == .orderedAscending
                }
                return lhsDate > rhsDate
            case .oldest:
                let lhsDate = lhs.items.map(modifiedAt).min() ?? .distantFuture
                let rhsDate = rhs.items.map(modifiedAt).min() ?? .distantFuture
                if lhsDate == rhsDate {
                    return lhs.channelName.localizedCaseInsensitiveCompare(rhs.channelName) == .orderedAscending
                }
                return lhsDate < rhsDate
            case .largest:
                let lhsSize = lhs.items.reduce(Int64(0)) { $0 + sizeBytes($1) }
                let rhsSize = rhs.items.reduce(Int64(0)) { $0 + sizeBytes($1) }
                if lhsSize == rhsSize {
                    return lhs.channelName.localizedCaseInsensitiveCompare(rhs.channelName) == .orderedAscending
                }
                return lhsSize > rhsSize
            case .smallest:
                let lhsSize = lhs.items.reduce(Int64(0)) { $0 + sizeBytes($1) }
                let rhsSize = rhs.items.reduce(Int64(0)) { $0 + sizeBytes($1) }
                if lhsSize == rhsSize {
                    return lhs.channelName.localizedCaseInsensitiveCompare(rhs.channelName) == .orderedAscending
                }
                return lhsSize < rhsSize
            case .filename:
                return lhs.channelName.localizedCaseInsensitiveCompare(rhs.channelName) == .orderedAscending
            case .channelAZ:
                return lhs.channelName.localizedCaseInsensitiveCompare(rhs.channelName) == .orderedAscending
            case .channelZA:
                return lhs.channelName.localizedCaseInsensitiveCompare(rhs.channelName) == .orderedDescending
            }
        }
    }
}

enum SplitRecordingSuggestionFilter {
    static func matching(_ groups: [SplitRecordingGroup], visiblePaths: Set<String>) -> [SplitRecordingGroup] {
        guard !visiblePaths.isEmpty else { return [] }
        return groups.filter { group in
            group.members.filter { visiblePaths.contains($0.path) }.count >= 2
        }
    }

    static func filteredMembers(
        from group: SplitRecordingGroup,
        visiblePaths: Set<String>
    ) -> SplitRecordingGroup? {
        let members = group.members.filter { visiblePaths.contains($0.path) }
        guard members.count >= 2 else { return nil }
        return SplitRecordingGroup(
            id: group.id,
            channelUsername: group.channelUsername,
            members: members,
            missingCount: group.missingCount
        )
    }
}

private struct SplitGroupsSheet: View {
    @ObservedObject var manager: ChannelManager
    let visiblePaths: Set<String>
    let scopeDescription: String
    let onCombine: (SplitRecordingGroup) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [SplitRecordingGroup] = []
    @State private var isLoading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Combine Split Recordings")
                    .font(.headline)
                Spacer()
                Button("Refresh") {
                    Task { await load() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoading)
            }

            Text(scopeDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groups.isEmpty {
                Text("No split recordings match the current filters.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(groups) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(group.channelUsername)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: group.totalSizeBytes, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let started = group.members.first?.startedAt {
                            Text(started.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(memberSummary(for: group))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            Spacer()
                            Button("Combine") {
                                Task {
                                    // Re-read the group so the combine list reflects files finalized since the sheet loaded.
                                    let fresh = await manager.getSplitRecordingGroups().first { $0.id == group.id }
                                    guard let fresh else {
                                        await load()
                                        return
                                    }
                                    guard let filteredFresh = SplitRecordingSuggestionFilter.filteredMembers(
                                        from: fresh,
                                        visiblePaths: visiblePaths
                                    ) else {
                                        await load()
                                        return
                                    }
                                    onCombine(filteredFresh)
                                    dismiss()
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            HStack {
                Spacer()
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
        .task { await load() }
    }

    private func memberSummary(for group: SplitRecordingGroup) -> String {
        let base = "\(group.members.count) files"
        guard group.missingCount > 0 else { return base }
        return "\(base) · \(group.missingCount) deleted, moved, or still recording (excluded)"
    }

    private func load() async {
        isLoading = true
        let allGroups = await manager.getSplitRecordingGroups()
        groups = SplitRecordingSuggestionFilter.matching(allGroups, visiblePaths: visiblePaths)
        isLoading = false
    }
}

private struct RecordingOptimizationSheet: View {
    let paths: [String]
    let onOptimize: (RecordingOptimizationOptions) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var codec: RecordingOptimizationCodec = .h264
    @State private var crf: Int = 22
    @State private var replaceOriginal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Optimize recordings")
                    .font(.headline)
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.bordered)
            }

            Text("\(paths.count) completed recording\(paths.count == 1 ? "" : "s") selected from the current library filters.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Picker("Codec", selection: $codec) {
                ForEach(RecordingOptimizationCodec.allCases) { codec in
                    Text(codec.rawValue).tag(codec)
                }
            }
            .pickerStyle(.segmented)

            Picker("Quality", selection: $crf) {
                Text("High · CRF 20").tag(20)
                Text("Balanced · CRF 22").tag(22)
                Text("Compact · CRF 24").tag(24)
            }
            .pickerStyle(.radioGroup)

            Toggle("Replace original after verification", isOn: $replaceOriginal)
                .toggleStyle(.checkbox)

            Label(
                replaceOriginal
                    ? "The original recording is moved to Trash only after the MP4 validates and the existing recording metadata is updated. HEVC can take substantially longer and is less compatible with older players."
                    : "Outputs are saved beside each original with an `_optimized` filename. Originals remain unchanged. HEVC can take substantially longer and is less compatible with older players.",
                systemImage: "info.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Start Optimization") {
                    onOptimize(RecordingOptimizationOptions(
                        codec: codec,
                        crf: crf,
                        replaceOriginal: replaceOriginal
                    ))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(paths.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}

private struct RecordingLibraryItem: Identifiable {
    let path: String
    let filename: String
    let channelName: String
    let isChannelActive: Bool
    let isFavorite: Bool
    let recordingStatus: String
    let fileExtension: String
    let sizeBytes: Int64
    let durationSeconds: Double
    let mediaDurationSeconds: Double?
    let mediaDurationCheckedAt: Date?
    let startedAt: Date?
    let endedAt: Date?
    let modifiedAt: Date
    let thumbnailSourcePath: String?
    let channelThumbnailPath: String?
    let isInProgress: Bool
    let isActivelyFinalizing: Bool
    let isMissing: Bool
    let isPreviewable: Bool
    let isOpenable: Bool

    var id: String { path }

    /// Damaged recordings reuse the in-progress thumbnail/probe handling but are not being recorded.
    var needsRepair: Bool {
        recordingStatus == "completed_invalid" || recordingStatus == "completed_with_remux_warning"
    }

    var thumbnailCacheKey: String {
        let modifiedStamp = Int64(modifiedAt.timeIntervalSince1970)
        let source = thumbnailSourcePath ?? "none"
        let channelThumb = channelThumbnailPath ?? "none"
        return "\(path)|\(source)|\(channelThumb)|\(sizeBytes)|\(modifiedStamp)|\(isInProgress)"
    }

    func settingFavorite(_ isFavorite: Bool) -> RecordingLibraryItem {
        RecordingLibraryItem(
            path: path,
            filename: filename,
            channelName: channelName,
            isChannelActive: isChannelActive,
            isFavorite: isFavorite,
            recordingStatus: recordingStatus,
            fileExtension: fileExtension,
            sizeBytes: sizeBytes,
            durationSeconds: durationSeconds,
            mediaDurationSeconds: mediaDurationSeconds,
            mediaDurationCheckedAt: mediaDurationCheckedAt,
            startedAt: startedAt,
            endedAt: endedAt,
            modifiedAt: modifiedAt,
            thumbnailSourcePath: thumbnailSourcePath,
            channelThumbnailPath: channelThumbnailPath,
            isInProgress: isInProgress,
            isActivelyFinalizing: isActivelyFinalizing,
            isMissing: isMissing,
            isPreviewable: isPreviewable,
            isOpenable: isOpenable
        )
    }
}

@available(macOS 13.0, *)
private actor RecordingThumbnailStore {
    static let shared = RecordingThumbnailStore()
    private enum MemoryPressureLevel {
        case warning
        case critical
    }

    private var inFlight: [String: Task<String?, Never>] = [:]
    private var lastFailureAt: [String: Date] = [:]
    private let maxFailureEntries = 2000
    private let failureRetryInterval: TimeInterval = 300
    private let fileManager = FileManager.default
    private let cacheDirectory: URL
    private let memoryPressureSource: DispatchSourceMemoryPressure
    
    // Keep decoded cache modest for 8 GB systems.
    private var imageCache: [String: NSImage] = [:]
    private var imageCacheOrder: [String] = []
    private let maxCachedImages: Int = 96
    private let warningCachedImages: Int = 48
    private let criticalCachedImages: Int = 16
    private let decodeThumbnailMaxPixelSize: Int = 640
    
    // Limit concurrent image decode operations to prevent main-thread blocking
    private let concurrentDecodeLimit = 2
    private var activeDecode: Int = 0

    init() {
        let cachesRoot = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        cacheDirectory = cachesRoot
            .appendingPathComponent("ChaturbateDVR", isDirectory: true)
            .appendingPathComponent("recording-card-thumbnails", isDirectory: true)

        memoryPressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )

        try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        memoryPressureSource.setEventHandler { [weak self, weak memoryPressureSource] in
            guard let source = memoryPressureSource else { return }
            let events = source.data
            let level: MemoryPressureLevel = events.contains(.critical) ? .critical : .warning
            Task {
                await self?.handleMemoryPressure(level: level)
            }
        }
        memoryPressureSource.resume()
    }

    func thumbnailPath(for item: RecordingLibraryItem) async -> String? {
        guard let sourcePathRaw = item.thumbnailSourcePath else {
            return nil
        }

        pruneFailureCacheIfNeeded()

        let cacheKey = item.thumbnailCacheKey
        let destinationURL = cacheDirectory.appendingPathComponent("\(Self.stableHash(cacheKey)).jpg")

        if fileManager.fileExists(atPath: destinationURL.path) {
            return destinationURL.path
        }

        if let failedAt = lastFailureAt[cacheKey],
           Date().timeIntervalSince(failedAt) < failureRetryInterval {
            return nil
        }

        if let existingTask = inFlight[cacheKey] {
            return await existingTask.value
        }

        let sourcePath = (sourcePathRaw as NSString).expandingTildeInPath
        let task = Task.detached(priority: .userInitiated) {
            await Self.generateThumbnail(sourcePath: sourcePath, destinationURL: destinationURL)
        }
        inFlight[cacheKey] = task

        let result = await task.value
        inFlight[cacheKey] = nil

        if result == nil {
            lastFailureAt[cacheKey] = Date()
        } else {
            lastFailureAt[cacheKey] = nil
        }

        return result
    }

    func prewarm(items: [RecordingLibraryItem]) async {
        for item in items {
            if Task.isCancelled { return }
            if let path = await thumbnailPath(for: item) {
                _ = await getDecodedImage(fromPath: path)
            }
        }
    }

    func getDecodedImage(fromPath path: String?) async -> NSImage? {
        guard let path else { return nil }

        if let cached = imageCache[path] {
            touchCacheEntry(path)
            return cached
        }

        let expandedPath = (path as NSString).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: expandedPath)

        // Respect decode concurrency limit to prevent main-thread blocking during scroll
        while activeDecode >= concurrentDecodeLimit {
            // Yield while waiting for a slot to open
            await Task.yield()
        }
        
        activeDecode += 1
        defer { activeDecode -= 1 }

        // Read file data on background thread
        let data = await Task.detached(priority: .utility) {
            try? Data(contentsOf: fileURL, options: [.mappedIfSafe])
        }.value

        guard let data else { return nil }

        let image = Self.decodeThumbnailImage(from: data, maxPixelSize: decodeThumbnailMaxPixelSize)

        guard let image else { return nil }
        cacheDecodedImage(image, forPath: path)
        return image
    }

    private func cacheDecodedImage(_ image: NSImage, forPath path: String) {
        imageCache[path] = image

        if !imageCacheOrder.contains(path) {
            imageCacheOrder.append(path)
        } else {
            if let index = imageCacheOrder.firstIndex(of: path) {
                imageCacheOrder.remove(at: index)
                imageCacheOrder.append(path)
            }
        }

        // Maintain LRU cache with expanded size
        while imageCacheOrder.count > maxCachedImages {
            if let lruPath = imageCacheOrder.first {
                imageCacheOrder.removeFirst()
                imageCache.removeValue(forKey: lruPath)
            }
        }
    }

    private func touchCacheEntry(_ path: String) {
        if let index = imageCacheOrder.firstIndex(of: path) {
            imageCacheOrder.remove(at: index)
            imageCacheOrder.append(path)
        }
    }

    private func pruneFailureCacheIfNeeded() {
        guard lastFailureAt.count > maxFailureEntries else { return }
        let cutoff = Date().addingTimeInterval(-failureRetryInterval)
        lastFailureAt = lastFailureAt.filter { _, date in
            date >= cutoff
        }
    }

    private func handleMemoryPressure(level: MemoryPressureLevel) {
        switch level {
        case .warning:
            trimDecodedCache(to: warningCachedImages)
        case .critical:
            trimDecodedCache(to: criticalCachedImages)
        }
    }

    private func trimDecodedCache(to keepCount: Int) {
        let target = max(0, keepCount)
        while imageCacheOrder.count > target {
            let lruPath = imageCacheOrder.removeFirst()
            imageCache.removeValue(forKey: lruPath)
        }
    }

    private nonisolated static func decodeThumbnailImage(from data: Data, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private nonisolated static func generateThumbnail(sourcePath: String, destinationURL: URL) async -> String? {
        let sourceURL = URL(fileURLWithPath: sourcePath)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return nil }

        let asset = AVURLAsset(
            url: sourceURL,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        )
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true
        imageGenerator.maximumSize = CGSize(width: 480, height: 270)
        imageGenerator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        imageGenerator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)

        let candidateTimes = [
            CMTime(seconds: 1, preferredTimescale: 600),
            CMTime(seconds: 3, preferredTimescale: 600),
            CMTime(seconds: 0, preferredTimescale: 600)
        ]

        for time in candidateTimes {
            guard let cgImage = try? await imageGenerator.image(at: time).image else {
                continue
            }

            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.68]) else {
                continue
            }

            do {
                try data.write(to: destinationURL, options: .atomic)
                return destinationURL.path
            } catch {
                return nil
            }
        }

        return nil
    }

    private nonisolated static func stableHash(_ input: String) -> String {
        var hash: UInt64 = 1469598103934665603
        for byte in input.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }
}

private struct RecordingThumbnailView: View {
    let item: RecordingLibraryItem

    @State private var thumbnailImage: NSImage?
    @State private var isLoading = false
    @State private var lastLoadedCacheKey: String?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(NSColor.controlBackgroundColor).opacity(0.45))

            if let thumbnailImage {
                Color.clear
                    .overlay {
                        Image(nsImage: thumbnailImage)
                            .resizable()
                            .scaledToFill()
                    }
                    .clipped()
            } else if isLoading {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading preview...")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            } else if item.isInProgress {
                VStack(spacing: 7) {
                    Image(systemName: item.needsRepair ? "wrench.and.screwdriver" : "record.circle")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundColor(.orange)
                    Text(item.needsRepair ? "Needs repair" : "Recording in progress")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            } else if item.isActivelyFinalizing {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Finalizing...")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            } else {
                Image(systemName: "film")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundColor(.secondary)
            }
        }
        .frame(height: 120)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .bottomLeading) {
            if item.isActivelyFinalizing {
                HStack(spacing: 4) {
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(width: 10, height: 10)
                    Text("Remuxing")
                        .font(.caption2)
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial)
                .foregroundColor(.primary)
                .clipShape(Capsule())
                .padding(6)
            }
        }
        .task(id: item.thumbnailCacheKey) {
            // Skip if cache key hasn't actually changed (e.g., only isActivelyFinalizing changed)
            let currentKey = item.thumbnailCacheKey
            if lastLoadedCacheKey == currentKey {
                return
            }
            
            lastLoadedCacheKey = currentKey
            isLoading = true
            thumbnailImage = nil

            // Don't load thumbnails for actively finalizing recordings - show placeholder instead
            if item.isActivelyFinalizing {
                isLoading = false
                return
            }

            if item.isInProgress {
                thumbnailImage = await loadImage(atPath: item.channelThumbnailPath)
            } else {
                let generatedPath = await RecordingThumbnailStore.shared.thumbnailPath(for: item)
                thumbnailImage = await RecordingThumbnailStore.shared.getDecodedImage(fromPath: generatedPath)
            }

            isLoading = false
        }
    }

    private func loadImage(atPath path: String?) async -> NSImage? {
        guard let path else { return nil }

        let expandedPath = (path as NSString).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: expandedPath)

        let data = await Task.detached(priority: .utility) {
            try? Data(contentsOf: fileURL, options: [.mappedIfSafe])
        }.value

        guard let data else { return nil }
        return NSImage(data: data)
    }
}

enum RecordingRepairFilter: Equatable {
    case all
    case missing
    case durationMismatch
    case pendingScan
    case scanning
    case good
    case needsRemux
    case queued
    case remuxing
    case repaired
    case failed
    case unsupported

    var label: String {
        switch self {
        case .all:         return "All"
        case .missing:     return "Missing"
        case .durationMismatch: return "Duration Mismatch"
        case .pendingScan: return "Pending"
        case .scanning:    return "Scanning"
        case .good:        return "Good"
        case .needsRemux:  return "Needs Remux"
        case .queued:      return "Queued"
        case .remuxing:    return "Remuxing"
        case .repaired:    return "Repaired"
        case .failed:      return "Failed"
        case .unsupported: return "Excluded"
        }
    }

    var tint: Color {
        switch self {
        case .all:         return .primary
        case .missing:     return .orange
        case .durationMismatch: return .red
        case .pendingScan: return .secondary
        case .scanning:    return .blue
        case .good:        return .green
        case .needsRemux:  return .orange
        case .queued:      return .orange
        case .remuxing:    return .mint
        case .repaired:    return .green
        case .failed:      return .red
        case .unsupported: return .secondary
        }
    }

    func matches(_ state: RecordingRepairState) -> Bool {
        switch (self, state) {
        case (.all, _):               return true
        case (.pendingScan, .pendingScan): return true
        case (.scanning, .scanning):  return true
        case (.good, .good):          return true
        case (.needsRemux, .needsRemux): return true
        case (.queued, .queued):      return true
        case (.remuxing, .remuxing):  return true
        case (.repaired, .repaired):  return true
        case (.failed, .failed):      return true
        case (.unsupported, .unsupported): return true
        default:                      return false
        }
    }
}

private struct RecordingRepairFilterCounts {
    var all = 0
    var missing = 0
    var durationMismatch = 0
    var pendingScan = 0
    var scanning = 0
    var good = 0
    var needsRemux = 0
    var queued = 0
    var remuxing = 0
    var repaired = 0
    var failed = 0
    var unsupported = 0

    func count(for filter: RecordingRepairFilter) -> Int {
        switch filter {
        case .all: return all
        case .missing: return missing
        case .durationMismatch: return durationMismatch
        case .pendingScan: return pendingScan
        case .scanning: return scanning
        case .good: return good
        case .needsRemux: return needsRemux
        case .queued: return queued
        case .remuxing: return remuxing
        case .repaired: return repaired
        case .failed: return failed
        case .unsupported: return unsupported
        }
    }
}

struct RecordingsLibraryView: View {
    private enum RefreshTimeoutError: LocalizedError {
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case let .timedOut(step):
                return "Timed out while \(step)."
            }
        }
    }

    @ObservedObject var manager: ChannelManager
    let refreshGeneration: Int
    let channelInfos: [ChannelInfo]
    @Binding var searchText: String
    @Binding var selectedChannelFilter: String
    @Binding var selectedTagFilters: Set<String>
    @Binding var isDateFilterEnabled: Bool
    @Binding var selectedDateFilter: Date
    @Binding var repairFilter: RecordingRepairFilter
    @Binding var sortOption: RecordingSortOption
    @Binding var favoritesOnly: Bool
    @Binding var currentPage: Int
    @Binding var libraryCount: Int
    @Binding var isGroupedByChannel: Bool
    @Binding var selectedChannelGroup: String?
    var onOpenRecording: ((String, String, [String]) -> Void)? = nil
    var onOpenTasks: (() -> Void)? = nil

    private static let thumbnailCardMinimumWidth: CGFloat = 260
    private static let thumbnailCardSpacing: CGFloat = 14
    private static let thumbnailCardEstimatedHeight: CGFloat = 230
    private static let thumbnailPrewarmDebounceNanoseconds: UInt64 = 180_000_000
    private static let pageSize = 40
    private static let backgroundDiskRescanInterval: TimeInterval = 10 * 60
    private static let recordingsCacheDuration: TimeInterval = 5 * 60  // 5 minutes

    @State private var allRecordings: [RecordingLibraryItem] = []
    @State private var sortedRecordings: [RecordingLibraryItem] = []
    @State private var availableChannelFilters: [String] = []
    @State private var totalAllRecordingsBytes: Int64 = 0
    @State private var cachedVisibleRecordings: [RecordingLibraryItem] = []
    @State private var cachedPageRecordings: [RecordingLibraryItem] = []
    @State private var cachedChannelGroups: [RecordingChannelGroup<RecordingLibraryItem>] = []
    @State private var cachedPageChannelGroups: [RecordingChannelGroup<RecordingLibraryItem>] = []
    @State private var cachedVisibleBytes: Int64 = 0
    @State private var lastDiskRescanAt: Date?
    @State private var lastRecordingsRefreshAt: Date?
    @State private var cachedTotalPages: Int = 1
    @State private var pageCacheVersion: Int = 0
    @State private var scanError: String?
    @State private var refreshTimer: Timer?
    @State private var thumbnailPrewarmTask: Task<Void, Never>?
    @State private var thumbnailViewportSize: CGSize = .zero
    @State private var observedMediaDurationByPath: [String: Double] = [:]
    @State private var durationProbeTask: Task<Void, Never>?
    @State private var refreshRecordingsTask: Task<Void, Never>?
    @State private var isLoadingRecordings = true
    @State private var isSelectionMode = false
    @State private var isCombineSheetPresented = false
    @State private var isSplitGroupsSheetPresented = false
    @State private var combinePendingSplitGroupID: Int64?
    @State private var selectedRecordingPaths: Set<String> = []
    @State private var combinePendingPaths: [String] = []
    @State private var combineMoveOriginals = true
    @State private var combineError: String?
    @State private var isOptimizeSheetPresented = false
    @State private var optimizationPaths: [String] = []
    @State private var isBulkTrashConfirmationPresented = false
    @State private var isBulkActionErrorPresented = false
    @State private var bulkActionErrorMessage = ""

    private let gridColumns = [GridItem(.adaptive(minimum: Self.thumbnailCardMinimumWidth), spacing: Self.thumbnailCardSpacing)]

    private static let queryTrimSet = CharacterSet.whitespacesAndNewlines

    var body: some View {
        GeometryReader { geometry in
            let channelOptions = availableChannelFilters
            let counts = repairFilterCounts
            let visible = cachedVisibleRecordings
            let visibleBytes = cachedVisibleBytes
            let pages = cachedTotalPages
            let safePage = min(currentPage, pages - 1)
            let pageItems = cachedPageRecordings
            let showingCount = isGroupedByChannel && selectedChannelGroup == nil
                ? cachedPageChannelGroups.count
                : pageItems.count
            let pageTotalCount = isGroupedByChannel && selectedChannelGroup == nil
                ? cachedChannelGroups.count
                : visible.count

            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    FlowLayout(horizontalSpacing: 10, verticalSpacing: 8) {
                        TextField("Filter by filename or channel", text: $searchText)
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 240, idealWidth: 420, maxWidth: 560)

                        Picker("Sort", selection: $sortOption) {
                            ForEach(RecordingSortOption.allCases) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 120)

                        Toggle("Group by Channel", isOn: $isGroupedByChannel)
                            .toggleStyle(.switch)
                            .controlSize(.small)

                        Toggle(isOn: $favoritesOnly) {
                            Label("Favorites Only", systemImage: favoritesOnly ? "star.fill" : "star")
                        }
                        .toggleStyle(.button)

                        Picker("Channel", selection: $selectedChannelFilter) {
                            Text("All Channels").tag("All Channels")
                            ForEach(channelOptions, id: \.self) { channel in
                                Text(channel).tag(channel)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 170)

                        ChannelTagFilterMenu(
                            availableTags: availableTags,
                            selectedTags: $selectedTagFilters
                        )

                        HStack(spacing: 6) {
                            Button {
                                shiftDateFilter(byDays: -1)
                            } label: {
                                Image(systemName: "chevron.left")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            DatePicker(
                                "Date",
                                selection: $selectedDateFilter,
                                displayedComponents: .date
                            )
                            .datePickerStyle(.compact)
                            .labelsHidden()
                            .disabled(!isDateFilterEnabled)

                            Button(isDateFilterEnabled ? "Clear" : "Date") {
                                if isDateFilterEnabled {
                                    isDateFilterEnabled = false
                                } else {
                                    selectedDateFilter = Date()
                                    isDateFilterEnabled = true
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                shiftDateFilter(byDays: 1)
                            } label: {
                                Image(systemName: "chevron.right")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                    }
                    .controlSize(.small)

                    FlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                        ForEach(visibleRepairFilters(for: counts), id: \.label) { filter in
                            filterChip(filter, count: counts.count(for: filter))
                        }

                        if manager.isRecordingRepairScanActive {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Scanning")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                if let filename = manager.recordingRepairScanDetail, !filename.isEmpty {
                                    Text(filename)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }

                        Text("Size: \(formatByteCount(visibleBytes))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    FlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                        Button {
                            refreshRecordings(rescanFromDisk: true)
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise").frame(height: 22)
                        }
                        .buttonStyle(.bordered)

                        if isSelectionMode {
                            Text("\(selectedRecordingPaths.count) selected")
                                .font(.subheadline.weight(.semibold))

                            Button("Select Page") {
                                selectedRecordingPaths.formUnion(pageItems.map(\.path))
                            }
                            .buttonStyle(.bordered)

                            Button("Select All Visible") {
                                selectedRecordingPaths.formUnion(cachedVisibleRecordings.map(\.path))
                            }
                            .buttonStyle(.bordered)
                            .disabled(cachedVisibleRecordings.isEmpty)

                            Button {
                                combineSelected()
                            } label: {
                                Label("Combine Selected", systemImage: "rectangle.stack.badge.plus").frame(height: 22)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(selectedCombinePaths.count < 2)

                            Button {
                                optimizationPaths = selectedOptimizablePaths
                                isOptimizeSheetPresented = true
                            } label: {
                                Label("Optimize Selected", systemImage: "leaf.arrow.triangle.circlepath").frame(height: 22)
                            }
                            .buttonStyle(.bordered)
                            .disabled(selectedOptimizablePaths.isEmpty)

                            Button {
                                repairSelected()
                            } label: {
                                Label("Repair Selected", systemImage: "wrench.and.screwdriver").frame(height: 22)
                            }
                            .buttonStyle(.bordered)
                            .disabled(
                                selectedRepairablePaths.isEmpty
                                    || manager.isRepairingFlaggedRecordings
                            )

                            Button {
                                revealSelected()
                            } label: {
                                Label("Reveal", systemImage: "folder").frame(height: 22)
                            }
                            .buttonStyle(.bordered)
                            .disabled(selectedRevealablePaths.isEmpty)

                            Button(role: .destructive) {
                                isBulkTrashConfirmationPresented = true
                            } label: {
                                Label("Move To Trash", systemImage: "trash").frame(height: 22)
                            }
                            .buttonStyle(.bordered)
                            .disabled(selectedTrashablePaths.isEmpty)

                            Button("Done") {
                                exitSelectionMode()
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button {
                                if !isGroupedByChannel || selectedChannelGroup != nil {
                                    isSelectionMode = true
                                }
                            } label: {
                                Label("Select", systemImage: "checkmark.circle").frame(height: 22)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isGroupedByChannel && selectedChannelGroup == nil)
                        }

                        if !isSelectionMode {
                            Button {
                                isSplitGroupsSheetPresented = true
                            } label: {
                                Label("Combine Splits", systemImage: "arrow.triangle.merge").frame(height: 22)
                            }
                            .buttonStyle(.bordered)

                            Button {
                                optimizationPaths = optimizablePaths
                                isOptimizeSheetPresented = true
                            } label: {
                                Label("Optimize", systemImage: "leaf.arrow.triangle.circlepath").frame(height: 22)
                            }
                            .buttonStyle(.bordered)
                            .disabled(optimizablePaths.isEmpty)

                            Button {
                                manager.startRepairForFlaggedRecordings()
                            } label: {
                                Label(manager.isRepairingFlaggedRecordings ? "Repairing..." : "Repair Flagged", systemImage: "wrench.and.screwdriver").frame(height: 22)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(manager.isRepairingFlaggedRecordings || manager.recordingRepairSummary.needsRemux == 0)

                            Button {
                                searchText = ""
                                selectedChannelFilter = "All Channels"
                                selectedTagFilters.removeAll()
                                isDateFilterEnabled = false
                                selectedDateFilter = Date()
                                repairFilter = .all
                                sortOption = .newest
                                favoritesOnly = false
                                currentPage = 0
                                selectedChannelGroup = nil
                            } label: {
                                Label("Clear Filters", systemImage: "xmark.circle").frame(height: 22)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)

                if let scanError {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                            .foregroundColor(.orange)
                        Text("Could not scan recordings")
                            .font(.headline)
                        Text(scanError)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isLoadingRecordings && allRecordings.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Loading recordings...")
                            .font(.headline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visible.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "film.stack")
                            .font(.title2)
                            .foregroundColor(.secondary)
                        Text(allRecordings.isEmpty ? "No recordings found" : "No matching recordings")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        Text(allRecordings.isEmpty
                                ? "Recordings are loaded from the recording database"
                             : "Adjust the search text or filters")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        if isGroupedByChannel, let selectedChannelGroup {
                            HStack(spacing: 8) {
                                Button {
                                    exitSelectionMode()
                                    self.selectedChannelGroup = nil
                                    currentPage = 0
                                    recomputeVisibleCaches()
                                } label: {
                                    Label("All Channels", systemImage: "chevron.left")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Text(selectedChannelGroup)
                                    .font(.headline)

                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        }

                        ScrollView {
                            LazyVGrid(columns: gridColumns, spacing: Self.thumbnailCardSpacing) {
                                if isGroupedByChannel && selectedChannelGroup == nil {
                                    ForEach(cachedPageChannelGroups) { group in
                                        Button {
                                            selectedChannelGroup = group.channelName
                                            currentPage = 0
                                            recomputeVisibleCaches()
                                        } label: {
                                            RecordingChannelGroupCard(group: group)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                } else {
                                    ForEach(pageItems) { item in
                                        let isSelected = selectedRecordingPaths.contains(item.path)
                                        Button {
                                            if isSelectionMode {
                                                toggleRecordingSelection(for: item.path)
                                            } else {
                                                let contextPaths = cachedVisibleRecordings
                                                    .map(\.path)
                                                onOpenRecording?(item.path, item.channelName, contextPaths)
                                            }
                                        } label: {
                                            ZStack(alignment: .topTrailing) {
                                                RecordingLibraryCardView(
                                                    item: item,
                                                    hasDurationMismatch: hasDurationMismatch(item),
                                                    repairState: manager.recordingRepairState(
                                                        for: item.path,
                                                        fileExtension: item.fileExtension,
                                                        recordingStatus: item.recordingStatus
                                                    ),
                                                    onRetryRepair: {
                                                        manager.retryFailedRepair(path: item.path)
                                                    },
                                                    onToggleFavorite: {
                                                        Task {
                                                            guard await manager.setRecordingFavorite(
                                                                path: item.path,
                                                                isFavorite: !item.isFavorite
                                                            ) else { return }
                                                            updateRecordingFavorite(
                                                                path: item.path,
                                                                isFavorite: !item.isFavorite
                                                            )
                                                        }
                                                    }
                                                )

                                                if isSelectionMode {
                                                    Circle()
                                                        .fill(isSelected ? Color.accentColor : Color.black.opacity(0.35))
                                                        .frame(width: 26, height: 26)
                                                        .overlay(
                                                            Image(systemName: isSelected ? "checkmark" : "plus")
                                                                .font(.system(size: 12, weight: .bold))
                                                                .foregroundColor(.white)
                                                        )
                                                        .padding(10)
                                                }
                                            }
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        if pages > 1 {
                            Divider()
                            HStack(spacing: 12) {
                                Button {
                                    currentPage = max(0, currentPage - 1)
                                } label: {
                                    Image(systemName: "chevron.left")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(currentPage == 0)

                                Text("Page \(safePage + 1) of \(pages)  ·  Showing \(showingCount) of \(pageTotalCount)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)

                                Button {
                                    currentPage = min(pages - 1, currentPage + 1)
                                } label: {
                                    Image(systemName: "chevron.right")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(currentPage >= pages - 1)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        }
                    }
                }
            }
            .onAppear {
                updateThumbnailViewportSize(geometry.size)
            }
            .onChange(of: geometry.size) { _, newSize in
                updateThumbnailViewportSize(newSize)
            }
        }
        .onAppear {
            manager.ensureRecordingRepairMaintenanceRunning()
            refreshRecordingsIfNeeded()
            startRefreshTimer()
        }
        .onDisappear {
            refreshTimer?.invalidate()
            refreshTimer = nil
            refreshRecordingsTask?.cancel()
            refreshRecordingsTask = nil
            thumbnailPrewarmTask?.cancel()
            thumbnailPrewarmTask = nil
            durationProbeTask?.cancel()
            durationProbeTask = nil
        }
        .sheet(isPresented: $isCombineSheetPresented) {
            combineConfirmationSheet
        }
        .sheet(isPresented: $isSplitGroupsSheetPresented) {
            SplitGroupsSheet(
                manager: manager,
                visiblePaths: Set(cachedVisibleRecordings.map(\.path)),
                scopeDescription: splitSuggestionScopeDescription(visibleCount: cachedVisibleRecordings.count)
            ) { group in
                startCombineForSplitGroup(group)
            }
        }
        .sheet(isPresented: $isOptimizeSheetPresented) {
            RecordingOptimizationSheet(paths: optimizationPaths) { options in
                let paths = optimizationPaths
                onOpenTasks?()
                Task {
                    await manager.optimizeRecordings(paths: paths, options: options)
                    await MainActor.run {
                        loadAllRecordingsFromDatabase()
                    }
                }
            }
        }
        .confirmationDialog(
            "Move \(selectedTrashablePaths.count) Recording\(selectedTrashablePaths.count == 1 ? "" : "s") to Trash?",
            isPresented: $isBulkTrashConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Move To Trash", role: .destructive) {
                moveSelectedToTrash()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The selected files will be moved to the macOS Trash and removed from the active recording library.")
        }
        .alert("Some Recordings Could Not Be Updated", isPresented: $isBulkActionErrorPresented) {
            Button("OK") {}
        } message: {
            Text(bulkActionErrorMessage)
        }
        .onChange(of: repairFilter) { _, _ in
            currentPage = 0
            selectedChannelGroup = nil
            exitSelectionMode()
            recomputeVisibleCaches()
        }
        .onChange(of: selectedChannelFilter) { _, _ in
            currentPage = 0
            selectedChannelGroup = nil
            exitSelectionMode()
            recomputeVisibleCaches()
        }
        .onChange(of: selectedTagFilters) { _, _ in
            currentPage = 0
            selectedChannelGroup = nil
            exitSelectionMode()
            recomputeVisibleCaches()
        }
        .onChange(of: favoritesOnly) { _, _ in
            currentPage = 0
            selectedChannelGroup = nil
            exitSelectionMode()
            recomputeVisibleCaches()
        }
        .onChange(of: searchText) { _, _ in
            currentPage = 0
            selectedChannelGroup = nil
            exitSelectionMode()
            recomputeVisibleCaches()
        }
        .onChange(of: isDateFilterEnabled) { _, _ in
            currentPage = 0
            selectedChannelGroup = nil
            exitSelectionMode()
            recomputeVisibleCaches()
        }
        .onChange(of: selectedDateFilter) { _, _ in
            if isDateFilterEnabled {
                currentPage = 0
                selectedChannelGroup = nil
                exitSelectionMode()
                recomputeVisibleCaches()
            }
        }
        .onChange(of: sortOption) { _, _ in
            applySortOption()
            currentPage = 0
        }
        .onChange(of: isGroupedByChannel) { _, _ in
            selectedChannelGroup = nil
            exitSelectionMode()
            currentPage = 0
            recomputeVisibleCaches()
        }
        .onChange(of: currentPage) { _, _ in
            recomputeVisibleCaches()
        }
        .onChange(of: manager.recordingRepairSummary) { _, _ in
            if repairFilter != .all {
                recomputeVisibleCaches()
            }
        }
        .onChange(of: refreshGeneration) { _, _ in
            refreshRecordings()
        }
        .onChange(of: pageCacheVersion) { _, _ in
            scheduleThumbnailPrewarm(debounceNanoseconds: Self.thumbnailPrewarmDebounceNanoseconds)
        }
    }

    private func toggleRecordingSelection(for path: String) {
        if selectedRecordingPaths.contains(path) {
            selectedRecordingPaths.remove(path)
        } else {
            selectedRecordingPaths.insert(path)
        }
    }

    private func exitSelectionMode() {
        selectedRecordingPaths.removeAll()
        isSelectionMode = false
    }

    private var optimizablePaths: [String] {
        cachedVisibleRecordings
            .filter {
                $0.isPreviewable
                    && !$0.isMissing
                    && $0.recordingStatus == "completed"
            }
            .map(\.path)
    }

    private var selectedRecordings: [RecordingLibraryItem] {
        cachedVisibleRecordings.filter { selectedRecordingPaths.contains($0.path) }
    }

    private var selectedCombinePaths: [String] {
        selectedRecordings
            .filter { $0.isPreviewable && !$0.isInProgress && $0.recordingStatus != "finalizing" }
            .map(\.path)
    }

    private var selectedOptimizablePaths: [String] {
        selectedRecordings
            .filter {
                $0.isPreviewable
                    && !$0.isMissing
                    && $0.recordingStatus == "completed"
            }
            .map(\.path)
    }

    private var selectedRepairablePaths: [String] {
        selectedRecordings
            .filter {
                $0.isPreviewable
                    && !$0.isInProgress
                    && $0.recordingStatus != "finalizing"
                    && $0.fileExtension.lowercased() == "mp4"
            }
            .map(\.path)
    }

    private var selectedRevealablePaths: [String] {
        selectedRecordings.filter(\.isPreviewable).map(\.path)
    }

    private var selectedTrashablePaths: [String] {
        selectedRecordings
            .filter { !$0.isInProgress && $0.recordingStatus != "finalizing" }
            .map(\.path)
    }

    private func combineSelected() {
        let selectedPaths = orderedCombinePaths(selectedCombinePaths)
        guard selectedPaths.count >= 2 else {
            exitSelectionMode()
            return
        }

        combinePendingPaths = selectedPaths
        combinePendingSplitGroupID = nil
        combineMoveOriginals = true
        combineError = nil
        isCombineSheetPresented = true
    }

    private func revealSelected() {
        let urls = selectedRevealablePaths.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    private func repairSelected() {
        let paths = selectedRepairablePaths
        guard !paths.isEmpty else { return }
        onOpenTasks?()
        Task {
            let failures = await manager.repairRecordings(paths: paths)
            await MainActor.run {
                if failures.isEmpty {
                    loadAllRecordingsFromDatabase()
                } else {
                    presentBulkActionFailures(failures)
                }
            }
        }
    }

    private func moveSelectedToTrash() {
        let paths = selectedTrashablePaths
        guard !paths.isEmpty else { return }
        Task {
            let result = await manager.moveRecordingsToTrash(paths: paths)
            await MainActor.run {
                selectedRecordingPaths.subtract(Set(result.movedPaths))
                loadAllRecordingsFromDatabase()
                presentBulkActionFailures(result.failures)
            }
        }
    }

    private func presentBulkActionFailures(_ failures: [String: String]) {
        guard !failures.isEmpty else { return }
        bulkActionErrorMessage = failures
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { "\(URL(fileURLWithPath: $0.key).lastPathComponent): \($0.value)" }
            .joined(separator: "\n")
        isBulkActionErrorPresented = true
    }

    private func splitSuggestionScopeDescription(visibleCount: Int) -> String {
        var scope = "Suggestions from \(visibleCount) currently visible recordings"
        if selectedChannelFilter != "All Channels" {
            scope += " for \(selectedChannelFilter)"
        } else if let selectedChannelGroup {
            scope += " for \(selectedChannelGroup)"
        }
        if !searchText.trimmingCharacters(in: Self.queryTrimSet).isEmpty {
            scope += " matching the current search"
        }
        return scope + "."
    }

    private func startCombineForSplitGroup(_ group: SplitRecordingGroup) {
        selectedRecordingPaths.removeAll()
        combinePendingPaths = group.paths
        combinePendingSplitGroupID = group.id
        combineMoveOriginals = true
        combineError = nil
        Task {
            // Wait for the split groups sheet to finish dismissing before presenting the combine sheet.
            try? await Task.sleep(nanoseconds: 400_000_000)
            isCombineSheetPresented = true
        }
    }

    private func orderedCombinePaths(_ paths: [String]) -> [String] {
        let items = paths.map { path -> (path: String, date: Date) in
            if let item = sortedRecordings.first(where: { $0.path == path }) {
                let date = item.startedAt ?? item.endedAt ?? item.modifiedAt
                return (path: path, date: date)
            }

            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            let fallback = (attrs?[.modificationDate] as? Date) ?? Date.distantPast
            return (path: path, date: fallback)
        }

        return items.sorted { $0.date < $1.date }.map(\.path)
    }

    private func executeCombineFromSheet() {
        let paths = combinePendingPaths
        guard paths.count >= 2 else { return }

        combineError = nil
        let moveOriginals = combineMoveOriginals
        isCombineSheetPresented = false
        exitSelectionMode()
        combinePendingPaths.removeAll()
        onOpenTasks?()

        Task {
            do {
                _ = try await manager.combineRecordings(
                    paths: paths,
                    outputPath: nil,
                    keepOriginals: true,
                    moveOriginalsToTrash: moveOriginals
                )
                await MainActor.run {
                    selectedRecordingPaths.removeAll()
                    combinePendingPaths.removeAll()
                    isCombineSheetPresented = false
                    loadAllRecordingsFromDatabase()
                }
                if let groupID = combinePendingSplitGroupID {
                    await manager.clearSplitGroup(groupID: groupID)
                    await MainActor.run { combinePendingSplitGroupID = nil }
                }
            } catch {
                await MainActor.run {
                    combineError = error.localizedDescription
                    isSelectionMode = false
                    combinePendingPaths.removeAll()
                    selectedRecordingPaths.removeAll()
                    isCombineSheetPresented = true
                }
            }
        }
    }

    @ViewBuilder
    private var combineConfirmationSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Combine recordings")
                    .font(.headline)
                Spacer()
                Button("Cancel") {
                    isCombineSheetPresented = false
                    exitSelectionMode()
                }
                .buttonStyle(.bordered)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Order: oldest → newest")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if let newest = combinePendingPaths.compactMap({ path -> Date? in
                    if let item = sortedRecordings.first(where: { $0.path == path }) {
                        return item.endedAt ?? item.startedAt ?? item.modifiedAt
                    }
                    let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                    return attrs?[.modificationDate] as? Date
                }).max() {
                    Text("Creation date: \(Self.formatLocalDate(newest))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                    ForEach(combinePendingPaths, id: \.self) { path in
                        HStack(alignment: .center, spacing: 8) {
                            Image(systemName: "film.fill")
                                .foregroundColor(.secondary)
                            Text(URL(fileURLWithPath: path).lastPathComponent)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            if let date = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) {
                                Text(Self.formatLocalDate(date))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }

            Toggle("Move original videos to Trash after combining", isOn: $combineMoveOriginals)
                .font(.caption)

            if let combineError, !combineError.isEmpty {
                Text(combineError)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            HStack {
                Spacer()
                Button("Combine") {
                    executeCombineFromSheet()
                }
                .buttonStyle(.borderedProminent)
                .disabled(combinePendingPaths.count < 2)
            }
        }
        .frame(width: 500)
        .padding(24)
    }

    private static func formatLocalDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private var repairFilterCounts: RecordingRepairFilterCounts {
        // Derive counts from the currently scoped set (channel/date/search), then
        // split by repair state so chips stay in sync while browsing by date.
        var counts = RecordingRepairFilterCounts()
        let scopedItems = recordingsScopedByNonRepairFilters
        counts.all = scopedItems.count
        for item in scopedItems {
            if item.isMissing {
                counts.missing += 1
                continue
            }

            if hasDurationMismatch(item) {
                counts.durationMismatch += 1
            }
            let state = manager.recordingRepairState(
                for: item.path,
                fileExtension: item.fileExtension,
                recordingStatus: item.recordingStatus
            )
            switch state {
            case .pendingScan:  counts.pendingScan += 1
            case .scanning:     counts.scanning += 1
            case .good:         counts.good += 1
            case .needsRemux:   counts.needsRemux += 1
            case .queued:       counts.queued += 1
            case .remuxing:     counts.remuxing += 1
            case .repaired:     counts.repaired += 1
            case .failed:       counts.failed += 1
            case .unsupported:  counts.unsupported += 1
            }
        }
        return counts
    }

    private var recordingsScopedByNonRepairFilters: [RecordingLibraryItem] {
        let query = searchText.trimmingCharacters(in: Self.queryTrimSet)
        let needsChannelFilter = selectedChannelFilter != "All Channels"
        let needsTagFilter = !selectedTagFilters.isEmpty
        let needsDateFilter = isDateFilterEnabled
        let needsQuery = !query.isEmpty

        if !needsChannelFilter && !needsTagFilter && !needsDateFilter && !needsQuery && !favoritesOnly {
            return sortedRecordings
        }

        let calendar = Calendar.current

        return sortedRecordings.filter { item in
            if needsChannelFilter && item.channelName != selectedChannelFilter {
                return false
            }

            if favoritesOnly && !item.isFavorite {
                return false
            }

            if needsTagFilter && !matchesSelectedTags(item) {
                return false
            }

            if needsDateFilter {
                let itemDate = item.startedAt ?? item.modifiedAt
                if !calendar.isDate(itemDate, inSameDayAs: selectedDateFilter) {
                    return false
                }
            }

            if needsQuery {
                return matchesRecordingSearch(item, query: query)
            }

            return true
        }
    }

    private func buildVisibleRecordings() -> [RecordingLibraryItem] {
        let query = searchText.trimmingCharacters(in: Self.queryTrimSet)
        let needsChannelFilter = selectedChannelFilter != "All Channels"
        let needsTagFilter = !selectedTagFilters.isEmpty
        let needsDateFilter = isDateFilterEnabled
        let needsRepairFilter = repairFilter != .all
        let needsQuery = !query.isEmpty

        if !needsChannelFilter && !needsTagFilter && !needsDateFilter && !needsRepairFilter && !needsQuery && !favoritesOnly {
            return sortedRecordings
        }

        let calendar = Calendar.current

        return sortedRecordings.filter { item in
            if needsChannelFilter && item.channelName != selectedChannelFilter {
                return false
            }

            if favoritesOnly && !item.isFavorite {
                return false
            }

            if needsTagFilter && !matchesSelectedTags(item) {
                return false
            }

            if needsDateFilter {
                let itemDate = item.startedAt ?? item.modifiedAt
                if !calendar.isDate(itemDate, inSameDayAs: selectedDateFilter) {
                    return false
                }
            }

            if needsRepairFilter {
                if repairFilter == .missing {
                    return item.isMissing
                }

                if item.isMissing {
                    return false
                }

                if repairFilter == .durationMismatch {
                    if !hasDurationMismatch(item) {
                        return false
                    }
                } else {
                    let state = manager.recordingRepairState(
                        for: item.path,
                        fileExtension: item.fileExtension,
                        recordingStatus: item.recordingStatus
                    )
                    if !repairFilter.matches(state) {
                        return false
                    }
                }
            }

            if needsQuery {
                return matchesRecordingSearch(item, query: query)
            }

            return true
        }
    }

    private var availableTags: [String] {
        Set(channelInfos.flatMap { $0.bioMetadata?.tags ?? [] }).sorted()
    }

    private var tagsByChannel: [String: [String]] {
        Dictionary(
            uniqueKeysWithValues: channelInfos.map { ($0.username.lowercased(), $0.bioMetadata?.tags ?? []) }
        )
    }

    private func matchesSelectedTags(_ item: RecordingLibraryItem) -> Bool {
        guard !selectedTagFilters.isEmpty else { return true }
        let tags = Set((tagsByChannel[item.channelName.lowercased()] ?? []).map { $0.lowercased() })
        return !tags.isDisjoint(with: selectedTagFilters.map { $0.lowercased() })
    }

    private func matchesRecordingSearch(_ item: RecordingLibraryItem, query: String) -> Bool {
        let normalizedQuery = query.hasPrefix("#") ? String(query.dropFirst()) : query
        return item.filename.localizedCaseInsensitiveContains(query)
            || item.channelName.localizedCaseInsensitiveContains(query)
            || (!normalizedQuery.isEmpty && (tagsByChannel[item.channelName.lowercased()] ?? []).contains {
                $0.localizedCaseInsensitiveContains(normalizedQuery)
            })
    }

    static func shouldScheduleBackgroundDiskRescan(hasCachedEntries: Bool, lastDiskRescanAt: Date?, now: Date, force: Bool) -> Bool {
        if force {
            return true
        }

        if !hasCachedEntries {
            return lastDiskRescanAt == nil
        }

        guard let lastDiskRescanAt else {
            return true
        }

        return now.timeIntervalSince(lastDiskRescanAt) >= Self.backgroundDiskRescanInterval
    }

    private func startRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 20.0, repeats: true) { _ in
            refreshRecordings()
        }
    }

    private func refreshRecordings(rescanFromDisk: Bool = false) {
        // Public refresh method - used by manual refresh button and timer
        // Rescan parameter is ignored; all disk scans now run purely in background
        scheduleBackgroundRecordingsEnrichment()
    }

    private func refreshRecordingsIfNeeded() {
        // Load all known recordings immediately without blocking on scans
        loadAllRecordingsFromDatabase()
        
        // Schedule background work to enrich data and discover new recordings
        scheduleBackgroundRecordingsEnrichment()
    }

    /// Loads all known recordings from database and displays them immediately.
    /// This never blocks on disk scans.
    private func loadAllRecordingsFromDatabase() {
        Task {
            do {
                let entries = try await withTimeout(seconds: 5, step: "loading recording database entries") {
                    await manager.getRecordingLibraryEntries(includeMissing: true)
                }

                let activeChannelNames = Set(channelInfos.map { $0.username.lowercased() })
                let recordings = await Task.detached(priority: .utility) {
                    // Map all entries with empty thumbnails/finalization - they'll be populated in background
                    Self.mapRecordingEntries(
                        entries,
                        activeChannelNames: activeChannelNames,
                        activeChannelThumbnails: [:],
                        activelyFinalizingPaths: []
                    )
                }.value

                if Task.isCancelled { return }

                await MainActor.run {
                    allRecordings = recordings
                    libraryCount = recordings.count
                    totalAllRecordingsBytes = recordings.reduce(0) { $0 + $1.sizeBytes }
                    availableChannelFilters = Array(Set(recordings.map { $0.channelName }))
                        .sorted { $0.lowercased() < $1.lowercased() }
                    applySortOption()
                    scanError = nil
                    lastRecordingsRefreshAt = Date()
                    isLoadingRecordings = false
                    
                    // Immediately schedule thumbnail loading now that we have data
                    scheduleThumbnailPrewarm(debounceNanoseconds: 0)
                }
            } catch {
                // Log silently - we'll keep whatever was cached before
                print("Failed to load recordings from database: \(error)")
                await MainActor.run {
                    isLoadingRecordings = false
                }
            }
        }
    }

    /// Runs background tasks to enrich recording data and discover new files.
    /// Does not block the UI - updates happen incrementally.
    private func scheduleBackgroundRecordingsEnrichment() {
        refreshRecordingsTask?.cancel()

        refreshRecordingsTask = Task {
            // Determine if a disk scan is needed (deferred to true background)
            let shouldRescan = Self.shouldScheduleBackgroundDiskRescan(
                hasCachedEntries: !allRecordings.isEmpty,
                lastDiskRescanAt: lastDiskRescanAt,
                now: Date(),
                force: false
            )

            // Schedule recording repair maintenance (scans for new MP4s, etc.)
            manager.ensureRecordingRepairMaintenanceRunning()

            // Do disk rescan in background without blocking - results update counts
            if shouldRescan {
                await manager.rescanRecordingLibraryFromDisk()
                await MainActor.run {
                    lastDiskRescanAt = Date()
                }
                
                // After scan completes, reload to show any newly discovered recordings
                do {
                    let entries = try await withTimeout(seconds: 20, step: "loading updated recording entries") {
                        await manager.getRecordingLibraryEntries(includeMissing: true)
                    }
                    let activelyFinalizingPaths = try await withTimeout(seconds: 20, step: "loading finalization state") {
                        await manager.getActivelyFinalizingPaths()
                    }
                    let activeChannelThumbnails = try await withTimeout(seconds: 20, step: "loading thumbnails") {
                        await loadActiveChannelThumbnails(entries: entries)
                    }

                    let activeChannelNames = Set(channelInfos.map { $0.username.lowercased() })
                    let recordings = await Task.detached(priority: .utility) {
                        Self.mapRecordingEntries(
                            entries,
                            activeChannelNames: activeChannelNames,
                            activeChannelThumbnails: activeChannelThumbnails,
                            activelyFinalizingPaths: activelyFinalizingPaths
                        )
                    }.value

                    if !Task.isCancelled {
                        await MainActor.run {
                            allRecordings = recordings
                            libraryCount = recordings.count
                            totalAllRecordingsBytes = recordings.reduce(0) { $0 + $1.sizeBytes }
                            availableChannelFilters = Array(Set(recordings.map { $0.channelName }))
                                .sorted { $0.lowercased() < $1.lowercased() }
                            applySortOption()

                            let validPaths = Set(recordings.map(\.path))
                            observedMediaDurationByPath = observedMediaDurationByPath.filter { validPaths.contains($0.key) }
                            for item in recordings {
                                if let mediaDuration = item.mediaDurationSeconds, mediaDuration > 0 {
                                    observedMediaDurationByPath[item.path] = mediaDuration
                                }
                            }

                            scheduleMediaDurationProbes(for: recordings)

                            let hasImplicitPendingMP4 = recordings.contains { item in
                                item.fileExtension.lowercased() == "mp4"
                                    && !manager.hasExplicitRecordingRepairState(for: item.path)
                            }
                            if hasImplicitPendingMP4 {
                                manager.ensureRecordingRepairMaintenanceRunning()
                            }

                            if selectedChannelFilter != "All Channels",
                               !availableChannelFilters.contains(selectedChannelFilter) {
                                selectedChannelFilter = "All Channels"
                            }
                            scheduleThumbnailPrewarm(debounceNanoseconds: 0)
                        }
                    }
                } catch {
                    // Log silently - the cached data is still valid
                    print("Failed to load updated recordings: \(error)")
                }
            } else {
                // No rescan needed, just load thumbnails and finalization for current entries
                do {
                    let entries = try await withTimeout(seconds: 20, step: "loading thumbnails") {
                        await manager.getRecordingLibraryEntries(includeMissing: true)
                    }
                    let activelyFinalizingPaths = try await withTimeout(seconds: 20, step: "loading finalization state") {
                        await manager.getActivelyFinalizingPaths()
                    }
                    let activeChannelThumbnails = try await withTimeout(seconds: 20, step: "loading thumbnails") {
                        await loadActiveChannelThumbnails(entries: entries)
                    }

                    let activeChannelNames = Set(channelInfos.map { $0.username.lowercased() })
                    let recordings = await Task.detached(priority: .utility) {
                        Self.mapRecordingEntries(
                            entries,
                            activeChannelNames: activeChannelNames,
                            activeChannelThumbnails: activeChannelThumbnails,
                            activelyFinalizingPaths: activelyFinalizingPaths
                        )
                    }.value

                    if !Task.isCancelled {
                        await MainActor.run {
                            allRecordings = recordings
                            libraryCount = recordings.count
                            availableChannelFilters = Array(Set(recordings.map { $0.channelName }))
                                .sorted { $0.lowercased() < $1.lowercased() }
                            applySortOption()
                            scheduleThumbnailPrewarm(debounceNanoseconds: 0)
                        }
                    }
                } catch {
                    // Log silently
                    print("Failed to load recording thumbnails: \(error)")
                }
            }
        }
    }

    private func withTimeout<T>(
        seconds: TimeInterval,
        step: String,
        operation: @escaping @Sendable () async -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                await operation()
            }

            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw RefreshTimeoutError.timedOut(step)
            }

            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw RefreshTimeoutError.timedOut(step)
            }
            return first
        }
    }

    private func applySortOption() {
        var sorted = allRecordings

        switch sortOption {
        case .newest:
            sorted.sort { $0.modifiedAt > $1.modifiedAt }
        case .oldest:
            sorted.sort { $0.modifiedAt < $1.modifiedAt }
        case .largest:
            sorted.sort { $0.sizeBytes > $1.sizeBytes }
        case .smallest:
            sorted.sort { $0.sizeBytes < $1.sizeBytes }
        case .filename:
            sorted.sort { $0.filename.lowercased() < $1.filename.lowercased() }
        case .channelAZ:
            sorted.sort {
                $0.channelName.localizedCaseInsensitiveCompare($1.channelName) == .orderedAscending ? true :
                ($0.channelName.localizedCaseInsensitiveCompare($1.channelName) == .orderedSame ? $0.filename.lowercased() < $1.filename.lowercased() : false)
            }
        case .channelZA:
            sorted.sort {
                $0.channelName.localizedCaseInsensitiveCompare($1.channelName) == .orderedDescending ? true :
                ($0.channelName.localizedCaseInsensitiveCompare($1.channelName) == .orderedSame ? $0.filename.lowercased() < $1.filename.lowercased() : false)
            }
        }

        sortedRecordings = sorted
        recomputeVisibleCaches()
    }

    private func updateRecordingFavorite(path: String, isFavorite: Bool) {
        allRecordings = allRecordings.map {
            $0.path == path ? $0.settingFavorite(isFavorite) : $0
        }
        sortedRecordings = sortedRecordings.map {
            $0.path == path ? $0.settingFavorite(isFavorite) : $0
        }
        recomputeVisibleCaches()
    }

    private nonisolated static func shouldUseChannelThumbnail(_ entry: RecordingLedgerEntry) -> Bool {
        entry.isActive
            || entry.isFinalizing
            || entry.status == "completed_invalid"
            || entry.status == "completed_with_remux_warning"
    }

    private func loadActiveChannelThumbnails(entries: [RecordingLedgerEntry]) async -> [String: String] {
        let activeUsernames = Set(entries.filter(Self.shouldUseChannelThumbnail).map(\.channelUsername))
        var activeChannelThumbnails: [String: String] = [:]
        activeChannelThumbnails.reserveCapacity(activeUsernames.count)

        for username in activeUsernames {
            if let thumbnailPath = await manager.getChannelThumbnailPath(username: username) {
                activeChannelThumbnails[username] = thumbnailPath
            }
        }

        return activeChannelThumbnails
    }

    private func scheduleThumbnailPrewarm(debounceNanoseconds: UInt64) {
        thumbnailPrewarmTask?.cancel()

        // Only prewarm thumbnails for the current page to stay lean.
        let prioritizedCount = prioritizedThumbnailCount(for: thumbnailViewportSize)
        let prioritizedItems = Array(cachedPageRecordings.prefix(prioritizedCount))
        let backgroundItems = Array(cachedPageRecordings.dropFirst(prioritizedCount))

        guard !prioritizedItems.isEmpty || !backgroundItems.isEmpty else {
            thumbnailPrewarmTask = nil
            return
        }

        thumbnailPrewarmTask = Task(priority: .userInitiated) {
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
                if Task.isCancelled { return }
            }

            await RecordingThumbnailStore.shared.prewarm(items: prioritizedItems)
            if Task.isCancelled { return }

            await Task.yield()
            await RecordingThumbnailStore.shared.prewarm(items: backgroundItems)
        }
    }

    private func prioritizedThumbnailCount(for viewportSize: CGSize) -> Int {
        let usableWidth = max(viewportSize.width - 32, Self.thumbnailCardMinimumWidth)
        let columns = max(1, Int((usableWidth + Self.thumbnailCardSpacing) / (Self.thumbnailCardMinimumWidth + Self.thumbnailCardSpacing)))

        let usableHeight = max(viewportSize.height - 120, Self.thumbnailCardEstimatedHeight)
        let visibleRows = max(1, Int(ceil((usableHeight + Self.thumbnailCardSpacing) / (Self.thumbnailCardEstimatedHeight + Self.thumbnailCardSpacing))))

        return max(columns * (visibleRows + 1), columns)
    }

    private func updateThumbnailViewportSize(_ newSize: CGSize) {
        guard abs(newSize.width - thumbnailViewportSize.width) > 8 || abs(newSize.height - thumbnailViewportSize.height) > 8 else {
            return
        }

        thumbnailViewportSize = newSize
        scheduleThumbnailPrewarm(debounceNanoseconds: Self.thumbnailPrewarmDebounceNanoseconds)
    }

    private nonisolated static func mapRecordingEntries(
        _ entries: [RecordingLedgerEntry],
        activeChannelNames: Set<String>,
        activeChannelThumbnails: [String: String],
        activelyFinalizingPaths: Set<String>
    ) -> [RecordingLibraryItem] {
        let fileManager = FileManager.default

        return entries.compactMap { entry in
            let finalPath = (entry.path as NSString).expandingTildeInPath
            let fileURL = URL(fileURLWithPath: finalPath)
            let finalExists = fileManager.fileExists(atPath: finalPath)

            let workingPath = entry.workingFilePath.map { ($0 as NSString).expandingTildeInPath }
            let workingExists = workingPath.map { fileManager.fileExists(atPath: $0) } ?? false
            let isActivelyFinalizing = entry.isFinalizing && activelyFinalizingPaths.contains(finalPath)
            let isMissing = !entry.isActive && !entry.isFinalizing && !finalExists && !workingExists
            let shouldUseChannelThumbnail = Self.shouldUseChannelThumbnail(entry)
            // Active recordings use channel thumbnails; their working file is still open.
            // Finalizing recordings don't generate thumbnails to avoid blocking the UI during remux.
            // Once finalization completes, thumbnails will be generated normally.
            let thumbnailSourcePath: String?
            if shouldUseChannelThumbnail {
                thumbnailSourcePath = nil
            } else {
                thumbnailSourcePath = finalExists ? finalPath : (workingExists ? workingPath : nil)
            }

            return RecordingLibraryItem(
                path: finalPath,
                filename: fileURL.lastPathComponent,
                channelName: entry.channelUsername,
                isChannelActive: activeChannelNames.contains(entry.channelUsername.lowercased()),
                isFavorite: entry.isFavorite,
                recordingStatus: entry.status,
                fileExtension: entry.fileExtension,
                sizeBytes: entry.fileSizeBytes,
                durationSeconds: entry.durationSeconds,
                mediaDurationSeconds: entry.mediaDurationSeconds,
                mediaDurationCheckedAt: entry.mediaDurationCheckedAt,
                startedAt: entry.startedAt,
                endedAt: entry.endedAt,
                modifiedAt: entry.modifiedAt,
                thumbnailSourcePath: thumbnailSourcePath,
                channelThumbnailPath: shouldUseChannelThumbnail ? activeChannelThumbnails[entry.channelUsername] : nil,
                isInProgress: shouldUseChannelThumbnail,
                isActivelyFinalizing: isActivelyFinalizing,
                isMissing: isMissing,
                isPreviewable: finalExists,
                isOpenable: finalExists || workingExists
            )
        }
    }

    private func recomputeVisibleCaches() {
        let visible = buildVisibleRecordings()
        cachedVisibleRecordings = visible

        if selectedChannelFilter == "All Channels"
            && !isDateFilterEnabled
            && !favoritesOnly
            && repairFilter == .all
            && searchText.trimmingCharacters(in: Self.queryTrimSet).isEmpty {
            cachedVisibleBytes = totalAllRecordingsBytes
        } else {
            cachedVisibleBytes = visible.reduce(0) { $0 + $1.sizeBytes }
        }

        if isGroupedByChannel && selectedChannelGroup == nil {
            let groups = RecordingChannelGrouping.groups(
                from: visible,
                channelName: \.channelName
            )
            cachedChannelGroups = RecordingChannelGrouping.sorted(
                groups,
                sortOption: sortOption,
                channelName: \.channelName,
                modifiedAt: \.modifiedAt,
                sizeBytes: \.sizeBytes
            )

            let totalPages = max(1, Int(ceil(Double(cachedChannelGroups.count) / Double(Self.pageSize))))
            cachedTotalPages = totalPages
            if currentPage >= totalPages {
                currentPage = max(totalPages - 1, 0)
            }

            let safePage = min(currentPage, totalPages - 1)
            let start = safePage * Self.pageSize
            let end = min(start + Self.pageSize, cachedChannelGroups.count)
            cachedPageChannelGroups = start < end
                ? Array(cachedChannelGroups[start..<end])
                : []
            cachedPageRecordings = []
            pageCacheVersion &+= 1
            return
        }

        if isGroupedByChannel, let selectedChannelGroup {
            let selectedItems = visible.filter { $0.channelName == selectedChannelGroup }
            cachedVisibleRecordings = selectedItems
            let totalPages = max(1, Int(ceil(Double(selectedItems.count) / Double(Self.pageSize))))
            cachedTotalPages = totalPages
            if currentPage >= totalPages {
                currentPage = max(totalPages - 1, 0)
            }

            let safePage = min(currentPage, totalPages - 1)
            let start = safePage * Self.pageSize
            let end = min(start + Self.pageSize, selectedItems.count)
            cachedPageRecordings = start < end ? Array(selectedItems[start..<end]) : []
            pageCacheVersion &+= 1
            return
        }

        let totalPages = max(1, Int(ceil(Double(visible.count) / Double(Self.pageSize))))
        cachedTotalPages = totalPages

        if currentPage >= totalPages {
            currentPage = max(totalPages - 1, 0)
        }

        let safePage = min(currentPage, totalPages - 1)
        let start = safePage * Self.pageSize
        let end = min(start + Self.pageSize, visible.count)
        if start < end {
            cachedPageRecordings = Array(visible[start..<end])
        } else {
            cachedPageRecordings = []
        }
        pageCacheVersion &+= 1
    }

    private func hasDurationMismatch(_ item: RecordingLibraryItem) -> Bool {
        if item.recordingStatus.lowercased().contains("backfill") {
            return false
        }

        guard let observedMediaDuration = observedMediaDurationByPath[item.path] ?? item.mediaDurationSeconds,
              observedMediaDuration > 0,
              item.durationSeconds > 0 else {
            return false
        }

        return abs(observedMediaDuration - item.durationSeconds) > 5
    }

    private func scheduleMediaDurationProbes(for items: [RecordingLibraryItem]) {
        durationProbeTask?.cancel()

        let probePaths = items.compactMap { item -> String? in
            guard !item.isInProgress,
                  item.isPreviewable,
                  !item.recordingStatus.lowercased().contains("backfill"),
                  item.mediaDurationSeconds == nil,
                  observedMediaDurationByPath[item.path] == nil else {
                return nil
            }
            return item.path
        }

        guard !probePaths.isEmpty else {
            return
        }

        durationProbeTask = Task(priority: .utility) {
            var pendingUpdates: [String: Double] = [:]

            for path in probePaths {
                if Task.isCancelled { return }

                if let duration = await probeMediaDurationSeconds(path: path) {
                    pendingUpdates[path] = duration
                    await manager.updateRecordingMediaDuration(path: path, mediaDurationSeconds: duration)
                }

                if pendingUpdates.count >= 20 {
                    let batch = pendingUpdates
                    pendingUpdates.removeAll(keepingCapacity: true)
                    await MainActor.run {
                        observedMediaDurationByPath.merge(batch) { _, new in new }
                    }
                }
            }

            if !pendingUpdates.isEmpty {
                await MainActor.run {
                    observedMediaDurationByPath.merge(pendingUpdates) { _, new in new }
                }
            }
        }
    }

    private func probeMediaDurationSeconds(path: String) async -> Double? {
        let expandedPath = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expandedPath) else {
            return nil
        }

        let asset = AVURLAsset(url: URL(fileURLWithPath: expandedPath), options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])

        do {
            let duration = try await loadMediaDurationWithTimeout(asset: asset, timeoutSeconds: 6)
            let seconds = CMTimeGetSeconds(duration)
            guard seconds.isFinite, seconds > 0 else {
                return nil
            }
            return seconds
        } catch {
            return nil
        }
    }

    private func loadMediaDurationWithTimeout(asset: AVURLAsset, timeoutSeconds: Double) async throws -> CMTime {
        enum DurationProbeTimeout: Error {
            case timedOut
        }

        return try await withThrowingTaskGroup(of: CMTime.self) { group in
            group.addTask {
                try await asset.load(.duration)
            }

            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(timeoutSeconds, 1) * 1_000_000_000))
                throw DurationProbeTimeout.timedOut
            }

            guard let first = try await group.next() else {
                throw DurationProbeTimeout.timedOut
            }

            group.cancelAll()
            return first
        }
    }

    @ViewBuilder
    private func filterChip(_ filter: RecordingRepairFilter, count: Int) -> some View {
        Button {
            repairFilter = filter
        } label: {
            HStack(spacing: 6) {
                Text(filter.label)
                    .font(.caption)
                    .lineLimit(1)
                Text("\(count)")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(repairFilter == filter ? filter.tint.opacity(0.25) : filter.tint.opacity(0.12))
            .foregroundColor(filter.tint)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(repairFilter == filter ? filter.tint.opacity(0.7) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func formatByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func visibleRepairFilters(for counts: RecordingRepairFilterCounts) -> [RecordingRepairFilter] {
        let ordered: [RecordingRepairFilter] = [
            .all,
            .missing,
            .durationMismatch,
            .pendingScan,
            .scanning,
            .good,
            .needsRemux,
            .queued,
            .remuxing,
            .repaired,
            .failed,
            .unsupported
        ]

        let alwaysVisible: Set<RecordingRepairFilter> = [
            .all,
            .durationMismatch,
            .good,
            .needsRemux,
            .repaired,
            .failed,
            .unsupported
        ]

        return ordered.filter { filter in
            if alwaysVisible.contains(filter) {
                return true
            }
            if repairFilter == filter {
                return true
            }
            return counts.count(for: filter) > 0
        }
    }

    private func shiftDateFilter(byDays offset: Int) {
        let calendar = Calendar.current
        let baseDate = calendar.startOfDay(for: selectedDateFilter)
        if let shiftedDate = calendar.date(byAdding: .day, value: offset, to: baseDate) {
            selectedDateFilter = shiftedDate
        }
        isDateFilterEnabled = true
    }
}

private struct RecordingLibraryCardView: View {
    let item: RecordingLibraryItem
    let hasDurationMismatch: Bool
    let repairState: RecordingRepairState
    var onRetryRepair: (() -> Void)? = nil
    var onToggleFavorite: (() -> Void)? = nil

    private static let modifiedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topTrailing) {
                RecordingThumbnailView(item: item)

                Text(item.fileExtension.uppercased())
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14))
                    .foregroundColor(.accentColor)
                    .cornerRadius(6)
                    .padding(8)
            }

            HStack(spacing: 6) {
                Button {
                    onToggleFavorite?()
                } label: {
                    Image(systemName: item.isFavorite ? "star.fill" : "star")
                        .foregroundStyle(item.isFavorite ? Color.yellow : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(item.isFavorite ? "Remove from favorites" : "Add to favorites")
                .accessibilityLabel(item.isFavorite ? "Remove from favorites" : "Add to favorites")

                Text(item.filename)
                    .font(.headline)
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                Image(systemName: "person.crop.square")
                    .foregroundColor(.secondary)
                Text(item.channelName)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if !item.isChannelActive {
                    Text("Deleted")
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(Capsule())
                }
                Spacer(minLength: 0)
            }

            FlowLayout(horizontalSpacing: 10, verticalSpacing: 4) {
                Label(formatModifiedDate(item.modifiedAt), systemImage: "calendar")
                Label(formatSize(item.sizeBytes), systemImage: "doc")
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .lineLimit(1)

            FlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                if hasDurationMismatch {
                    badge(label: "Duration Mismatch", tint: .red)
                }
                repairBadge
                if case .failed = repairState {
                    Button("Retry Repair") { onRetryRepair?() }
                        .controlSize(.small)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(NSColor.windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(NSColor.separatorColor).opacity(0.28), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.06), radius: 2, x: 0, y: 1)
        .clipped()
    }

    private func formatModifiedDate(_ date: Date) -> String {
        Self.modifiedDateFormatter.string(from: date)
    }

    private func formatSize(_ bytes: Int64) -> String {
        Self.sizeFormatter.string(fromByteCount: bytes)
    }

    @ViewBuilder
    private var repairBadge: some View {
        if item.isMissing {
            badge(label: "Missing", tint: .orange)
        } else if item.recordingStatus == "finalizing" {
            if item.isActivelyFinalizing {
                HStack(spacing: 4) {
                    ProgressView()
                        .scaleEffect(0.55)
                        .frame(width: 10, height: 10)
                    Text("Finalizing")
                        .font(.caption2)
                        .fontWeight(.semibold)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.blue.opacity(0.14))
                .foregroundColor(.blue)
                .clipShape(Capsule())
            } else {
                badge(label: "Finalizing", tint: .blue)
            }
        } else if item.isInProgress {
            badge(label: item.needsRepair ? "Needs Repair" : "Recording", tint: .orange)
        } else {
            switch repairState {
            case .pendingScan:
                badge(label: "Pending Scan", tint: .secondary)
            case .scanning:
                badge(label: "Scanning", tint: .blue)
            case .good:
                badge(label: "Good", tint: .green)
            case .needsRemux:
                badge(label: "Needs Remux", tint: .orange)
            case .queued:
                badge(label: "Queued", tint: .orange)
            case .remuxing:
                badge(label: "Remuxing", tint: .mint)
            case .repaired:
                badge(label: "Repaired", tint: .green)
            case .failed:
                badge(label: "Repair Failed", tint: .red)
            case .unsupported:
                badge(label: "Excluded", tint: .secondary)
            }
        }
    }

    private func badge(label: String, tint: Color) -> some View {
        Text(label)
            .font(.caption2)
            .fontWeight(.semibold)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.14))
            .foregroundColor(tint)
            .clipShape(Capsule())
    }
}

private struct RecordingGroupStatusDot: View {
    let color: Color
    let label: String
    var pulse: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    var body: some View {
        ZStack {
            if pulse {
                Circle()
                    .stroke(color.opacity(isPulsing ? 0.15 : 0.65), lineWidth: 2)
                    .frame(width: isPulsing ? 18 : 12, height: isPulsing ? 18 : 12)
            }
            Circle()
                .fill(color)
                .frame(width: 10, height: 10)
                .shadow(color: color.opacity(0.55), radius: 2)
        }
        .frame(width: 18, height: 18)
        .accessibilityLabel(label)
        .onAppear {
            guard pulse, !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                isPulsing = true
            }
        }
    }
}

private struct RecordingChannelGroupCard: View {
    let group: RecordingChannelGroup<RecordingLibraryItem>

    private var latestItem: RecordingLibraryItem? {
        group.items.max { $0.modifiedAt < $1.modifiedAt }
    }

    private var hasInProgressRecording: Bool {
        group.items.contains { $0.isInProgress && !$0.needsRepair }
    }

    private var hasNeedsRepairRecording: Bool {
        group.items.contains { $0.needsRepair }
    }

    private var hasFinalizingRecording: Bool {
        group.items.contains { $0.isActivelyFinalizing }
    }

    private var totalSize: Int64 {
        group.items.reduce(0) { $0 + $1.sizeBytes }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let latestItem {
                ZStack(alignment: .topTrailing) {
                    RecordingThumbnailView(item: latestItem)

                    Text("\(group.items.count)")
                        .font(.caption)
                        .fontWeight(.bold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.accentColor)
                        .clipShape(Capsule())
                        .padding(8)
                        .accessibilityLabel("\(group.items.count) recordings")
                }
                .overlay(alignment: .topLeading) {
                    if hasInProgressRecording {
                        RecordingGroupStatusDot(color: .red, label: "Recording in progress")
                            .padding(10)
                    } else if hasFinalizingRecording {
                        RecordingGroupStatusDot(color: .blue, label: "Finalizing recording", pulse: false)
                            .padding(10)
                    } else if hasNeedsRepairRecording {
                        RecordingGroupStatusDot(color: .orange, label: "Needs repair", pulse: false)
                            .padding(10)
                    }
                }
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(NSColor.controlBackgroundColor).opacity(0.45))
                    .frame(height: 120)
            }

            HStack(spacing: 8) {
                Image(systemName: "person.crop.square")
                    .foregroundColor(.secondary)
                Text(group.channelName)
                    .font(.headline)
                    .lineLimit(1)
                if group.items.first?.isChannelActive == false {
                    Text("Deleted")
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(Capsule())
                }
                Spacer(minLength: 0)
                Text("\(group.items.count) \(group.items.count == 1 ? "recording" : "recordings")")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Label(ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file), systemImage: "externaldrive")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(NSColor.windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(NSColor.separatorColor).opacity(0.28), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.06), radius: 2, x: 0, y: 1)
        .clipped()
    }
}

struct WrappingStatusBadgesView: View {
    @Binding var statusFilter: ChannelStatusFilter
    let totalCount: Int
    let onlineCount: Int
    let privateCount: Int
    let awayCount: Int
    let hiddenCount: Int
    let recordingCount: Int
    let pausedCount: Int
    let offlineCount: Int
    let invalidCount: Int
    let filteredCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                statusBadge("Total", count: totalCount, tint: .primary) {
                    statusFilter = .all
                }
                statusBadge("Online", count: onlineCount, tint: .mint) {
                    statusFilter = .online
                }
                statusBadge("Private", count: privateCount, tint: .purple) {
                    statusFilter = .privateRoom
                }
                statusBadge("Away", count: awayCount, tint: .orange) {
                    statusFilter = .away
                }
                statusBadge("Hidden", count: hiddenCount, tint: .indigo) {
                    statusFilter = .hidden
                }
                statusBadge("Recording", count: recordingCount, tint: .green) {
                    statusFilter = .recording
                }
                statusBadge("Paused", count: pausedCount, tint: .orange) {
                    statusFilter = .paused
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                statusBadge("Offline", count: offlineCount, tint: .secondary) {
                    statusFilter = .offline
                }
                statusBadge("Invalid", count: invalidCount, tint: .red) {
                    statusFilter = .invalid
                }
                statusBadge("Showing", count: filteredCount, tint: .blue) {
                    statusFilter = .all
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func statusBadge(_ title: String, count: Int, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.caption)
                    .lineLimit(1)
                Text("\(count)")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
        }
        .buttonStyle(StatusBadgeButtonStyle(tint: tint))
    }
}

struct StatusBadgeButtonStyle: ButtonStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(tint)
            .background(tint.opacity(configuration.isPressed ? 0.2 : 0.12))
            .clipShape(Capsule())
            .transition(.opacity)
    }
}

struct GenderFilterButtonStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(isSelected ? .blue : .secondary)
            .background(isSelected ? Color.blue.opacity(0.2) : Color.secondary.opacity(0.08))
            .clipShape(Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1.0)
    }
}

private struct TagPill: View {
    let tag: String
    var isSelected = false
    var showsRemoveIcon = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text("#\(tag)")
                if showsRemoveIcon {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                }
            }
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .foregroundStyle(isSelected ? .white : .blue)
            .background(
                (isSelected ? Color.blue : Color.blue.opacity(0.12)),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .help(isSelected ? "Remove tag filter \(tag)" : "Filter by \(tag)")
    }
}

struct ChannelPreviewCard: View {
    @ObservedObject var manager: ChannelManager
    let info: ChannelInfo
    let isSelected: Bool
    let selectedTags: Set<String>
    var onToggleTag: ((String) -> Void)? = nil

    private var isWaitingForRecordingSlot: Bool { info.isWaitingForRecordingSlot }
    private var isWaitingOnline: Bool { isWaitingForRecordingSlot && info.isOnline }
    private var isLive: Bool { info.isOnline && info.isAutoRecordEnabled && !isWaitingForRecordingSlot }
    private var isRecording: Bool { info.isActivelyRecording }
    private var isManualRecording: Bool { info.isManualRecording }
    private var isPausedOnline: Bool { info.isOnline && !info.isAutoRecordEnabled && !info.isActivelyRecording }
    private var isPrivate: Bool { info.isPrivate }
    private var isAway: Bool { info.isAway }
    private var isHidden: Bool { info.isHidden }
    private var isOffline: Bool { !info.isOnline && !info.isPrivate && !info.isAway && !info.isHidden }
    private var isInvalid: Bool { info.isInvalid }
    private var invalidStatusLabel: String {
        info.invalidReason == .banned ? "Banned" : "Not Found"
    }
    private var isDegraded: Bool { info.consecutiveSegmentFailures > 0 }
    private var hasTimelineMismatchAlert: Bool { info.timelineMismatchCount > 0 }
    private var showNoPersonBadge: Bool { info.isOnline && info.isNoPersonDetected && !info.isInvalid }
    private var showManualBreakOverrideBadge: Bool { info.isManualBreakOverrideActive }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if let thumbnailPath = info.thumbnailPath,
                   FileManager.default.fileExists(atPath: thumbnailPath),
                   let image = NSImage(contentsOfFile: thumbnailPath) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .saturation((isLive || isWaitingOnline || isManualRecording) ? 1.0 : (isPausedOnline ? 0.65 : 0.0))
                        .opacity((isLive || isWaitingOnline || isManualRecording) ? 1.0 : (isPausedOnline ? 0.82 : 0.45))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(NSColor.controlBackgroundColor).opacity(0.3))
                        .overlay(
                            Group {
                                if isOffline {
                                    Color.black.opacity(0.2)
                                } else if isPrivate {
                                    Color.purple.opacity(0.12)
                                } else if isAway {
                                    Color.orange.opacity(0.12)
                                } else if isHidden {
                                    Color.indigo.opacity(0.12)
                                } else if isPausedOnline {
                                    Color.orange.opacity(0.12)
                                } else if isWaitingOnline {
                                    Color.blue.opacity(0.12)
                                } else if isManualRecording {
                                    Color.blue.opacity(0.08)
                                }
                            }
                        )
                } else if info.isOnline {
                    ZStack {
                        Rectangle().fill(Color(NSColor.controlBackgroundColor).opacity(0.5))
                        VStack(spacing: 6) {
                            Image(systemName: "video.fill")
                                .font(.title2)
                                .foregroundColor(.secondary)
                            Text("Generating preview...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                } else {
                    ZStack {
                        Rectangle().fill(Color(NSColor.controlBackgroundColor).opacity(0.3))
                        Image(systemName: isInvalid ? "exclamationmark.triangle" : (isPrivate ? "lock.fill" : (isAway ? "moon.zzz.fill" : (isHidden ? "eye.slash.fill" : "video.slash"))))
                            .font(.title2)
                            .foregroundColor(isInvalid ? .red : .secondary)
                    }
                }
            }
            .frame(height: 120)
            .frame(maxWidth: .infinity)
            .clipped()
            .cornerRadius(8)
            .overlay(
                Button(action: {
                    Task {
                        if info.isActivelyRecording {
                            await manager.stopRecordingThisSession(username: info.username)
                        } else {
                            await manager.requestManualRecording(username: info.username)
                        }
                    }
                }) {
                    Image(systemName: info.isActivelyRecording ? "stop.circle.fill" : "record.circle.fill")
                        .font(.title2)
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.5), radius: 3, x: 0, y: 1)
                }
                .buttonStyle(.plain)
                .padding(8),
                alignment: .topTrailing
            )
            .overlay(
                Group {
                    if isWaitingForRecordingSlot {
                        Text(info.isOnline ? "Waiting Live" : "Waiting")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.9))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                            .padding(8)
                    } else if isPausedOnline {
                        Text("Paused Live")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.9))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                            .padding(8)
                    } else if isInvalid {
                        Text(invalidStatusLabel)
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.red.opacity(0.9))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                            .padding(8)
                    } else if isPrivate {
                        Text("Private")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.purple.opacity(0.9))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                            .padding(8)
                    } else if isAway {
                        Text("Away")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.9))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                            .padding(8)
                    } else if isHidden {
                        Text("Hidden")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.indigo.opacity(0.9))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                            .padding(8)
                    }
                },
                alignment: .topLeading
            )

            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(info.isInvalid ? Color.red : (isPrivate ? Color.purple : (isAway ? Color.orange : (isHidden ? Color.indigo : (isManualRecording ? Color.green : (info.isOnline ? (info.isAutoRecordEnabled ? Color.green : Color.orange) : Color.gray))))))
                        .frame(width: 10, height: 10)

                    if info.isChecking {
                        ProgressView()
                            .scaleEffect(0.5)
                            .frame(width: 10, height: 10)
                    }
                }
                .frame(width: 10, height: 10)

                Button {
                    Task {
                        await manager.toggleChannelFavorite(username: info.username)
                    }
                } label: {
                    Image(systemName: info.isFavorite ? "star.fill" : "star")
                        .foregroundStyle(info.isFavorite ? Color.yellow : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(info.isFavorite ? "Remove from favorites" : "Add to favorites")
                .accessibilityLabel(info.isFavorite ? "Remove from favorites" : "Add to favorites")

                Text(info.username)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .layoutPriority(1)
                Spacer()

                Group {
                    if info.isChecking {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Checking")
                        }
                        .font(.caption2)
                        .foregroundColor(.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12))
                        .cornerRadius(6)
                    } else {
                        HStack(spacing: 6) {
                            Text(
                                info.isInvalid
                                    ? invalidStatusLabel
                                    : (isPrivate
                                        ? "Private (Online)"
                                        : (isAway
                                            ? "Away (Online)"
                                            : (isHidden
                                                ? "Hidden (Online)"
                                        : (isManualRecording
                                        ? "Manual Recording"
                                        : (!info.isAutoRecordEnabled
                                            ? (info.isOnline ? "Paused (Online)" : "Paused")
                                            : (isWaitingForRecordingSlot
                                                ? (info.isOnline ? "Waiting (Online)" : "Waiting (Rechecking)")
                                                : (isRecording ? "Recording" : (info.isOnline ? "Online" : "Offline"))))))))
                            )
                                .font(.caption)
                                .foregroundColor(info.isInvalid ? .red : .secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .minimumScaleFactor(0.9)

                            if isDegraded {
                                Text("Degraded")
                                    .font(.caption2)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.orange)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.14))
                                    .cornerRadius(6)
                            }

                            if hasTimelineMismatchAlert {
                                Text("Timeline x\(info.timelineMismatchCount)")
                                    .font(.caption2)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.red)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.red.opacity(0.14))
                                    .cornerRadius(6)
                            }

                            if showNoPersonBadge {
                                Text("No Person \(formatNoPersonDuration(info.noPersonDurationSeconds))")
                                    .font(.caption2)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.orange)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.14))
                                    .cornerRadius(6)
                                    .lineLimit(1)
                            }

                            if showManualBreakOverrideBadge {
                                Text("On Break")
                                    .font(.caption2)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.orange)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.14))
                                    .cornerRadius(6)
                                    .lineLimit(1)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

            HStack(spacing: 10) {
                if let followers = info.bioMetadata?.followers {
                    Label(formatFollowerCount(followers), systemImage: "person.2")
                        .help("\(followers.formatted()) followers")
                }
                Label(info.duration, systemImage: "clock")
                Label(info.filesize, systemImage: "doc")
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .frame(height: 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(info.bioMetadata?.tags ?? [], id: \.self) { tag in
                        TagPill(
                            tag: tag,
                            isSelected: selectedTags.contains(tag)
                        ) {
                            onToggleTag?(tag)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 22)

            Text("Last online: \(info.lastOnlineAt ?? "-")")
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(NSColor.windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(NSColor.separatorColor).opacity(0.28), lineWidth: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
        .shadow(color: Color.black.opacity(isSelected ? 0.14 : 0.08), radius: isSelected ? 5 : 3, x: 0, y: 1)
    }
}

struct ActivitySidebarView: View {
    private struct CombinedLogEntry {
        let sortOrder: Int
        let line: String
        let color: Color
    }

    private enum SlotState {
        case active(ChannelInfo)
        case busyUnknown
        case idle
    }

    @ObservedObject var manager: ChannelManager
    let channelInfos: [ChannelInfo]
    var onSelectChannel: ((String) -> Void)? = nil
    @State private var slotColumnCount: Int = 1
    @State private var showingCombinedLog = true
    @State private var showingManualQueuePlanner = false
    @State private var showingLoginSheet = false

    private static var buildLabel: String {
        AppBuildInfo.label
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("ChaturbateDVR")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(Self.buildLabel)
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            if manager.runtimeDiagnostics.globalBackoffSecondsRemaining > 0
                || manager.runtimeDiagnostics.globalRecoveryProbeInFlight {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundColor(.orange)
                        Text("Network Backoff")
                            .font(.headline)
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)
                    }

                    Text(globalBackoffStatus)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text("Global requests are paused after HTTP 429 responses; backoff round \(manager.runtimeDiagnostics.globalBackoffFailureRounds).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(10)
                .background(Color.orange.opacity(0.08))
                .cornerRadius(10)
                .padding(.horizontal, 10)
                .padding(.top, 10)
            }
            if !manager.backgroundWorkerWarnings.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text("Background Health")
                            .font(.headline)
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)
                    }

                    ForEach(manager.backgroundWorkerWarnings, id: \.self) { warning in
                        Text(warning)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(0.08))
                .cornerRadius(10)
                .padding(.horizontal, 10)
                .padding(.top, 10)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Account")
                            .font(.headline)
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)

                        HStack(spacing: 10) {
                            if manager.appConfig.authMode == .inAppWebView {
                                if manager.appConfig.hasValidInAppSession() {
                                    Image(systemName: "person.crop.circle.fill")
                                        .font(.title2)
                                        .foregroundColor(.green)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(manager.appConfig.loggedInUsername.isEmpty
                                             ? "Signed In"
                                             : "@\(manager.appConfig.loggedInUsername)")
                                            .font(.subheadline)
                                            .fontWeight(.semibold)
                                        Text("In-App Session • Active")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                } else {
                                    Image(systemName: "person.crop.circle.badge.xmark")
                                        .font(.title2)
                                        .foregroundColor(.orange)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Not Signed In")
                                            .font(.subheadline)
                                            .fontWeight(.semibold)
                                        Text("Anonymous public streaming available")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            } else {
                                Image(systemName: "globe")
                                    .font(.title2)
                                    .foregroundColor(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Legacy Mode")
                                        .font(.subheadline)
                                        .fontWeight(.semibold)
                                    Text("Using \(manager.appConfig.selectedBrowser.displayName) cookies")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            if manager.appConfig.hasValidInAppSession() {
                                Button("Re-Login") {
                                    showingLoginSheet = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Button("Sign Out", role: .destructive) {
                                    Task {
                                        await manager.signOutInAppSession()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            } else {
                                Button("Sign In") {
                                    showingLoginSheet = true
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(10)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Network")
                            .font(.headline)
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)

                        Toggle(isOn: offlineModeBinding) {
                            Label(
                                manager.appConfig.offlineMode
                                    ? "Offline Mode"
                                    : (manager.appConfig.isAuthenticated()
                                       ? "Online Mode"
                                       : "Anonymous Online Mode"),
                                systemImage: manager.appConfig.offlineMode ? "wifi.slash" : "wifi"
                            )
                            .font(.title3)
                            .foregroundStyle(manager.appConfig.offlineMode ? Color.orange : Color.green)
                        }
                        .toggleStyle(.switch)

                        Text("Offline Mode stops all channel checks, recording network traffic, and followed imports. It does not delete channel settings and local recording management remains available.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Recording")
                            .font(.headline)
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)

                        Toggle(isOn: recordingEnabledBinding) {
                            Label(
                                manager.appConfig.recordingEnabled ? "Recording Enabled" : "Recording Paused",
                                systemImage: manager.appConfig.recordingEnabled ? "record.circle.fill" : "record.circle"
                            )
                            .font(.title3)
                            .foregroundStyle(manager.appConfig.recordingEnabled ? Color.red : Color.orange)
                        }
                        .toggleStyle(.switch)

                        HStack {
                            Text("Sleep")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Spacer()
                            Menu {
                                Button("Off") { setSleepMode(.off) }
                                Button("Timer (60 min)") { setSleepMode(.timer) }
                                Button("Auto sleep") { setSleepMode(.auto) }
                            } label: {
                                Label(sleepModeLabel, systemImage: sleepModeSymbol)
                                    .font(.callout)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Automatic Recordings")
                                    .font(.subheadline)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.primary)
                                Spacer()
                                Text(slotCountLabel)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                            }

                            HStack(spacing: 8) {
                                Button {
                                    adjustSlotLimit(by: -1)
                                } label: {
                                    Image(systemName: "minus")
                                        .frame(width: 18)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isUnlimitedSlots || finiteSlotCount <= 1)

                                Text("Max concurrent: \(finiteSlotCount)")
                                    .font(.callout)

                                Button {
                                    adjustSlotLimit(by: 1)
                                } label: {
                                    Image(systemName: "plus")
                                        .frame(width: 18)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isUnlimitedSlots || finiteSlotCount >= 12)

                                Spacer(minLength: 0)

                                Button {
                                    toggleUnlimitedSlots()
                                } label: {
                                    Text("Unlimited")
                                        .font(.caption)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(isUnlimitedSlots ? .accentColor : .secondary)
                            }

                            if isUnlimitedSlots {
                                Text("Unlimited mode: visualizing first \(visualizedSlotCount) slots")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }
                        }

                        LazyVGrid(columns: slotGridColumns, spacing: 6) {
                            ForEach(0..<visualizedSlotCount, id: \.self) { index in
                                automaticRecordingSlotRow(for: index)
                            }
                        }

                        VStack(spacing: 6) {
                            HStack {
                                Text("Active: \(automaticRecordingCount)")
                                    .font(.footnote)
                                    .foregroundColor(.green)
                                Spacer()
                                Text("Idle: \(idleAutomaticSlotCount)")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }

                            Text("Queued: \(manager.runtimeDiagnostics.queuedRecordings)")
                                .font(.footnote)
                                .foregroundColor(manager.runtimeDiagnostics.queuedRecordings > 0 ? .blue : .secondary)

                            Button {
                                showingManualQueuePlanner = true
                            } label: {
                                Label("Manage Slots & Queue", systemImage: "arrow.up.arrow.down.circle")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        // Manual Recordings Section - only show if there are active manual recordings
                        if manager.runtimeDiagnostics.activeManualRecordings > 0 {
                            Divider()

                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("Manual Recordings")
                                        .font(.subheadline)
                                        .fontWeight(.semibold)
                                        .foregroundColor(.blue)
                                    Spacer()
                                    Label("\(manager.runtimeDiagnostics.activeManualRecordings)", systemImage: "record.circle.fill")
                                        .font(.subheadline)
                                        .foregroundColor(.blue)
                                }

                                Text("Manual recordings have unlimited slots and always start immediately.")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }

                            LazyVGrid(columns: slotGridColumns, spacing: 6) {
                                ForEach(0..<manualRecordingChannels.count, id: \.self) { index in
                                    manualRecordingSlotRow(for: index)
                                }
                            }
                        }
                    }
                    .padding(10)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(10)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Request Slots")
                            .font(.headline)
                            .fontWeight(.semibold)
                            .foregroundColor(.primary)

                        HStack(spacing: 8) {
                            Button {
                                adjustRequestSlotLimit(by: -1)
                            } label: {
                                Image(systemName: "minus")
                                    .frame(width: 18)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(requestSlotLimit <= 1)

                            Text("Max concurrent requests: \(requestSlotLimit)")
                                .font(.callout)

                            Button {
                                adjustRequestSlotLimit(by: 1)
                            } label: {
                                Image(systemName: "plus")
                                    .frame(width: 18)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(requestSlotLimit >= 24)

                            Spacer(minLength: 0)
                        }

                        LazyVGrid(columns: slotGridColumns, spacing: 6) {
                            ForEach(0..<visualizedRequestSlotCount, id: \.self) { index in
                                requestSlotRow(for: index)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Queued: \(manager.runtimeDiagnostics.queuedRequests)")
                                .font(.footnote)
                                .foregroundColor(manager.runtimeDiagnostics.queuedRequests > 0 ? .blue : .secondary)

                            Text("Avg wait: \(manager.runtimeDiagnostics.averageQueueWaitMs)ms")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(10)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(10)

                }
                .padding(10)
            }
            .background(
                GeometryReader { geometry in
                    Color.clear
                        .onAppear {
                            updateSlotColumnCount(for: geometry.size.width)
                        }
                        .onChange(of: geometry.size.width) { _, newWidth in
                            updateSlotColumnCount(for: newWidth)
                        }
                }
            )

            Divider()

            DisclosureGroup(isExpanded: $showingCombinedLog) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if combinedLogEntries.isEmpty {
                            Text("No activity yet")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        } else {
                            ForEach(Array(combinedLogEntries.enumerated()), id: \.offset) { _, entry in
                                Text(entry.line)
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundColor(entry.color)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .frame(maxWidth: .infinity, maxHeight: 220)
                .background(Color(NSColor.textBackgroundColor))
                .cornerRadius(8)
            } label: {
                HStack {
                    Text("Activity Feed")
                        .font(.headline)
                        .fontWeight(.semibold)
                    Spacer()
                    Text("\(combinedLogEntries.count)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
            .padding(10)
            .background(Color(NSColor.controlBackgroundColor))
        }
        .navigationTitle("Activity")
        .sheet(isPresented: $showingLoginSheet) {
            ChaturbateLoginSheet(manager: manager, isPresented: $showingLoginSheet)
        }
        .sheet(isPresented: $showingManualQueuePlanner) {
            ManualQueuePlannerSheet(manager: manager, channelInfos: channelInfos)
        }
    }

    private var combinedLogEntries: [CombinedLogEntry] {
        let merged = channelInfos.flatMap { info in
            info.logs.suffix(5).map { log in
                CombinedLogEntry(
                    sortOrder: sortKey(from: log),
                    line: "[\(info.username)] \(log)",
                    color: colorForLog(log, info: info)
                )
            }
        }

        return Array(
            merged
                .sorted { lhs, rhs in
                    if lhs.sortOrder == rhs.sortOrder {
                        return lhs.line > rhs.line
                    }
                    return lhs.sortOrder > rhs.sortOrder
                }
                .prefix(60)
        )
    }

    private func sortKey(from log: String) -> Int {
        let timestamp = String(log.prefix(5))
        let parts = timestamp.split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]),
              let minute = Int(parts[1]) else {
            return -1
        }
        return (hour * 60) + minute
    }

    private func colorForLog(_ log: String, info: ChannelInfo) -> Color {
        let lower = log.lowercased()

        if lower.contains("error") || lower.contains("blocked") {
            return .red
        }
        if lower.contains("check") || lower.contains("probing") {
            return .accentColor
        }
        if lower.contains("online") {
            return .green
        }
        if lower.contains("offline") {
            return .gray
        }

        if info.isChecking {
            return .accentColor
        }
        if !info.isAutoRecordEnabled {
            return .orange
        }
        if info.isOnline {
            return .green
        }
        return .secondary
    }

    private var recordingEnabledBinding: Binding<Bool> {
        Binding(
            get: { manager.appConfig.recordingEnabled },
            set: { newValue in
                manager.appConfig.recordingEnabled = newValue
                manager.saveAppConfig()
            }
        )
    }

    private var offlineModeBinding: Binding<Bool> {
        Binding(
            get: { manager.appConfig.offlineMode },
            set: { newValue in
                Task {
                    await manager.setOfflineMode(newValue)
                }
            }
        )
    }

    private var globalBackoffStatus: String {
        if manager.runtimeDiagnostics.globalRecoveryProbeInFlight {
            return "CDN blocked — testing one recovery request"
        }
        let remaining = manager.runtimeDiagnostics.globalBackoffSecondsRemaining
        let minutes = remaining / 60
        let seconds = remaining % 60
        return minutes > 0
            ? "CDN blocked — retrying in \(minutes)m \(seconds)s"
            : "CDN blocked — retrying in \(seconds)s"
    }

    private var sleepModeLabel: String {
        switch manager.appConfig.sleepMode {
        case .off:
            return "Off"
        case .timer:
            return "Timer (60 min)"
        case .auto:
            return "Auto sleep"
        }
    }

    private var sleepModeSymbol: String {
        switch manager.appConfig.sleepMode {
        case .off:
            return "moon"
        case .timer:
            return "bed.double"
        case .auto:
            return "sparkles"
        }
    }

    private func setSleepMode(_ mode: SleepMode) {
        manager.appConfig.sleepMode = mode
        switch mode {
        case .off:
            // Re-enable new recording starts
            manager.appConfig.sleepTimerEndsAt = nil
            Task {
                await manager.setAutoSleepQueueHold(false)
            }
        case .timer:
            // Timer mode: set expiration and re-enable new recording starts
            manager.appConfig.sleepTimerEndsAt = Int64(Date().timeIntervalSince1970) + Int64(max(1, manager.appConfig.sleepTimerMinutes)) * 60
            Task {
                await manager.setAutoSleepQueueHold(false)
            }
        case .auto:
            // Auto mode: block new recording starts but allow existing to continue
            manager.appConfig.sleepTimerEndsAt = nil
            Task {
                await manager.setAutoSleepQueueHold(true)
            }
        }
        manager.saveAppConfig()
    }

    private var activeRecordingCount: Int {
        manager.runtimeDiagnostics.activeRecordings
    }

    private var automaticRecordingCount: Int {
        manager.runtimeDiagnostics.activeAutomaticRecordings
    }

    private var idleAutomaticSlotCount: Int {
        max(0, visualizedSlotCount - min(automaticRecordingCount, visualizedSlotCount))
    }

    private var recordingChannels: [ChannelInfo] {
        channelInfos
            .filter {
                $0.isActivelyRecording &&
                !$0.isInvalid
            }
            .sorted { $0.username.localizedStandardCompare($1.username) == .orderedAscending }
    }

    private var automaticRecordingChannels: [ChannelInfo] {
        channelInfos
            .filter {
                $0.isActivelyRecording &&
                !$0.isManualRecording &&
                !$0.isInvalid
            }
            .sorted { $0.username.localizedStandardCompare($1.username) == .orderedAscending }
    }

    private var manualRecordingChannels: [ChannelInfo] {
        channelInfos
            .filter {
                $0.isActivelyRecording &&
                $0.isManualRecording &&
                !$0.isInvalid
            }
            .sorted { $0.username.localizedStandardCompare($1.username) == .orderedAscending }
    }

    private var requestActiveChannels: [ChannelInfo] {
        channelInfos
            .filter { $0.isChecking }
            .sorted { $0.username.localizedStandardCompare($1.username) == .orderedAscending }
    }

    private var isUnlimitedSlots: Bool {
        manager.appConfig.maxConcurrentRecordings == 0
    }

    private var finiteSlotCount: Int {
        isUnlimitedSlots ? 4 : max(manager.appConfig.maxConcurrentRecordings, 1)
    }

    private var displayedSlotCapacity: Int {
        if manager.appConfig.maxConcurrentRecordings == 0 {
            return max(4, activeRecordingCount)
        }
        return max(manager.appConfig.maxConcurrentRecordings, 1)
    }

    private var visualizedSlotCount: Int {
        min(displayedSlotCapacity, 12)
    }

    private var idleSlotCount: Int {
        max(0, visualizedSlotCount - min(activeRecordingCount, visualizedSlotCount))
    }

    private var requestSlotLimit: Int {
        max(1, manager.appConfig.maxConcurrentRequests)
    }

    private var visualizedRequestSlotCount: Int {
        min(requestSlotLimit, 12)
    }

    private var slotCountLabel: String {
        isUnlimitedSlots ? "Unlimited" : "\(manager.appConfig.maxConcurrentRecordings)"
    }

    private var slotGridColumns: [GridItem] {
        Array(
            repeating: GridItem(.flexible(minimum: 150), spacing: 6, alignment: .top),
            count: slotColumnCount
        )
    }

    private func recordingSlotState(at index: Int) -> SlotState {
        if index < recordingChannels.count {
            return .active(recordingChannels[index])
        }
        if index < min(activeRecordingCount, visualizedSlotCount) {
            return .busyUnknown
        }
        return .idle
    }

    private func automaticRecordingSlotState(at index: Int) -> SlotState {
        if index < automaticRecordingChannels.count {
            return .active(automaticRecordingChannels[index])
        }
        if index < min(automaticRecordingCount, visualizedSlotCount) {
            return .busyUnknown
        }
        return .idle
    }

    private func requestSlotState(at index: Int) -> SlotState {
        if index < requestActiveChannels.count {
            return .active(requestActiveChannels[index])
        }
        if index < min(manager.runtimeDiagnostics.activeRequests, visualizedRequestSlotCount) {
            return .busyUnknown
        }
        return .idle
    }

    @ViewBuilder
    private func recordingSlotRow(for index: Int) -> some View {
        let state = recordingSlotState(at: index)
        switch state {
        case .active(let info):
            Button {
                onSelectChannel?(info.username)
            } label: {
                slotRowContent(
                    primary: info.username,
                    secondary: "recording",
                    trailing: "\(info.duration) • \(info.filesize)",
                    accent: .green,
                    isInteractive: true
                )
            }
            .buttonStyle(.plain)
            .help("Open \(info.username)")
        case .busyUnknown:
            slotRowContent(
                primary: "Recording in progress",
                secondary: "syncing details",
                trailing: nil,
                accent: .green,
                isInteractive: false
            )
        case .idle:
            slotRowContent(
                primary: "Idle",
                secondary: "available",
                trailing: nil,
                accent: .secondary,
                isInteractive: false
            )
        }
    }

    @ViewBuilder
    private func automaticRecordingSlotRow(for index: Int) -> some View {
        let state = automaticRecordingSlotState(at: index)
        switch state {
        case .active(let info):
            Button {
                onSelectChannel?(info.username)
            } label: {
                slotRowContent(
                    primary: info.username,
                    secondary: "auto recording",
                    trailing: "\(info.duration) • \(info.filesize)",
                    accent: .green,
                    isInteractive: true
                )
            }
            .buttonStyle(.plain)
            .help("Open \(info.username)")
        case .busyUnknown:
            slotRowContent(
                primary: "Recording in progress",
                secondary: "syncing details",
                trailing: nil,
                accent: .green,
                isInteractive: false
            )
        case .idle:
            slotRowContent(
                primary: "Idle",
                secondary: "available",
                trailing: nil,
                accent: .secondary,
                isInteractive: false
            )
        }
    }

    @ViewBuilder
    private func manualRecordingSlotRow(for index: Int) -> some View {
        if index < manualRecordingChannels.count {
            let info = manualRecordingChannels[index]
            Button {
                onSelectChannel?(info.username)
            } label: {
                slotRowContent(
                    primary: info.username,
                    secondary: "manual record",
                    trailing: "\(info.duration) • \(info.filesize)",
                    accent: .blue,
                    isInteractive: true
                )
            }
            .buttonStyle(.plain)
            .help("Open \(info.username)")
        }
    }

    @ViewBuilder
    private func requestSlotRow(for index: Int) -> some View {
        let state = requestSlotState(at: index)
        switch state {
        case .active(let info):
            Button {
                onSelectChannel?(info.username)
            } label: {
                slotRowContent(
                    primary: info.username,
                    secondary: "checking",
                    trailing: info.isOnline ? "online" : "offline",
                    accent: .accentColor,
                    isInteractive: true
                )
            }
            .buttonStyle(.plain)
            .help("Open \(info.username)")
        case .busyUnknown:
            slotRowContent(
                primary: "Busy",
                secondary: "request in progress",
                trailing: nil,
                accent: .accentColor,
                isInteractive: false
            )
        case .idle:
            slotRowContent(
                primary: "Idle",
                secondary: "available",
                trailing: nil,
                accent: .secondary,
                isInteractive: false
            )
        }
    }

    private func slotRowContent(
        primary: String,
        secondary: String,
        trailing: String?,
        accent: Color,
        isInteractive: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(accent.opacity(0.9))
                .frame(width: 8, height: 8)

            HStack(spacing: 8) {
                Text(primary)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Text(secondary)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            if let trailing {
                Text(trailing)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            if isInteractive {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(NSColor.textBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(NSColor.separatorColor).opacity(0.35), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func adjustSlotLimit(by delta: Int) {
        let next = max(1, min(12, finiteSlotCount + delta))
        manager.appConfig.maxConcurrentRecordings = next
        manager.saveAppConfig()
    }

    private func adjustRequestSlotLimit(by delta: Int) {
        let next = max(1, min(24, requestSlotLimit + delta))
        manager.appConfig.maxConcurrentRequests = next
        manager.saveAppConfig()
    }

    private func toggleUnlimitedSlots() {
        if isUnlimitedSlots {
            manager.appConfig.maxConcurrentRecordings = 4
        } else {
            manager.appConfig.maxConcurrentRecordings = 0
        }
        manager.saveAppConfig()
    }

    private func updateSlotColumnCount(for width: CGFloat) {
        let nextCount = width >= 520 ? 2 : 1
        guard nextCount != slotColumnCount else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            slotColumnCount = nextCount
        }
    }
}

struct ChannelDetailView: View {
    @ObservedObject var manager: ChannelManager
    let username: String
    let initialInfo: ChannelInfo?
    let refreshGeneration: Int
    var onPrevious: (() -> Void)? = nil
    var onNext: (() -> Void)? = nil
    var canGoPrevious: Bool = false
    var canGoNext: Bool = false
    var onEdit: (() -> Void)? = nil
    var onDeleted: (() -> Void)? = nil
    var onOpenRecording: ((String, [String]) -> Void)? = nil
    var onViewAllRecordings: (() -> Void)? = nil
    var onSelectTag: ((String) -> Void)? = nil
    @State private var info: ChannelInfo?
    @State private var timer: Timer?
    @State private var showingDeleteConfirmation = false
    @State private var recordingsCache: [RecordingLedgerEntry] = []
    @State private var recordingsScanTask: Task<Void, Never>?
    @State private var lastRecordingsScanKey: String = ""
    @State private var lastRecordingsScanAt: Date = .distantPast
    @State private var showingChannelPage = false
    @State private var breakScreenMessage: String?
    @State private var isSavingBreakScreen = false
    @StateObject private var previewCapture = ChannelPreviewCapture()
    @State private var isDetailProbeInFlight = false
    @State private var lastDetailProbeAt = Date.distantPast

    private let detailProbeInterval: TimeInterval = 5
    private let recordingsCacheRefreshInterval: TimeInterval = 15

    init(
        manager: ChannelManager,
        username: String,
        initialInfo: ChannelInfo? = nil,
        refreshGeneration: Int = 0,
        onPrevious: (() -> Void)? = nil,
        onNext: (() -> Void)? = nil,
        canGoPrevious: Bool = false,
        canGoNext: Bool = false,
        onEdit: (() -> Void)? = nil,
        onDeleted: (() -> Void)? = nil,
        onOpenRecording: ((String, [String]) -> Void)? = nil,
        onViewAllRecordings: (() -> Void)? = nil,
        onSelectTag: ((String) -> Void)? = nil
    ) {
        self.manager = manager
        self.username = username
        self.initialInfo = initialInfo
        self.refreshGeneration = refreshGeneration
        self.onPrevious = onPrevious
        self.onNext = onNext
        self.canGoPrevious = canGoPrevious
        self.canGoNext = canGoNext
        self.onEdit = onEdit
        self.onDeleted = onDeleted
        self.onOpenRecording = onOpenRecording
        self.onViewAllRecordings = onViewAllRecordings
        self.onSelectTag = onSelectTag
        _info = State(initialValue: initialInfo)
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            channelBody
        }
        .onAppear {
            updateInfo()
            refreshRecordingsCacheIfNeeded(force: true)
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
                updateInfo()
            }
        }
        .onChange(of: info?.recordingsDirectory ?? "") { _, _ in
            refreshRecordingsCacheIfNeeded(force: true)
        }
        .onChange(of: info?.recordings.count ?? 0) { _, _ in
            refreshRecordingsCacheIfNeeded(force: false)
        }
        .onChange(of: info?.filename ?? "") { _, _ in
            refreshRecordingsCacheIfNeeded(force: false)
        }
        .onChange(of: refreshGeneration) { _, _ in
            refreshRecordingsCacheIfNeeded(force: true)
        }
        .onDisappear {
            timer?.invalidate()
            recordingsScanTask?.cancel()
        }
        .alert("Delete Channel?", isPresented: $showingDeleteConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Delete", role: .destructive) {
                Task {
                    await manager.deleteChannel(username: username)
                    await MainActor.run {
                        onDeleted?()
                    }
                }
            }
        } message: {
            Text("This removes the channel from active monitoring. Existing recordings remain available in the Recordings tab, and this channel will not be imported automatically.")
        }
        .sheet(isPresented: $showingChannelPage) {
            ChaturbateChannelPageSheet(username: username, cookies: manager.appConfig.inAppCookies, isPresented: $showingChannelPage)
        }
    }

    @ViewBuilder
    private var channelBody: some View {
        if let info {
            channelContent(info: info)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func channelContent(info: ChannelInfo) -> some View {
        GeometryReader { geometry in
            let detailWidth = responsiveDetailWidth(totalWidth: geometry.size.width)
            let activityLogHeight = min(max(geometry.size.height * 0.22, 120), 190)

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Live Preview")
                            .font(.headline)

                        previewView(info: info)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(info.isOnline ? Color.green : Color.gray.opacity(0.35), lineWidth: 2)
                            )
                    }

                    activityLogSection(info: info)
                        .frame(height: activityLogHeight)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(maxHeight: .infinity, alignment: .top)

                channelDetailsPanel(info: info)
                    .frame(width: detailWidth)
                    .frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(minHeight: 520)
        .padding(20)
    }

    @ViewBuilder
    private func activityLogSection(info: ChannelInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Activity Log")
                    .font(.headline)

                Spacer(minLength: 0)

                Button(action: { copyActivityLogs(info.logs) }) {
                    Label("Copy Logs", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(info.logs.isEmpty)
            }

            ScrollView {
                Text(info.logs.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
            .padding(10)
            .background(Color(NSColor.textBackgroundColor))
            .cornerRadius(8)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private func channelDetailsPanel(info: ChannelInfo) -> some View {
        let sidebarHorizontalInset: CGFloat = 4

        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Button {
                            Task {
                                await manager.toggleChannelFavorite(username: username)
                                updateInfo()
                            }
                        } label: {
                            Image(systemName: info.isFavorite ? "star.fill" : "star")
                                .foregroundStyle(info.isFavorite ? Color.yellow : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(info.isFavorite ? "Remove from favorites" : "Add to favorites")
                        .accessibilityLabel(info.isFavorite ? "Remove from favorites" : "Add to favorites")

                        Text(username)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    HStack(spacing: 8) {
                        Button(action: { onPrevious?() }) {
                            Label("Previous", systemImage: "chevron.left")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canGoPrevious)

                        Button(action: { onNext?() }) {
                            Label("Next", systemImage: "chevron.right")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canGoNext)
                    }

                    BioMetadataView(
                        info: info,
                        manager: manager,
                        username: username,
                        onSelectTag: onSelectTag
                    )

                    ChannelInfoView(info: info)

                    recordingsSection(info: info)

                }
                .padding(.horizontal, sidebarHorizontalInset)
            }
            .frame(maxHeight: .infinity)

            VStack(spacing: 8) {
                Button(action: {
                    showingChannelPage = true
                }) {
                    Label("Open Channel In App", systemImage: "safari")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(action: {
                    Task {
                        await manager.openRecordingFolder(username: username)
                    }
                }) {
                    Label("Open Recordings Folder", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(action: {
                    Task {
                        await manager.refreshChannelStatus(username: username)
                    }
                }) {
                    Label("Refresh Status", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                HStack(spacing: 8) {
                    Button(action: {
                        Task {
                            if info.isActivelyRecording {
                                await manager.stopRecordingThisSession(username: username)
                            } else {
                                await manager.requestManualRecording(username: username)
                            }
                        }
                    }) {
                        Label(
                            info.isActivelyRecording ? "Stop" : "Record",
                            systemImage: info.isActivelyRecording ? "stop.fill" : "record.circle.fill"
                        )
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button(action: {
                        guard let frame = previewCapture.image(thumbnailPath: info.thumbnailPath) else {
                            breakScreenMessage = "The displayed preview frame is unavailable. Try again when a video frame or thumbnail is visible."
                            return
                        }
                        isSavingBreakScreen = true
                        Task {
                            let captured = await manager.captureBreakScreenFromImage(username: username, frame: frame)
                            breakScreenMessage = captured
                                ? "Break screen saved for \(username)."
                                : "Could not save the break screen. It may remain active until restart; check the channel and configuration storage."
                            isSavingBreakScreen = false
                        }
                    }) {
                        Label("Break", systemImage: "photo.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isSavingBreakScreen)
                    .help("Save the displayed video frame or thumbnail as this channel's break-screen template")

                    Button(action: { onEdit?() }) {
                        Label("Edit", systemImage: "pencil")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(role: .destructive) {
                        showingDeleteConfirmation = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let breakScreenMessage {
                    Text(breakScreenMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .onAppear {
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 5_000_000_000)
                                self.breakScreenMessage = nil
                            }
                        }
                }

                Toggle(isOn: Binding(
                    get: { info.isAutoRecordEnabled },
                    set: { _ in
                        Task {
                            await manager.toggleAutoRecord(username: username)
                        }
                    }
                )) {
                    Label("Auto-Record", systemImage: "record.circle")
                }
                .toggleStyle(.switch)
            }
            .padding(.horizontal, sidebarHorizontalInset)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func updateInfo() {
        Task { @MainActor in
            let preservedThumbnailPath = info?.thumbnailPath ?? initialInfo?.thumbnailPath

            if var refreshed = await manager.getChannelInfo(username: username) {
                if refreshed.thumbnailPath == nil,
                   let preservedThumbnailPath,
                   FileManager.default.fileExists(atPath: preservedThumbnailPath) {
                    refreshed.thumbnailPath = preservedThumbnailPath
                }
                info = refreshed

                if shouldRunDetailProbe(for: refreshed) {
                    isDetailProbeInFlight = true
                    lastDetailProbeAt = Date()

                    if let probed = await manager.refreshChannelStatusForDetail(username: username) {
                        info = probed
                    }

                    isDetailProbeInFlight = false
                }
            }

            refreshRecordingsCacheIfNeeded(force: false)
        }
    }

    private func shouldRunDetailProbe(for info: ChannelInfo) -> Bool {
        guard !isDetailProbeInFlight else { return false }
        guard Date().timeIntervalSince(lastDetailProbeAt) >= detailProbeInterval else { return false }

        // Prioritize probing cases where stale online state is most visible in detail view.
        return info.isOnline || info.isWaitingForRecordingSlot || info.liveStreamURL != nil
    }

    @ViewBuilder
    private func recordingsSection(info: ChannelInfo) -> some View {
        let entries = recordingsCache
        let totalDurationSeconds = entries.reduce(0.0) { $0 + $1.durationSeconds }
        let totalSizeBytes = entries.reduce(0) { $0 + $1.fileSizeBytes }
        let recentRecordings = entries
            .sorted { $0.modifiedAt > $1.modifiedAt }
            .prefix(5)
        
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack {
                Text("Recording Stats")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Spacer()
            }

            // Stats row
            if entries.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No recordings found for this channel in the recording ledger")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .italic()
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Total Recordings")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text("\(entries.count)")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Hours Recorded")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text(String(format: "%.1f", totalDurationSeconds / 3600))
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Space Used")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text(recordingSizeText(for: totalSizeBytes))
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(6)

                    // Recent recordings header
                    HStack {
                        Text("Recent Recordings")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .padding(.top, 4)

                    // Recent recordings list
                    if recentRecordings.isEmpty {
                        Text("No recordings")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .italic()
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(recentRecordings), id: \.path) { entry in
                                Button {
                                    onOpenRecording?(entry.path, entries.map(\.path))
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text((entry.path as NSString).lastPathComponent)
                                                .font(.system(.caption, design: .monospaced))
                                                .lineLimit(1)
                                                .frame(maxWidth: .infinity, alignment: .leading)

                                            HStack(spacing: 6) {
                                                Text(recordingStatusLabel(for: entry))
                                                    .font(.caption2)
                                                    .foregroundColor(recordingStatusColor(for: entry))
                                                Text(recordingDateText(for: entry.modifiedAt))
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                                Text(recordingSizeText(for: entry.fileSizeBytes))
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                            }
                                        }

                                        Image(systemName: "chevron.right")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    .padding(.vertical, 2)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // View all recordings button
                    Button(action: {
                        onViewAllRecordings?()
                    }) {
                        HStack {
                            Text("View All Recordings")
                                .frame(maxWidth: .infinity, alignment: .center)
                            Image(systemName: "arrow.right")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    private func refreshRecordingsCacheIfNeeded(force: Bool) {
        guard let info else {
            recordingsCache = []
            lastRecordingsScanKey = ""
            return
        }

        let scanKey = [
            info.username,
            info.filename ?? "",
            String(info.isOnline),
            String(info.isAutoRecordEnabled)
        ].joined(separator: "|")

        if !force, scanKey == lastRecordingsScanKey {
            if Date().timeIntervalSince(lastRecordingsScanAt) < recordingsCacheRefreshInterval {
                return
            }
        }

        lastRecordingsScanKey = scanKey
        lastRecordingsScanAt = Date()
        recordingsScanTask?.cancel()

        let username = info.username
        recordingsScanTask = Task(priority: .utility) {
            let scanned = await manager.getChannelRecordingEntries(username: username, includeMissing: true)
            if Task.isCancelled { return }

            await MainActor.run {
                recordingsCache = scanned
            }
        }
    }

    private func recordingStatusLabel(for entry: RecordingLedgerEntry) -> String {
        if entry.isActive {
            return "Recording"
        }
        if entry.isFinalizing {
            return "Finalizing"
        }
        if entry.status == "completed_invalid" {
            return "Invalid"
        }
        if entry.status == "deleted" {
            return "Deleted"
        }
        if !entry.fileExists {
            return "Missing"
        }
        return entry.status.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func recordingStatusColor(for entry: RecordingLedgerEntry) -> Color {
        if entry.isActive {
            return .green
        }
        if entry.isFinalizing {
            return .orange
        }
        if entry.status == "completed_invalid" {
            return .red
        }
        if entry.status == "deleted" {
            return .secondary
        }
        if !entry.fileExists {
            return .orange
        }
        return .secondary
    }

    private func recordingDateText(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private func recordingSizeText(for bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func responsiveDetailWidth(totalWidth: CGFloat) -> CGFloat {
        let target = totalWidth * 0.29
        return min(max(target, 300), 380)
    }

    private func copyActivityLogs(_ logs: [String]) {
        guard !logs.isEmpty else { return }
        let text = logs.joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @ViewBuilder
    private func previewView(info: ChannelInfo) -> some View {
        ChannelLivePreviewView(
            manager: manager,
            username: username,
            thumbnailPath: info.thumbnailPath,
            isOnline: info.isOnline,
            capture: previewCapture
        )
        .id(username)
    }
}

private struct ChannelLivePreviewView: View {
    let manager: ChannelManager
    let username: String
    let thumbnailPath: String?
    let isOnline: Bool
    @ObservedObject var capture: ChannelPreviewCapture

    @State private var player: AVPlayer?
    @State private var playbackRelay: LocalHLSRelay?
    @State private var relayGeneration = UUID()
    @State private var isStartingRelay = false
    @State private var previewActive = false
    @State private var diagnosticPlaybackStopped = false
    @State private var currentStreamURL: String?
    @State private var failedToPlayObserver: NSObjectProtocol?
    @State private var playbackStalledObserver: NSObjectProtocol?
    @State private var playerItemStatusObserver: NSKeyValueObservation?
    @State private var recoveryTask: Task<Void, Never>?
    @State private var isRecovering = false
    @State private var recoveryAttempts = 0
    @State private var streamUnavailable = false
    @State private var videoAspectRatio: CGFloat = 16 / 9

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
                    .onAppear {
                        player.play()
                    }
                if isRecovering {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Recovering stream...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            } else if let thumbnailPath,
                      FileManager.default.fileExists(atPath: thumbnailPath),
                      let nsImage = NSImage(contentsOfFile: thumbnailPath) {
                ZStack {
                    Color(NSColor.controlBackgroundColor).opacity(0.3)

                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .saturation(isOnline ? 1.0 : 0.0)
                        .opacity(isOnline ? 1.0 : 0.45)
                        .overlay(
                            Group {
                                if !isOnline {
                                    Color.black.opacity(0.2)
                                }
                            }
                        )
                    if isOnline {
                        VStack(spacing: 6) {
                            if !streamUnavailable {
                                ProgressView().controlSize(.small)
                            }
                            Text(streamUnavailable ? "Live stream unavailable" : "Connecting to live stream...")
                                .font(.caption)
                        }
                        .padding(10)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            } else if isOnline {
                ZStack {
                    Rectangle()
                        .fill(Color(NSColor.controlBackgroundColor).opacity(0.5))
                    VStack(spacing: 8) {
                        if streamUnavailable {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.title2)
                                .foregroundColor(.secondary)
                            Text("Live stream unavailable")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text("Close and reopen the channel to try again.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                            Text("Waiting for stream...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            } else {
                ZStack {
                    Rectangle()
                        .fill(Color(NSColor.controlBackgroundColor).opacity(0.3))
                    Image(systemName: "video.slash")
                        .font(.title)
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(videoAspectRatio, contentMode: .fit)
        .clipped()
        .cornerRadius(10)
        .onAppear {
            previewActive = true
            diagnosticPlaybackStopped = false
        }
        .task(id: thumbnailPath) {
            if let thumbnailPath,
               FileManager.default.fileExists(atPath: thumbnailPath),
               let nsImage = NSImage(contentsOfFile: thumbnailPath) {
                let width = nsImage.size.width
                let height = nsImage.size.height
                if width > 0 && height > 0 {
                    // Never let a portrait thumbnail make the preview tall; letterbox it instead.
                    videoAspectRatio = max(width / height, 16 / 9)
                } else {
                    videoAspectRatio = 16 / 9  // Fallback to default
                }
            } else {
                videoAspectRatio = 16 / 9  // Fallback to default
            }
        }
        .task(id: isOnline) {
            guard isOnline else {
                resetPlayerState()
                return
            }

            guard !diagnosticPlaybackStopped else { return }
            recoveryAttempts = 0
            streamUnavailable = false
            let freshURL = await manager.refreshLiveStreamURL(username: username)
            guard !Task.isCancelled, previewActive else { return }
            guard let freshURL else {
                streamUnavailable = true
                return
            }
            await configurePlayerIfNeeded(using: freshURL)
        }
        .onChange(of: isOnline) { _, online in
            if !online {
                resetPlayerState()
            } else if !diagnosticPlaybackStopped {
                streamUnavailable = false
            }
        }
        .onDisappear {
            previewActive = false
            resetPlayerState()
        }
    }

    @MainActor
    private func configurePlayerIfNeeded(using candidateURLString: String, forceReplace: Bool = false) async {
        guard !diagnosticPlaybackStopped else { return }
        guard previewActive, isOnline else {
            resetPlayerState()
            return
        }
        guard let candidateURL = URL(string: candidateURLString),
              ["http", "https"].contains(candidateURL.scheme?.lowercased() ?? ""),
              candidateURL.host != nil else {
            scheduleRecovery(reason: "invalid stream URL")
            return
        }

        if !forceReplace,
           let player,
           player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            return
        }

        guard currentStreamURL != candidateURLString || forceReplace else {
            if player?.timeControlStatus != .playing {
                player?.play()
            }
            return
        }

        let relay: LocalHLSRelay
        guard !isStartingRelay else { return }
        if let existingRelay = playbackRelay {
            relay = existingRelay
        } else {
            isStartingRelay = true
            let generation = relayGeneration
            let newRelay = LocalHLSRelay(httpClient: HTTPClient(config: manager.appConfig), channel: username, consumer: .player)
            playbackRelay = newRelay
            do {
                _ = try await newRelay.start()
                guard generation == relayGeneration, !Task.isCancelled else {
                    newRelay.stop()
                    if generation == relayGeneration {
                        playbackRelay = nil
                        isStartingRelay = false
                    }
                    return
                }
                isStartingRelay = false
                relay = newRelay
            } catch {
                newRelay.stop()
                guard generation == relayGeneration else { return }
                playbackRelay = nil
                isStartingRelay = false
                guard !Task.isCancelled else { return }
                let nsError = error as NSError
                scheduleRecovery(reason: "relay startup failed domain=\(nsError.domain) code=\(nsError.code)")
                return
            }
        }

        let localURL: URL
        do {
            guard let url = URL(string: try relay.localURL(for: candidateURLString)) else {
                throw URLError(.badURL)
            }
            localURL = url
        } catch {
            let nsError = error as NSError
            scheduleRecovery(reason: "relay URL failed domain=\(nsError.domain) code=\(nsError.code)")
            return
        }
        let asset = AVURLAsset(url: localURL)
        let item = AVPlayerItem(asset: asset)

        playerItemStatusObserver?.invalidate()
        playerItemStatusObserver = item.observe(\ .status, options: [.new]) { _, _ in
            Task { @MainActor in
                guard player?.currentItem === item else { return }
                if item.status == .failed {
                    let error = item.error as NSError?
                    scheduleRecovery(reason: "player item failed domain=\(error?.domain ?? "unknown") code=\(error?.code ?? 0)")
                } else if item.status == .readyToPlay {
                    recoveryAttempts = 0
                    await FileLogger.shared.log("[live-player] ready", channel: username)
                    if StreamSessionDiagnostics.enabled {
                        await StreamSessionDiagnostics.shared.event("player_ready", channel: username, source: candidateURLString)
                    }
                }
            }
        }

        if let failedToPlayObserver {
            NotificationCenter.default.removeObserver(failedToPlayObserver)
        }
        failedToPlayObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { note in
            let nsError = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            let reason = "failed to play domain=\(nsError?.domain ?? "unknown") code=\(nsError?.code ?? 0)"
            Task { @MainActor in
                guard player?.currentItem === item else { return }
                scheduleRecovery(reason: reason)
            }
        }

        if let playbackStalledObserver {
            NotificationCenter.default.removeObserver(playbackStalledObserver)
        }
        playbackStalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard player?.currentItem === item else { return }
                scheduleRecovery(reason: "playback stalled")
            }
        }

        let newPlayer = AVPlayer(playerItem: item)
        capture.reset()
        capture.attach(to: item, player: newPlayer)
        newPlayer.isMuted = true
        newPlayer.automaticallyWaitsToMinimizeStalling = true
        newPlayer.play()

        let previousStreamURL = currentStreamURL
        player?.pause()
        player = newPlayer
        currentStreamURL = candidateURLString
        isRecovering = false
        streamUnavailable = false
        Task { await FileLogger.shared.log("[live-player] started", channel: username) }
        if StreamSessionDiagnostics.enabled {
            Task {
                if let previousStreamURL {
                    await StreamSessionDiagnostics.shared.event("player_end", channel: username, source: previousStreamURL)
                }
                await StreamSessionDiagnostics.shared.event("player_start", channel: username, source: candidateURLString)
            }
        }
    }

    @MainActor
    private func scheduleRecovery(reason: String) {
        guard previewActive, isOnline else { return }

        let failureSource = currentStreamURL
        Task {
            await FileLogger.shared.log("[live-player] \(reason)", channel: username, level: "WARN")
            if StreamSessionDiagnostics.enabled, let failureSource {
                await StreamSessionDiagnostics.shared.event("player_failure", channel: username, source: failureSource)
            }
        }
        guard !isRecovering else { return }
        if StreamSessionDiagnostics.enabled {
            Task { await FileLogger.shared.log("[live-player] recovery suppressed in diagnostics", channel: username) }
            diagnosticPlaybackStopped = true
            streamUnavailable = true
            resetPlayerState()
            return
        }
        isRecovering = true
        recoveryAttempts += 1

        if recoveryAttempts >= 4 {
            streamUnavailable = true
            resetPlayerState()
            return
        }

        recoveryTask?.cancel()
        recoveryTask = Task {
            await FileLogger.shared.log("[live-player] recovery requested", channel: username)
            try? await Task.sleep(nanoseconds: 900_000_000)
            if Task.isCancelled { return }

            let refreshed = await manager.refreshLiveStreamURL(username: username)
            if Task.isCancelled { return }
            await FileLogger.shared.log(
                refreshed == nil ? "[live-player] recovery URL unavailable" : "[live-player] recovery URL available",
                channel: username
            )

            guard let refreshed else {
                await MainActor.run {
                    streamUnavailable = true
                    resetPlayerState()
                }
                return
            }

            isRecovering = false
            await configurePlayerIfNeeded(using: refreshed, forceReplace: true)
        }
    }

    @MainActor
    private func resetPlayerState() {
        recoveryTask?.cancel()
        recoveryTask = nil

        if let failedToPlayObserver {
            NotificationCenter.default.removeObserver(failedToPlayObserver)
            self.failedToPlayObserver = nil
        }
        if let playbackStalledObserver {
            NotificationCenter.default.removeObserver(playbackStalledObserver)
            self.playbackStalledObserver = nil
        }
        playerItemStatusObserver?.invalidate()
        playerItemStatusObserver = nil

        if StreamSessionDiagnostics.enabled, let currentStreamURL {
            let username = username
            Task { await StreamSessionDiagnostics.shared.event("player_end", channel: username, source: currentStreamURL) }
        }
        if player != nil {
            Task { await FileLogger.shared.log("[live-player] stopped", channel: username) }
        }
        player?.pause()
        player = nil
        relayGeneration = UUID()
        isStartingRelay = false
        playbackRelay?.stop()
        playbackRelay = nil
        capture.reset()
        currentStreamURL = nil
        isRecovering = false
        videoAspectRatio = 16 / 9  // Reset to default
    }
}

struct RecordingDetailView: View {
    @ObservedObject var manager: ChannelManager
    let recordingPath: String
    let preferredChannelUsername: String?
    let navigationPaths: [String]
    let backLabel: String
    let onBack: () -> Void
    let onOpenChannel: (String) -> Void
    let onSelectRecording: (String, String?) -> Void
    let onOpenTasks: () -> Void
    var onMoveToTrash: ((String) -> Void)? = nil

    @State private var detail: RecordingLedgerDetail?
    @State private var favoriteOverride: Bool?
    @State private var siblingEntries: [RecordingLedgerEntry] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var player: AVPlayer?
    @State private var playerStatusObserver: NSKeyValueObservation?
    @State private var playerLoadTask: Task<Void, Never>?
    @State private var isPreparingPlayer = false
    @State private var playerError: String?
    @State private var posterImage: NSImage?
    @State private var posterLoadTask: Task<Void, Never>?
    @State private var channelThumbnailPath: String?
    @State private var observedMediaDurationSeconds: Double?
    @State private var videoAspectRatio: CGFloat = 16 / 9
    @State private var isTrimEditorActive = false
    @State private var activeEditMode: RecordingEditMode = .trim
    @State private var trimStartSecondsText = ""
    @State private var trimEndSecondsText = ""
    @State private var splitPointSecondsTexts: [String] = []
    @State private var trimErrorMessage: String?
    @State private var trimSaveAsNewFile = false
    @State private var trimPreviewPositionSeconds: Double = 0
    @State private var trimPreviewDurationSeconds: Double = 0
    @State private var trimPreviewTimer: Timer?
    @State private var activeTrimTrackInteraction: TrimTrackInteraction?
    @State private var remuxErrorMessage: String?
    @State private var showingRemuxError = false
    @State private var isOptimizeSheetPresented = false
    @State private var breakScreenMessage: String?
    @State private var isChannelActive = true

    private enum PlayerPreparationError: LocalizedError {
        case timedOut

        var errorDescription: String? {
            switch self {
            case .timedOut:
                return "Video preparation timed out. The file may be very large or partially unreadable."
            }
        }
    }

    private static let metadataDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let eventDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()

    private static let fileSizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private enum TrimTrackInteraction {
        case startHandle(initialStart: Double, fixedEnd: Double)
        case endHandle(fixedStart: Double, initialEnd: Double)
        case selectedRange(initialStart: Double, initialEnd: Double, initialPreview: Double)
        case splitPoint(index: Int, initialPoint: Double)
        case playhead
    }

    private enum RecordingEditMode {
        case trim
        case split
    }

    var body: some View {
        Group {
            if isLoading && detail == nil {
                ProgressView("Loading recording...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let detail {
                recordingDetailBody(detail)
            } else if let loadError {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 38, weight: .medium))
                        .foregroundColor(.orange)
                    Text("Could not load recording")
                        .font(.headline)
                    Text(loadError)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button(backLabel, action: onBack)
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ProgressView("Loading recording...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: recordingPath) {
            await loadRecordingDetail()
        }
        .onDisappear {
            stopTrimPreviewTimer()
            cleanupPlayer()
        }
        .onChange(of: isTrimEditorActive) { _, active in
            if active {
                startTrimPreviewTimer()
            } else {
                stopTrimPreviewTimer()
            }
        }
        .alert("Remux Error", isPresented: $showingRemuxError) {
            Button("OK") { }
        } message: {
            Text(remuxErrorMessage ?? "Unknown error during remux")
        }
        .sheet(isPresented: $isOptimizeSheetPresented) {
            RecordingOptimizationSheet(paths: [recordingPath]) { options in
                onOpenTasks()
                Task {
                    await manager.optimizeRecording(path: recordingPath, options: options)
                }
            }
        }
    }

    @ViewBuilder
    private func recordingDetailBody(_ detail: RecordingLedgerDetail) -> some View {
        GeometryReader { geometry in
            let sideWidth = min(max(geometry.size.width * 0.31, 320), 420)
            let editingContentMaxWidth = min(max(geometry.size.width - 40, 320), 980)
            let editingPlayerMaxHeight = min(max(geometry.size.height * 0.44, 220), 460)

            VStack(alignment: .leading, spacing: 0) {
                header(detail)

                Divider()

                if isTrimEditorActive {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            playerSection(detail, maxVideoHeight: editingPlayerMaxHeight)
                            trimEditorPanel

                            GroupBox {
                                HStack(spacing: 12) {
                                    Text("Editing")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    statusBadge(label: detail.fileExtension.uppercased(), color: .accentColor)
                                    Spacer(minLength: 0)
                                    Text(URL(fileURLWithPath: detail.path).lastPathComponent)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 2)
                            }
                        }
                        .frame(maxWidth: editingContentMaxWidth, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(20)
                    }
                } else {
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 16) {
                            playerSection(detail)
                            eventsSection(detail)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                metadataSection(detail)
                                metricsSection(detail)
                                fileSection(detail)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 2)
                        }
                        .frame(width: sideWidth)
                    }
                    .padding(20)
                }
            }
        }
    }

    @ViewBuilder
    private func header(_ detail: RecordingLedgerDetail) -> some View {
        let isFavorite = favoriteOverride ?? detail.isFavorite

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Button {
                            let newFavorite = !isFavorite
                            Task {
                                guard await manager.setRecordingFavorite(
                                    path: detail.path,
                                    isFavorite: newFavorite
                                ) else { return }
                                favoriteOverride = newFavorite
                            }
                        } label: {
                            Image(systemName: isFavorite ? "star.fill" : "star")
                                .foregroundStyle(isFavorite ? Color.yellow : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(isFavorite ? "Remove from favorites" : "Add to favorites")
                        .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")

                        Text(URL(fileURLWithPath: detail.path).lastPathComponent)
                            .font(.title2.weight(.semibold))
                            .lineLimit(1)
                    }

                    HStack(spacing: 8) {
                        Text(detail.channelUsername)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        statusBadge(label: recordingStatusLabel(detail), color: recordingStatusColor(detail))
                        statusBadge(label: detail.fileExtension.uppercased(), color: .accentColor)
                        if detail.isRemuxed {
                            statusBadge(label: "Remuxed", color: .mint)
                        }
                        if detail.isBackfilled {
                            statusBadge(label: "Backfilled", color: .secondary)
                        }
                    }
                }

                Spacer(minLength: 0)

                HStack(spacing: 8) {
                    Button(backLabel, action: onBack)
                        .buttonStyle(.bordered)

                    Button {
                        onOpenChannel(detail.channelUsername)
                    } label: {
                        Label(isChannelActive ? "Open Channel" : "Channel Deleted", systemImage: "person.crop.square")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isChannelActive)
                    .help(isChannelActive ? "Open this channel" : "This channel was deleted; its recordings remain available.")

                    Button {
                        selectSibling(offset: -1)
                    } label: {
                        Label("Previous", systemImage: "chevron.left")
                    }
                    .buttonStyle(.bordered)
                    .disabled(previousSiblingPath == nil)

                    Button {
                        selectSibling(offset: 1)
                    } label: {
                        Label("Next", systemImage: "chevron.right")
                    }
                    .buttonStyle(.bordered)
                    .disabled(nextSiblingPath == nil)
                }
            }

            HStack(spacing: 8) {
                if shouldAllowPlayback(detail) {
                    Button {
                        togglePlayback()
                    } label: {
                        Label(isPlayerPlaying ? "Pause" : "Play", systemImage: isPlayerPlaying ? "pause.fill" : "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(player == nil)

                    Button {
                        guard let player else { return }
                        player.pause()
                        let captureTime = player.currentTime()
                        Task {
                            let captured = await manager.captureBreakScreenFromRecording(
                                username: detail.channelUsername,
                                path: detail.path,
                                at: captureTime
                            )
                            breakScreenMessage = captured
                                ? "Break screen saved for \(detail.channelUsername)."
                                : "Could not capture this recording frame."
                        }
                    } label: {
                        Label("Break", systemImage: "photo.badge.plus")
                    }
                    .buttonStyle(.bordered)
                    .disabled(player == nil || !isChannelActive)
                    .help("Use the current video frame as this channel's break-screen template")

                    Button {
                        reloadPlayer()
                    } label: {
                        Label("Reload Video", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .disabled(isPreparingPlayer || !detail.fileExists)
                }

                Button {
                    revealRecordingInFinder(detail.path)
                } label: {
                    Label("Reveal File", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .disabled(!detail.fileExists)

                Button {
                    openRecordingFolder(detail.path)
                } label: {
                    Label("Open Folder", systemImage: "folder.badge.gearshape")
                }
                .buttonStyle(.bordered)

                Button {
                    prepareTrimForm(detail, mode: .split)
                } label: {
                    Label("Split", systemImage: "scissors")
                }
                .buttonStyle(.bordered)
                .disabled(!canTrim(detail))

                Button {
                    prepareTrimForm(detail, mode: .trim)
                } label: {
                    Label(isTrimEditorActive ? "Done Editing" : "Trim", systemImage: isTrimEditorActive ? "checkmark.circle" : "scissors")
                }
                .buttonStyle(.bordered)
                .disabled(!canTrim(detail))

                Button {
                    startRemuxWithAudioSyncCorrection(detail)
                } label: {
                    Label("Repair", systemImage: "waveform.badge.exclamationmark")
                }
                .buttonStyle(.bordered)
                .disabled(!detail.fileExists)

                Button {
                    isOptimizeSheetPresented = true
                } label: {
                    Label("Optimize", systemImage: "leaf.arrow.triangle.circlepath")
                }
                .buttonStyle(.bordered)
                .disabled(!shouldAllowPlayback(detail))

                Button(role: .destructive) {
                    moveRecordingToTrash(detail)
                } label: {
                    Label("Move To Trash", systemImage: "trash")
                }
                .buttonStyle(.bordered)

                if let breakScreenMessage {
                    Text(breakScreenMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private func playerSection(_ detail: RecordingLedgerDetail, maxVideoHeight: CGFloat? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(shouldAllowPlayback(detail) ? "Playback" : "Preview")
                .font(.headline)

            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(NSColor.controlBackgroundColor).opacity(0.4))

                if let posterImage {
                    Image(nsImage: posterImage)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .opacity(player == nil ? 0.95 : 0.75)
                }

                if player == nil, posterImage != nil {
                    Rectangle()
                        .fill(Color.black.opacity(0.26))
                        .background(.ultraThinMaterial)
                }

                if let player {
                    RecordingPlayerView(player: player, videoGravity: .resizeAspectFill)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if let playerError, player == nil {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                            .foregroundColor(.orange)
                        Text(playerError)
                            .font(.caption)
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if isPreparingPlayer, player == nil {
                    VStack(spacing: 10) {
                        ProgressView("Preparing video...")
                            .tint(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if !detail.fileExists, player == nil {
                    VStack(spacing: 10) {
                        Image(systemName: "tray")
                            .font(.title2)
                            .foregroundColor(.white)
                        Text("The recording file is missing from disk.")
                            .font(.caption)
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if !shouldAllowPlayback(detail), player == nil {
                    VStack(spacing: 10) {
                        Image(systemName: detail.isFinalizing ? "hourglass" : "record.circle")
                            .font(.title2)
                            .foregroundColor(.white)
                        Text(detail.isFinalizing
                                ? "Finalization is still in progress. Playback will be available when the file is complete."
                                : detail.status == "completed_invalid" || detail.status == "completed_with_remux_warning"
                                    ? "This recording needs repair. Playback is disabled to avoid probing a damaged media file."
                                    : "This recording is still in progress. Playback is disabled until the file is finalized.")
                            .font(.caption)
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if player == nil {
                    VStack(spacing: 10) {
                        Image(systemName: "video")
                            .font(.title2)
                            .foregroundColor(.white)
                        Text("Poster image is shown first. Press Play when ready.")
                            .font(.caption)
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(videoAspectRatio, contentMode: .fit)
            .modifier(TrimPlayerHeightLimit(maxVideoHeight: maxVideoHeight))

            if let playerError {
                Text(playerError)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private func eventsSection(_ detail: RecordingLedgerDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Recording Events")
                    .font(.subheadline)
                Spacer(minLength: 0)
                Text("\(detail.events.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if detail.events.isEmpty {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(NSColor.controlBackgroundColor).opacity(0.32))
                    .overlay(
                        Text("No recording events captured for this entry.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    )
                    .frame(height: 108)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(detail.events.prefix(120)) { event in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    statusBadge(label: event.level.uppercased(), color: eventLevelColor(event.level))
                                    Text(Self.eventDateFormatter.string(from: event.createdAt))
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                    Text(event.eventType)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }

                                Text(event.message)
                                    .font(.caption2)
                                    .foregroundColor(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .textSelection(.enabled)

                                if let metadataJSON = event.metadataJSON, !metadataJSON.isEmpty {
                                    Text(metadataJSON)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color(NSColor.textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
                .frame(height: 168)
            }
        }
    }

    @ViewBuilder
    private func metadataSection(_ detail: RecordingLedgerDetail) -> some View {
        let recordingPeriod: Double? = {
            guard let s = detail.startedAt, let e = detail.endedAt else { return nil }
            let v = e.timeIntervalSince(s)
            return v > 0 ? v : nil
        }()
        let durationDelta: Double? = observedMediaDurationSeconds.map { $0 - detail.durationSeconds }
        let deltaAbsSignificant = durationDelta.map { abs($0) > 5 } ?? false

        detailCard(title: "Metadata") {
            metadataRow("Channel", detail.channelUsername)
            metadataRow("Status", recordingStatusLabel(detail))
            metadataRow("Format", detail.fileExtension.uppercased())
            metadataRow("Duration", formatDuration(detail.durationSeconds))
            if let observed = observedMediaDurationSeconds {
                metadataRow("Media Duration", formatDuration(observed))
            }
            if let period = recordingPeriod {
                metadataRow("Recording Period", formatDuration(period))
            }
            if let delta = durationDelta {
                metadataRow("Duration Delta", formatSignedDuration(delta), valueColor: deltaAbsSignificant ? .red : .primary)
                metadataRow("Duration Audit",
                    deltaAbsSignificant
                        ? "Mismatch (\(formatDuration(abs(delta))) delta)"
                        : "OK",
                    valueColor: deltaAbsSignificant ? .red : .green)
            } else {
                metadataRow("Duration Audit", "Unavailable", valueColor: .secondary)
            }
            metadataRow("File Size", Self.fileSizeFormatter.string(fromByteCount: detail.fileSizeBytes))
            metadataRow("Audio", audioPresenceLabel(detail.audioPresent))
            metadataRow("Started", formatOptionalDate(detail.startedAt))
            metadataRow("Ended", formatOptionalDate(detail.endedAt))
            metadataRow("Modified", formatOptionalDate(detail.fileLastModifiedAt))
            metadataRow("Last Seen", formatOptionalDate(detail.fileLastSeenAt))
            metadataRow("Missing Since", formatOptionalDate(detail.missingSince))
            metadataRow("First Person", formatOptionalDate(detail.firstPersonDetectedAt))
            metadataRow("Last Person", formatOptionalDate(detail.lastPersonDetectedAt))
            metadataRow("Remuxed At", formatOptionalDate(detail.remuxedAt))
        }
    }

    @ViewBuilder
    private func metricsSection(_ detail: RecordingLedgerDetail) -> some View {
        detailCard(title: "Runtime Counters") {
            metadataRow("No Person Duration", formatNoPersonDuration(detail.noPersonDurationSeconds))
            metadataRow("Segment Retries", "\(detail.segmentRetryCount)")
            metadataRow("Consecutive Failures", "\(detail.consecutiveSegmentFailures)")
            metadataRow("Cloudflare Blocks", "\(detail.cloudflareBlockCount)")
            metadataRow("Timeline Mismatches", "\(detail.timelineMismatchCount)")
            metadataRow("File Exists", detail.fileExists ? "Yes" : "No")
            metadataRow("Backfilled", detail.isBackfilled ? "Yes" : "No")
            metadataRow("Remuxed", detail.isRemuxed ? "Yes" : "No")
        }
    }

    @ViewBuilder
    private func fileSection(_ detail: RecordingLedgerDetail) -> some View {
        detailCard(title: "Paths") {
            metadataBlock("File Path", detail.path)
            if let workingFilePath = detail.workingFilePath, !workingFilePath.isEmpty {
                metadataBlock("Working File", workingFilePath)
            }
        }
    }

    @ViewBuilder
    private func detailCard(title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline)
                .fontWeight(.semibold)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.34))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func metadataRow(_ title: String, _ value: String, valueColor: Color = .primary) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(title)
                .font(.system(.caption, design: .default))
                .foregroundColor(.secondary)
                .frame(width: 100, alignment: .leading)
            Text(value)
                .font(.system(.caption, design: .default))
                .foregroundColor(valueColor)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func formatSignedDuration(_ seconds: Double) -> String {
        let prefix = seconds < 0 ? "-" : "+"
        return "\(prefix)\(formatDuration(abs(seconds)))"
    }

    @ViewBuilder
    private func metadataBlock(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(.caption, design: .default))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func loadRecordingDetail() async {
        isLoading = true
        loadError = nil
        favoriteOverride = nil
        breakScreenMessage = nil
        observedMediaDurationSeconds = nil

        playerLoadTask?.cancel()
        await MainActor.run {
            cleanupPlayer()
            posterLoadTask?.cancel()
            posterImage = nil
            channelThumbnailPath = nil
        }

        guard let loadedDetail = await manager.getRecordingDetail(path: recordingPath) else {
            await MainActor.run {
                detail = nil
                siblingEntries = []
                loadError = "No ledger entry was found for this recording."
                isLoading = false
                cleanupPlayer()
            }
            return
        }

        let fallbackUsername = preferredChannelUsername ?? ""
        let channelUsername = loadedDetail.channelUsername.isEmpty ? fallbackUsername : loadedDetail.channelUsername
        async let siblingsTask: [RecordingLedgerEntry] = channelUsername.isEmpty
            ? []
            : manager.getChannelRecordingEntries(username: channelUsername, includeMissing: true)
        async let channelThumbnailTask: String? = channelUsername.isEmpty
            ? nil
            : manager.getChannelThumbnailPath(username: channelUsername)
        let channelIsActive = !channelUsername.isEmpty
            && manager.hasActiveChannel(username: channelUsername)

        let siblings = await siblingsTask
        let resolvedChannelThumbnailPath = await channelThumbnailTask
        let observedDuration = await resolveObservedMediaDurationSeconds(for: loadedDetail)

        if Task.isCancelled { return }

        await MainActor.run {
            detail = loadedDetail
            siblingEntries = siblings
            isChannelActive = channelIsActive
            channelThumbnailPath = resolvedChannelThumbnailPath
            observedMediaDurationSeconds = observedDuration ?? loadedDetail.mediaDurationSeconds
            isLoading = false
        }

        let requestedPath = recordingPath
        loadPoster(for: loadedDetail, requestedPath: requestedPath)

        guard shouldAllowPlayback(loadedDetail) else {
            await MainActor.run {
                playerError = nil
            }
            return
        }

        playerLoadTask = Task {
            await preparePlayer(for: loadedDetail, requestedPath: requestedPath)
        }
    }

    private func resolveVideoAspectRatio(for asset: AVURLAsset) async -> CGFloat {
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let videoTrack = tracks.first else {
                return 16.0 / 9.0
            }

            let naturalSize = try await videoTrack.load(.naturalSize)
            let preferredTransform = try await videoTrack.load(.preferredTransform)
            let size = naturalSize.applying(preferredTransform)
            let width = abs(size.width)
            let height = abs(size.height)
            return width > 0 && height > 0 ? width / height : 16.0 / 9.0
        } catch {
            return 16.0 / 9.0
        }
    }

    private func preparePlayer(for detail: RecordingLedgerDetail, requestedPath: String) async {
        let normalizedRequestedPath = normalizedPath(requestedPath)

        // Reset player state directly — do NOT call cleanupPlayer() here because that would
        // cancel playerLoadTask, which IS this task, making Task.isCancelled true for all
        // subsequent awaits and leaving isPreparingPlayer stuck at true forever.
        await MainActor.run {
            playerStatusObserver?.invalidate()
            playerStatusObserver = nil
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            playerError = nil
            isPreparingPlayer = false
        }

        guard detail.fileExists else {
            await MainActor.run {
                playerError = "Playback is unavailable because the file is missing from disk."
            }
            return
        }

        let fileURL = URL(fileURLWithPath: (detail.path as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            await MainActor.run {
                playerError = "Playback is unavailable because the file no longer exists at the stored path."
            }
            return
        }

        await MainActor.run {
            isPreparingPlayer = true
        }

        let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])

        do {
            let isReadable = try await loadIsReadableWithTimeout(asset, timeoutSeconds: 18)
            if Task.isCancelled { return }

            guard isReadable else {
                await MainActor.run {
                    playerError = "The media file is not readable by AVFoundation."
                    isPreparingPlayer = false
                }
                return
            }

            let resolvedAspectRatio = await resolveVideoAspectRatio(for: asset)

            await MainActor.run {
                guard normalizedPath(recordingPath) == normalizedRequestedPath else { return }

                let item = AVPlayerItem(asset: asset)
                playerStatusObserver = item.observe(\.status, options: [.initial, .new]) { item, _ in
                    Task { @MainActor in
                        if item.status == .failed {
                            playerError = item.error?.localizedDescription ?? "Playback failed while preparing the video."
                        }
                    }
                }

                videoAspectRatio = resolvedAspectRatio

                let newPlayer = AVPlayer(playerItem: item)
                newPlayer.pause()
                player = newPlayer
                isPreparingPlayer = false
            }
        } catch {
            // Always clear isPreparingPlayer, even on cancellation — otherwise the UI freezes.
            let wasCancelled = Task.isCancelled
            await MainActor.run {
                isPreparingPlayer = false
                if !wasCancelled {
                    playerError = error.localizedDescription
                }
            }
        }
    }

    @MainActor
    private func reloadPlayer() {
        guard let detail, shouldAllowPlayback(detail) else { return }
        playerLoadTask?.cancel()
        let requestedPath = recordingPath
        playerLoadTask = Task {
            await preparePlayer(for: detail, requestedPath: requestedPath)
        }
    }

    private func cleanupPlayer() {
        playerLoadTask?.cancel()
        playerLoadTask = nil
        playerStatusObserver?.invalidate()
        playerStatusObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPreparingPlayer = false
        playerError = nil
        videoAspectRatio = 16 / 9  // Reset to default
    }

    private var effectiveNavigationPaths: [String] {
        let explicitPaths = Array(NSOrderedSet(array: navigationPaths).compactMap { $0 as? String })
        if explicitPaths.contains(recordingPath) {
            return explicitPaths
        }

        let siblingPaths = siblingEntries.map(\.path)
        if siblingPaths.contains(recordingPath) {
            return siblingPaths
        }

        if !explicitPaths.isEmpty {
            return explicitPaths
        }

        return recordingPath.isEmpty ? [] : [recordingPath]
    }

    private func loadPoster(for detail: RecordingLedgerDetail, requestedPath: String) {
        let normalizedRequestedPath = normalizedPath(requestedPath)
        posterLoadTask?.cancel()
        posterLoadTask = Task {
            let posterPath = await resolvePosterPath(for: detail)
            if Task.isCancelled { return }
            let image = await loadImage(atPath: posterPath)
            if Task.isCancelled { return }

            await MainActor.run {
                guard normalizedPath(recordingPath) == normalizedRequestedPath else { return }
                posterImage = image
            }
        }
    }

    private func resolvePosterPath(for detail: RecordingLedgerDetail) async -> String? {
        if let channelThumbnailPath,
           FileManager.default.fileExists(atPath: channelThumbnailPath) {
            return channelThumbnailPath
        }

        guard detail.fileExists else { return nil }

        let resolvedWorkingFilePath = detail.workingFilePath.map { ($0 as NSString).expandingTildeInPath }
        let hasWorkingFile = resolvedWorkingFilePath.map { FileManager.default.fileExists(atPath: $0) } ?? false

        let item = RecordingLibraryItem(
            path: detail.path,
            filename: URL(fileURLWithPath: detail.path).lastPathComponent,
            channelName: detail.channelUsername,
            isChannelActive: isChannelActive,
            isFavorite: detail.isFavorite,
            recordingStatus: detail.status,
            fileExtension: detail.fileExtension,
            sizeBytes: detail.fileSizeBytes,
            durationSeconds: detail.durationSeconds,
            mediaDurationSeconds: detail.mediaDurationSeconds,
            mediaDurationCheckedAt: detail.mediaDurationCheckedAt,
            startedAt: detail.startedAt,
            endedAt: detail.endedAt,
            modifiedAt: detail.fileLastModifiedAt ?? detail.fileLastSeenAt ?? Date(),
            thumbnailSourcePath: shouldAllowPlayback(detail) ? detail.path : nil,
            channelThumbnailPath: channelThumbnailPath,
            isInProgress: detail.isActive || detail.isFinalizing,
            isActivelyFinalizing: detail.isFinalizing,
            isMissing: !detail.fileExists && !detail.isActive && !detail.isFinalizing,
            isPreviewable: detail.fileExists,
            isOpenable: detail.fileExists || hasWorkingFile
        )

        return await RecordingThumbnailStore.shared.thumbnailPath(for: item)
    }

    private func loadImage(atPath path: String?) async -> NSImage? {
        guard let path else { return nil }

        let expandedPath = (path as NSString).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: expandedPath)
        let data = await Task.detached(priority: .utility) {
            try? Data(contentsOf: fileURL, options: [.mappedIfSafe])
        }.value

        guard let data else { return nil }
        return NSImage(data: data)
    }

    private func normalizedPath(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    private func shouldAllowPlayback(_ detail: RecordingLedgerDetail) -> Bool {
        detail.fileExists
            && !detail.isActive
            && !detail.isFinalizing
            && detail.status != "completed_invalid"
            && detail.status != "completed_with_remux_warning"
    }

    private func loadIsReadableWithTimeout(_ asset: AVURLAsset, timeoutSeconds: Double) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await asset.load(.isReadable)
            }

            group.addTask {
                let delay = UInt64(max(timeoutSeconds, 1) * 1_000_000_000)
                try await Task.sleep(nanoseconds: delay)
                throw PlayerPreparationError.timedOut
            }

            guard let first = try await group.next() else {
                throw PlayerPreparationError.timedOut
            }

            group.cancelAll()
            return first
        }
    }

    private func resolveObservedMediaDurationSeconds(for detail: RecordingLedgerDetail) async -> Double? {
        guard shouldAllowPlayback(detail) else { return detail.mediaDurationSeconds }

        let fileURL = URL(fileURLWithPath: (detail.path as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }

        let asset = AVURLAsset(url: fileURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        do {
            let duration = try await loadDurationWithTimeout(asset, timeoutSeconds: 8)
            let seconds = CMTimeGetSeconds(duration)
            guard seconds.isFinite, seconds > 0 else {
                return detail.mediaDurationSeconds
            }
            await manager.updateRecordingMediaDuration(path: detail.path, mediaDurationSeconds: seconds)
            return seconds
        } catch {
            return detail.mediaDurationSeconds
        }
    }

    private func loadDurationWithTimeout(_ asset: AVURLAsset, timeoutSeconds: Double) async throws -> CMTime {
        try await withThrowingTaskGroup(of: CMTime.self) { group in
            group.addTask {
                try await asset.load(.duration)
            }

            group.addTask {
                let delay = UInt64(max(timeoutSeconds, 1) * 1_000_000_000)
                try await Task.sleep(nanoseconds: delay)
                throw PlayerPreparationError.timedOut
            }

            guard let first = try await group.next() else {
                throw PlayerPreparationError.timedOut
            }

            group.cancelAll()
            return first
        }
    }

    private var currentNavigationIndex: Int? {
        effectiveNavigationPaths.firstIndex(of: recordingPath)
    }

    private var previousSiblingPath: String? {
        guard let currentNavigationIndex, currentNavigationIndex > 0 else { return nil }
        return effectiveNavigationPaths[currentNavigationIndex - 1]
    }

    private var nextSiblingPath: String? {
        guard let currentNavigationIndex,
              currentNavigationIndex < effectiveNavigationPaths.count - 1 else { return nil }
        return effectiveNavigationPaths[currentNavigationIndex + 1]
    }

    private func selectSibling(offset: Int) {
        guard let currentNavigationIndex else { return }
        let nextIndex = currentNavigationIndex + offset
        guard effectiveNavigationPaths.indices.contains(nextIndex) else { return }

        let nextPath = effectiveNavigationPaths[nextIndex]
        let nextChannel = siblingEntries.first(where: { $0.path == nextPath })?.channelUsername
        onSelectRecording(nextPath, nextChannel)
    }

    private func togglePlayback() {
        guard let player else { return }
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.play()
        }
    }

    private var isPlayerPlaying: Bool {
        player?.timeControlStatus == .playing
    }

    private func revealRecordingInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    private var trimEditorPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(activeEditMode == .split ? "Split Recording" : "Trim Recording")
                    .font(.headline)
                Text(activeEditMode == .split ? "Choose cut points; each section becomes a separate file and the original is kept." : "Edit in place while watching the preview.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
            }

            if activeEditMode == .split {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("Cut points (s)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    ForEach(splitPointSecondsTexts.indices, id: \.self) { index in
                        HStack(spacing: 4) {
                            TextField("60", text: $splitPointSecondsTexts[index])
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 82)
                                .onSubmit {
                                    sortSplitPointFields()
                                }
                            Button {
                                splitPointSecondsTexts.remove(at: index)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .foregroundColor(.secondary)
                            .accessibilityLabel("Remove cut point \(index + 1)")
                        }
                    }
                    Button {
                        addSplitPoint(at: trimPreviewPositionSeconds)
                    } label: {
                        Label("Add at Playhead", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Start (s)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("0", text: $trimStartSecondsText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("End (s)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("120", text: $trimEndSecondsText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                    }

                    Toggle("Save as new file", isOn: $trimSaveAsNewFile)
                        .font(.caption)

                    Spacer(minLength: 0)
                }
            }

            if trimPreviewDurationSeconds > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text("Scrubber")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("\(formatTrimSeconds(trimPreviewPositionSeconds)) / \(formatTrimSeconds(trimPreviewDurationSeconds))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer(minLength: 0)
                    }

                    if activeEditMode == .split {
                        splitMarkerTrack
                    } else {
                        trimRangeMarkerTrack
                    }

                    Text(activeEditMode == .split
                        ? "Drag cut points or the playhead. Add more points to create more than two parts."
                        : "Drag the start/end handles or the playhead directly. Type values only if you need precise fallback edits.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            } else {
                Text("Playback preview is still preparing. Use Reload Video in the header if needed.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if let trimErrorMessage, !trimErrorMessage.isEmpty {
                Text(trimErrorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            HStack {
                Button("Cancel Editing") {
                    isTrimEditorActive = false
                }

                Spacer(minLength: 0)

                Button {
                    applyTrim()
                } label: {
                    Text(activeEditMode == .split
                        ? "Split into \(splitPointSecondsTexts.count + 1) Files"
                        : (trimSaveAsNewFile ? "Trim & Save As New" : "Trim & Replace"))
                }
                .buttonStyle(.borderedProminent)
                .disabled(activeEditMode == .split && splitPointSecondsTexts.isEmpty)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.34))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var trimRangeMarkerTrack: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let range = resolvedTrimRangeSeconds
            let startX = width * (range.start / trimPreviewDurationSeconds)
            let endX = width * (range.end / trimPreviewDurationSeconds)
            let current = min(max(trimPreviewPositionSeconds, 0), trimPreviewDurationSeconds)
            let currentX = width * (current / trimPreviewDurationSeconds)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                    .frame(height: 8)

                Capsule()
                    .fill(Color.accentColor.opacity(0.34))
                    .frame(width: max(endX - startX, 2), height: 8)
                    .offset(x: startX)

                Circle()
                    .fill(Color.accentColor)
                    .overlay(Circle().stroke(Color(NSColor.windowBackgroundColor), lineWidth: 1))
                    .frame(width: 12, height: 12)
                    .offset(x: min(max(startX - 6, 0), max(width - 12, 0)))

                Circle()
                    .fill(Color.accentColor)
                    .overlay(Circle().stroke(Color(NSColor.windowBackgroundColor), lineWidth: 1))
                    .frame(width: 12, height: 12)
                    .offset(x: min(max(endX - 6, 0), max(width - 12, 0)))

                Rectangle()
                    .fill(Color.primary.opacity(0.85))
                    .frame(width: 2, height: 16)
                    .offset(x: max(currentX - 1, 0))

                Circle()
                    .fill(Color.primary)
                    .frame(width: 8, height: 8)
                    .offset(x: max(currentX - 4, 0), y: -7)

                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                handleTrimTrackDragChanged(
                                    startLocationX: value.startLocation.x,
                                    startLocationY: value.startLocation.y,
                                    currentLocationX: value.location.x,
                                    translationX: value.translation.width,
                                    trackWidth: width
                                )
                            }
                            .onEnded { _ in
                                finishTrimTrackInteraction()
                            }
                    )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: 24)
        .accessibilityHidden(true)
    }

    private var splitMarkerTrack: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let points = resolvedSplitPointsSeconds
            let current = min(max(trimPreviewPositionSeconds, 0), trimPreviewDurationSeconds)
            let currentX = width * (current / trimPreviewDurationSeconds)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                    .frame(height: 8)

                ForEach(points.indices, id: \.self) { index in
                    let pointX = width * (points[index] / trimPreviewDurationSeconds)
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 3, height: 22)
                        .overlay(
                            Text("\(index + 1)")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 3)
                                .background(Circle().fill(Color.accentColor))
                                .offset(y: -13)
                        )
                        .offset(x: pointX - 1.5)
                }

                Rectangle()
                    .fill(Color.primary.opacity(0.85))
                    .frame(width: 2, height: 16)
                    .offset(x: max(currentX - 1, 0))

                Circle()
                    .fill(Color.primary)
                    .frame(width: 8, height: 8)
                    .offset(x: max(currentX - 4, 0), y: -7)

                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                handleSplitTrackDragChanged(
                                    startLocationX: value.startLocation.x,
                                    currentLocationX: value.location.x,
                                    translationX: value.translation.width,
                                    trackWidth: width
                                )
                            }
                            .onEnded { _ in
                                finishTrimTrackInteraction()
                            }
                    )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: 32)
        .accessibilityHidden(true)
    }

    private var resolvedSplitPointsSeconds: [Double] {
        splitPointSecondsTexts.compactMap { raw in
            guard let value = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  value.isFinite,
                  value > 0,
                  value < trimPreviewDurationSeconds else {
                return nil
            }
            return value
        }.sorted()
    }

    private var resolvedTrimRangeSeconds: (start: Double, end: Double) {
        guard trimPreviewDurationSeconds > 0 else { return (start: 0, end: 0) }

        let defaultStart = 0.0
        let defaultEnd = trimPreviewDurationSeconds

        let startRaw = trimStartSecondsText.trimmingCharacters(in: .whitespacesAndNewlines)
        let endRaw = trimEndSecondsText.trimmingCharacters(in: .whitespacesAndNewlines)

        let start = Double(startRaw) ?? defaultStart
        let end = Double(endRaw) ?? defaultEnd

        let clampedStart = min(max(start, 0), trimPreviewDurationSeconds)
        let clampedEnd = min(max(end, 0), trimPreviewDurationSeconds)

        let minGap = min(0.1, max(trimPreviewDurationSeconds / 1000, 0.01))
        if clampedEnd - clampedStart <= minGap {
            let adjustedEnd = min(trimPreviewDurationSeconds, clampedStart + minGap)
            if adjustedEnd - clampedStart > minGap / 2 {
                return (start: clampedStart, end: adjustedEnd)
            }
            let adjustedStart = max(0, clampedEnd - minGap)
            return (start: adjustedStart, end: clampedEnd)
        }

        return (start: clampedStart, end: clampedEnd)
    }

    private func handleTrimTrackDragChanged(startLocationX: CGFloat, startLocationY: CGFloat, currentLocationX: CGFloat, translationX: CGFloat, trackWidth: CGFloat) {
        let range = resolvedTrimRangeSeconds
        let startX = CGFloat(range.start / max(trimPreviewDurationSeconds, 0.0001)) * trackWidth
        let endX = CGFloat(range.end / max(trimPreviewDurationSeconds, 0.0001)) * trackWidth
        let playhead = clampedTrimPreviewPosition()
        let playheadX = CGFloat(playhead / max(trimPreviewDurationSeconds, 0.0001)) * trackWidth
        let handleY: CGFloat = 12
        let playheadY: CGFloat = 5
        let handleHitRadius: CGFloat = 14
        let playheadHitRadius: CGFloat = 12

        if activeTrimTrackInteraction == nil {
            let startDistance = hypot(startLocationX - startX, startLocationY - handleY)
            let endDistance = hypot(startLocationX - endX, startLocationY - handleY)
            let playheadDistance = hypot(startLocationX - playheadX, startLocationY - playheadY)

            if playheadDistance <= playheadHitRadius && playheadDistance <= min(startDistance, endDistance) {
                activeTrimTrackInteraction = .playhead
            } else if startDistance <= handleHitRadius && startDistance <= endDistance {
                activeTrimTrackInteraction = .startHandle(initialStart: range.start, fixedEnd: range.end)
            } else if endDistance <= handleHitRadius {
                activeTrimTrackInteraction = .endHandle(fixedStart: range.start, initialEnd: range.end)
            } else if startLocationX >= startX && startLocationX <= endX {
                activeTrimTrackInteraction = .selectedRange(initialStart: range.start, initialEnd: range.end, initialPreview: playhead)
            } else {
                activeTrimTrackInteraction = .playhead
            }
        }

        guard let activeTrimTrackInteraction else { return }

        switch activeTrimTrackInteraction {
        case let .startHandle(initialStart, fixedEnd):
            let seconds = initialStart + trimSeconds(forDelta: translationX, trackWidth: trackWidth)
            let clampedStart = min(max(seconds, 0), max(fixedEnd - trimMinimumGapSeconds, 0))
            setTrimRange(start: clampedStart, end: fixedEnd)
            trimPreviewPositionSeconds = clampedStart
            seekTrimPreview(to: clampedStart)

        case let .endHandle(fixedStart, initialEnd):
            let seconds = initialEnd + trimSeconds(forDelta: translationX, trackWidth: trackWidth)
            let clampedEnd = max(min(seconds, trimPreviewDurationSeconds), min(fixedStart + trimMinimumGapSeconds, trimPreviewDurationSeconds))
            setTrimRange(start: fixedStart, end: clampedEnd)
            trimPreviewPositionSeconds = clampedEnd
            seekTrimPreview(to: clampedEnd)

        case let .selectedRange(initialStart, initialEnd, initialPreview):
            let deltaSeconds = trimSeconds(forDelta: translationX, trackWidth: trackWidth)
            let widthSeconds = initialEnd - initialStart
            var newStart = initialStart + deltaSeconds
            var newEnd = initialEnd + deltaSeconds

            if newStart < 0 {
                newEnd -= newStart
                newStart = 0
            }
            if newEnd > trimPreviewDurationSeconds {
                let overflow = newEnd - trimPreviewDurationSeconds
                newStart -= overflow
                newEnd = trimPreviewDurationSeconds
            }
            if newEnd - newStart < widthSeconds {
                newEnd = min(trimPreviewDurationSeconds, newStart + widthSeconds)
            }

            setTrimRange(start: newStart, end: newEnd)
            let preview = min(max(initialPreview + deltaSeconds, newStart), newEnd)
            trimPreviewPositionSeconds = preview
            seekTrimPreview(to: preview)

        case .playhead:
            let seconds = clampedSecondsToTrimRange(trimSeconds(for: currentLocationX, trackWidth: trackWidth))
            trimPreviewPositionSeconds = seconds
            seekTrimPreview(to: seconds)
        case .splitPoint:
            break
        }
    }

    private func handleSplitTrackDragChanged(startLocationX: CGFloat, currentLocationX: CGFloat, translationX: CGFloat, trackWidth: CGFloat) {
        let points = resolvedSplitPointsSeconds
        if activeTrimTrackInteraction == nil {
            let pointHit = points.enumerated().min { lhs, rhs in
                let lhsX = CGFloat(lhs.element / max(trimPreviewDurationSeconds, 0.0001)) * trackWidth
                let rhsX = CGFloat(rhs.element / max(trimPreviewDurationSeconds, 0.0001)) * trackWidth
                return abs(startLocationX - lhsX) < abs(startLocationX - rhsX)
            }
            if let pointHit {
                let pointX = CGFloat(pointHit.element / max(trimPreviewDurationSeconds, 0.0001)) * trackWidth
                if abs(startLocationX - pointX) <= 14 {
                    activeTrimTrackInteraction = .splitPoint(index: pointHit.offset, initialPoint: pointHit.element)
                } else {
                    activeTrimTrackInteraction = .playhead
                }
            } else {
                activeTrimTrackInteraction = .playhead
            }
        }

        switch activeTrimTrackInteraction {
        case let .splitPoint(index, initialPoint):
            guard index < splitPointSecondsTexts.count else { return }
            let lower = index > 0 ? points[index - 1] + trimMinimumGapSeconds : trimMinimumGapSeconds
            let upper = index + 1 < points.count
                ? points[index + 1] - trimMinimumGapSeconds
                : trimPreviewDurationSeconds - trimMinimumGapSeconds
            let moved = initialPoint + trimSeconds(forDelta: translationX, trackWidth: trackWidth)
            let clamped = min(max(moved, lower), max(lower, upper))
            splitPointSecondsTexts[index] = String(format: "%.2f", clamped)
            trimPreviewPositionSeconds = clamped
            seekTrimPreview(to: clamped)
        case .playhead:
            let seconds = min(max(trimSeconds(for: currentLocationX, trackWidth: trackWidth), 0), trimPreviewDurationSeconds)
            trimPreviewPositionSeconds = seconds
            seekTrimPreview(to: seconds)
        default:
            break
        }
    }

    private func finishTrimTrackInteraction() {
        let range = resolvedTrimRangeSeconds
        switch activeTrimTrackInteraction {
        case .startHandle:
            trimPreviewPositionSeconds = range.start
            seekTrimPreview(to: range.start)
        case .endHandle:
            trimPreviewPositionSeconds = range.end
            seekTrimPreview(to: range.end)
        case .selectedRange:
            trimPreviewPositionSeconds = clampedSecondsToTrimRange(trimPreviewPositionSeconds)
            seekTrimPreview(to: trimPreviewPositionSeconds)
        case .playhead:
            if activeEditMode == .trim {
                trimPreviewPositionSeconds = clampedSecondsToTrimRange(trimPreviewPositionSeconds)
            }
            seekTrimPreview(to: trimPreviewPositionSeconds)
        case .splitPoint:
            let points = resolvedSplitPointsSeconds
            if let nearest = points.min(by: {
                abs($0 - trimPreviewPositionSeconds) < abs($1 - trimPreviewPositionSeconds)
            }) {
                trimPreviewPositionSeconds = nearest
                seekTrimPreview(to: nearest)
            }
        case nil:
            break
        }
        activeTrimTrackInteraction = nil
    }

    private func trimSeconds(for locationX: CGFloat, trackWidth: CGFloat) -> Double {
        guard trimPreviewDurationSeconds > 0, trackWidth > 0 else { return 0 }
        let clampedX = min(max(locationX, 0), trackWidth)
        return (Double(clampedX) / Double(trackWidth)) * trimPreviewDurationSeconds
    }

    private func trimSeconds(forDelta deltaX: CGFloat, trackWidth: CGFloat) -> Double {
        guard trimPreviewDurationSeconds > 0, trackWidth > 0 else { return 0 }
        return (Double(deltaX) / Double(trackWidth)) * trimPreviewDurationSeconds
    }

    private func clampedSecondsToTrimRange(_ seconds: Double) -> Double {
        let range = resolvedTrimRangeSeconds
        return min(max(seconds, range.start), range.end)
    }

    private func clampedTrimPreviewPosition() -> Double {
        clampedSecondsToTrimRange(trimPreviewPositionSeconds)
    }

    private var trimMinimumGapSeconds: Double {
        min(0.1, max(trimPreviewDurationSeconds / 1000, 0.01))
    }

    private func setTrimRange(start: Double, end: Double) {
        let clampedStart = min(max(start, 0), trimPreviewDurationSeconds)
        let clampedEnd = min(max(end, 0), trimPreviewDurationSeconds)
        trimStartSecondsText = String(format: "%.2f", clampedStart)
        trimEndSecondsText = String(format: "%.2f", clampedEnd)
        trimPreviewPositionSeconds = min(max(trimPreviewPositionSeconds, clampedStart), clampedEnd)
    }

    private func addSplitPoint(at seconds: Double) {
        let candidate = min(max(seconds, trimMinimumGapSeconds), trimPreviewDurationSeconds - trimMinimumGapSeconds)
        var points = resolvedSplitPointsSeconds
        if !points.contains(where: { abs($0 - candidate) < trimMinimumGapSeconds }) {
            points.append(candidate)
        }
        points.sort()
        splitPointSecondsTexts = points.map { String(format: "%.2f", $0) }
    }

    private func sortSplitPointFields() {
        let parsed = splitPointSecondsTexts.compactMap {
            Double($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard parsed.count == splitPointSecondsTexts.count else { return }
        splitPointSecondsTexts = parsed.sorted().map { String(format: "%.2f", $0) }
    }

    private func prepareTrimForm(_ detail: RecordingLedgerDetail, mode: RecordingEditMode = .trim) {
        if isTrimEditorActive && activeEditMode == mode {
            isTrimEditorActive = false
            return
        }

        activeEditMode = mode
        let duration = observedMediaDurationSeconds ?? detail.mediaDurationSeconds ?? detail.durationSeconds
        trimStartSecondsText = "0"
        if duration > 0 {
            trimEndSecondsText = String(format: "%.2f", duration)
        } else {
            trimEndSecondsText = ""
        }
        splitPointSecondsTexts = mode == .split && duration > 0
            ? [String(format: "%.2f", duration / 2)]
            : []
        trimSaveAsNewFile = false
        trimErrorMessage = nil
        trimPreviewDurationSeconds = duration
        trimPreviewPositionSeconds = min(trimPreviewPositionSeconds, max(duration, 0))
        isTrimEditorActive = true
    }

    private func canTrim(_ detail: RecordingLedgerDetail) -> Bool {
        shouldAllowPlayback(detail)
    }

    private func applyTrim() {
        guard let detail else {
            trimErrorMessage = "Recording detail is unavailable."
            return
        }

        if activeEditMode == .split {
            let cutPoints = splitPointSecondsTexts.compactMap {
                Double($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            guard cutPoints.count == splitPointSecondsTexts.count else {
                trimErrorMessage = "Enter a valid time for every cut point."
                return
            }
            do {
                let normalized = try ChannelManager.normalizedSplitPoints(
                    cutPoints,
                    durationSeconds: trimPreviewDurationSeconds
                )
                trimErrorMessage = nil
                isTrimEditorActive = false
                onOpenTasks()

                Task {
                    do {
                        let outputPaths = try await manager.splitRecording(path: detail.path, cutPoints: normalized)
                        if let firstPath = outputPaths.first {
                            await MainActor.run {
                                onSelectRecording(firstPath, detail.channelUsername)
                            }
                        }
                    } catch {
                        // Failures are recorded in the Tasks view.
                    }
                }
            } catch {
                trimErrorMessage = error.localizedDescription
            }
            return
        }

        let startRaw = trimStartSecondsText.trimmingCharacters(in: .whitespacesAndNewlines)
        let endRaw = trimEndSecondsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = Double(startRaw),
              let end = Double(endRaw),
              start >= 0,
              end > start else {
            trimErrorMessage = "Enter a valid time range where end is greater than start."
            return
        }

        trimErrorMessage = nil
        isTrimEditorActive = false
        onOpenTasks()

        Task {
            do {
                let outputPath = try await manager.trimRecording(
                    path: detail.path,
                    startSeconds: start,
                    endSeconds: end,
                    saveAsNewFile: trimSaveAsNewFile
                )

                if trimSaveAsNewFile {
                    await MainActor.run {
                        onSelectRecording(outputPath, detail.channelUsername)
                    }
                } else {
                    await loadRecordingDetail()
                }
            } catch {
                // Failures are recorded in the Tasks view.
            }
        }
    }

    private func startTrimPreviewTimer() {
        stopTrimPreviewTimer()

        if let detail {
            let expectedDuration = observedMediaDurationSeconds ?? detail.mediaDurationSeconds ?? detail.durationSeconds
            if expectedDuration > 0 {
                trimPreviewDurationSeconds = expectedDuration
            }
        }

        trimPreviewTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            updateTrimPreviewSnapshot()
        }
        updateTrimPreviewSnapshot()
    }

    private func stopTrimPreviewTimer() {
        trimPreviewTimer?.invalidate()
        trimPreviewTimer = nil
    }

    private func updateTrimPreviewSnapshot() {
        guard let player else { return }

        let current = CMTimeGetSeconds(player.currentTime())
        if current.isFinite, current >= 0 {
            trimPreviewPositionSeconds = current
        }

        let duration = CMTimeGetSeconds(player.currentItem?.duration ?? .invalid)
        if duration.isFinite, duration > 0 {
            trimPreviewDurationSeconds = duration
            if trimPreviewPositionSeconds > duration {
                trimPreviewPositionSeconds = duration
            }
        }
    }

    private func seekTrimPreview(to seconds: Double) {
        guard let player else { return }
        let safeSeconds = min(max(seconds, 0), max(trimPreviewDurationSeconds, 0))
        let target = CMTime(seconds: safeSeconds, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        trimPreviewPositionSeconds = safeSeconds
    }

    private func startRemuxWithAudioSyncCorrection(_ detail: RecordingLedgerDetail) {
        guard detail.fileExists else {
            remuxErrorMessage = "Recording file does not exist at path: \(detail.path)"
            showingRemuxError = true
            return
        }

        let fileURL = URL(fileURLWithPath: detail.path)
        onOpenTasks()

        Task {
            do {
                try await manager.remuxRecordingWithAudioSyncCorrection(
                    username: detail.channelUsername,
                    fileURL: fileURL
                )
                // Reload the current detail to reflect changes
                await loadRecordingDetail()
            } catch {
                // Failures are recorded in the Tasks view.
            }
        }
    }

    private func formatTrimSeconds(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let whole = Int(seconds.rounded())
        let minutes = whole / 60
        let secs = whole % 60
        return String(format: "%d:%02d", minutes, secs)
    }

    private func openRecordingFolder(_ path: String) {
        let folderURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        NSWorkspace.shared.open(folderURL)
    }

    private func moveRecordingToTrash(_ detail: RecordingLedgerDetail) {
        let normalizedPath = (detail.path as NSString).expandingTildeInPath
        let fileURL = URL(fileURLWithPath: normalizedPath)

        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                var resultingURL: NSURL?
                try FileManager.default.trashItem(at: fileURL, resultingItemURL: &resultingURL)
            } catch {
                playerError = "Could not move recording to Trash: \(error.localizedDescription)"
                return
            }
        }

        Task {
            await manager.markRecordingMovedToTrash(recordingID: detail.id, path: detail.path)
            await MainActor.run {
                onMoveToTrash?(detail.path)

                let remainingNavigation = effectiveNavigationPaths.filter { $0 != detail.path }
                if let currentNavigationIndex,
                   !remainingNavigation.isEmpty {
                    let replacementIndex = min(currentNavigationIndex, remainingNavigation.count - 1)
                    let replacementPath = remainingNavigation[replacementIndex]
                    let replacementChannel = siblingEntries.first(where: { $0.path == replacementPath })?.channelUsername
                    onSelectRecording(replacementPath, replacementChannel)
                } else {
                    onBack()
                }
            }
        }
    }

    private func recordingStatusLabel(_ detail: RecordingLedgerDetail) -> String {
        if detail.isActive {
            return "Recording"
        }
        if detail.isFinalizing {
            return "Finalizing"
        }
        if detail.status == "completed_invalid" {
            return "Invalid"
        }
        if detail.status == "deleted" {
            return "Deleted"
        }
        if !detail.fileExists {
            return "Missing"
        }
        return detail.status.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func recordingStatusColor(_ detail: RecordingLedgerDetail) -> Color {
        if detail.isActive {
            return .green
        }
        if detail.isFinalizing {
            return .orange
        }
        if detail.status == "completed_invalid" {
            return .red
        }
        if detail.status == "deleted" {
            return .secondary
        }
        if !detail.fileExists {
            return .orange
        }
        return .secondary
    }

    private func eventLevelColor(_ level: String) -> Color {
        switch level.uppercased() {
        case "ERROR":
            return .red
        case "WARN", "WARNING":
            return .orange
        case "DEBUG":
            return .blue
        default:
            return .secondary
        }
    }

    private func statusBadge(label: String, color: Color) -> some View {
        Text(label)
            .font(.caption2)
            .fontWeight(.semibold)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.14))
            .foregroundColor(color)
            .clipShape(Capsule())
    }

    private func formatOptionalDate(_ date: Date?) -> String {
        guard let date else { return "-" }
        return Self.metadataDateFormatter.string(from: date)
    }

    private func formatDuration(_ durationSeconds: Double) -> String {
        guard durationSeconds > 0 else { return "0s" }
        let totalSeconds = Int(durationSeconds.rounded())
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60

        if hours > 0 {
            return String(format: "%dh %02dm %02ds", hours, minutes, seconds)
        }
        if minutes > 0 {
            return String(format: "%dm %02ds", minutes, seconds)
        }
        return "\(seconds)s"
    }

    private func audioPresenceLabel(_ audioPresent: Int) -> String {
        switch audioPresent {
        case 1:
            return "Yes"
        case 0:
            return "No"
        default:
            return "Unknown"
        }
    }
}

struct RecordingPreviewSheet: View {
    @Binding var paths: [String]
    @Binding var currentIndex: Int
    @Binding var isPresented: Bool
    var onMoveToTrash: ((String) -> Void)? = nil
    @State private var player: AVPlayer?
    @State private var loadError: String?
    @State private var failedToPlayObserver: NSObjectProtocol?
    @State private var loadingTask: Task<Void, Never>?
    @State private var isLoading = false
    @State private var loadingMessage = "Preparing video..."
    @State private var showPlayerSurface = false
    @State private var statusObserver: NSKeyValueObservation?
    @State private var timeControlObserver: NSKeyValueObservation?
    @State private var timeObserverToken: Any?
    @State private var timeoutTask: Task<Void, Never>?
    @State private var currentChannelName = "Unknown"
    @State private var currentFileSize = "Unknown"
    @State private var currentModifiedAt = "Unknown"

    private var currentURL: URL? {
        guard paths.indices.contains(currentIndex) else { return nil }
        let normalized = (paths[currentIndex] as NSString).expandingTildeInPath
        return URL(fileURLWithPath: normalized)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(currentURL?.lastPathComponent ?? "Recording Preview")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text("\(currentIndex + 1)/\(max(paths.count, 1))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            ZStack {
                if let player = player, showPlayerSurface {
                    RecordingPlayerView(player: player)
                        .cornerRadius(10)
                } else if let loadError = loadError {
                    VStack(spacing: 16) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 48))
                            .foregroundColor(.secondary)
                        Text("Could not load video")
                            .font(.headline)
                        Text(loadError)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 500)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 10) {
                        ProgressView(loadingMessage)
                        Text("Large transport stream files can take a bit to initialize")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if isLoading {
                            Button("Cancel Load") {
                                cancelLoading()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: 420)
            .frame(maxWidth: .infinity)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.25))
            .cornerRadius(10)

            if let currentURL {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 14) {
                        Label(currentChannelName, systemImage: "person.crop.square")
                        Label(currentModifiedAt, systemImage: "calendar")
                        Label(currentFileSize, systemImage: "doc")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)

                    Text(currentURL.path)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 10) {
                Button {
                    guard !paths.isEmpty else { return }
                    currentIndex = (currentIndex - 1 + paths.count) % paths.count
                } label: {
                    Label("Previous", systemImage: "chevron.left")
                }
                .keyboardShortcut(.leftArrow, modifiers: [])

                Button {
                    togglePlayback()
                } label: {
                    Label("Play/Pause", systemImage: "playpause")
                }
                .keyboardShortcut(KeyEquivalent(" "), modifiers: [])

                Button(role: .destructive) {
                    moveCurrentVideoToTrash()
                } label: {
                    Label("Move To Trash", systemImage: "trash")
                }
                .disabled(currentURL == nil)

                Button {
                    guard !paths.isEmpty else { return }
                    currentIndex = (currentIndex + 1) % paths.count
                } label: {
                    Label("Next", systemImage: "chevron.right")
                }
                .keyboardShortcut(.rightArrow, modifiers: [])

                Spacer()

                Button("Done") {
                    closePreview()
                }
                .keyboardShortcut(.cancelAction)
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .frame(minWidth: 880, minHeight: 560)
        .onAppear {
            loadCurrentVideo()
        }
        .onChange(of: currentIndex) { _, _ in
            loadCurrentVideo()
        }
        .onDisappear {
            cleanupPlayer()
        }
    }

    private func closePreview() {
        cancelLoading()
        cleanupPlayer()
        isPresented = false
    }

    private func cancelLoading() {
        loadingTask?.cancel()
        loadingTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        isLoading = false
        loadingMessage = "Preparing video..."
    }

    private func cleanupPlayer() {
        if let failedToPlayObserver {
            NotificationCenter.default.removeObserver(failedToPlayObserver)
            self.failedToPlayObserver = nil
        }

        statusObserver?.invalidate()
        statusObserver = nil
        timeControlObserver?.invalidate()
        timeControlObserver = nil

        if let player, let timeObserverToken {
            player.removeTimeObserver(timeObserverToken)
            self.timeObserverToken = nil
        }

        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        showPlayerSurface = false
        loadError = nil
    }
    
    private func loadCurrentVideo() {
        guard let currentURL else {
            loadError = "Invalid file path"
            player = nil
            return
        }

        refreshCurrentMetadata(for: currentURL)
        
        // Verify file exists
        guard FileManager.default.fileExists(atPath: currentURL.path) else {
            loadError = "File not found: \(currentURL.lastPathComponent)"
            player = nil
            return
        }

        cancelLoading()
        cleanupPlayer()
        loadError = nil
        isLoading = true
        loadingMessage = "Preparing video..."
        showPlayerSurface = false

        let expectedPath = currentURL.path
        let loadURL = currentURL

        loadingTask = Task {
            let asset = AVURLAsset(
                url: loadURL,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
            )

            do {
                let isReadable = try await asset.load(.isReadable)
                if Task.isCancelled { return }

                await MainActor.run {
                    guard self.currentURL?.path == expectedPath else {
                        isLoading = false
                        return
                    }

                    guard isReadable else {
                        loadError = "Video is not readable"
                        isLoading = false
                        return
                    }

                    let item = AVPlayerItem(asset: asset)

                    statusObserver = item.observe(\ .status, options: [.initial, .new]) { _, _ in
                        Task { @MainActor in
                            switch item.status {
                            case .readyToPlay:
                                loadingMessage = "Starting playback..."
                            case .failed:
                                let message = item.error?.localizedDescription ?? "Unknown player item error"
                                loadError = "Playback setup failed: \(message)"
                                isLoading = false
                            case .unknown:
                                break
                            @unknown default:
                                break
                            }
                        }
                    }

                    failedToPlayObserver = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemFailedToPlayToEndTime,
                        object: item,
                        queue: .main
                    ) { note in
                        let nsError = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                        let message = nsError?.localizedDescription ?? "Unsupported or unreadable media format"
                        loadError = "Playback failed: \(message)"
                    }

                    let newPlayer = AVPlayer(playerItem: item)
                    timeControlObserver = newPlayer.observe(\ .timeControlStatus, options: [.initial, .new]) { player, _ in
                        Task { @MainActor in
                            if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                                loadingMessage = "Buffering video..."
                            }
                        }
                    }

                    timeObserverToken = newPlayer.addPeriodicTimeObserver(
                        forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
                        queue: .main
                    ) { time in
                        if time.seconds > 0.01 {
                            showPlayerSurface = true
                            isLoading = false
                        }
                    }

                    player = newPlayer
                    newPlayer.play()
                    loadingTask = nil

                    timeoutTask = Task {
                        try? await Task.sleep(nanoseconds: 15_000_000_000)
                        if Task.isCancelled { return }
                        await MainActor.run {
                            guard self.currentURL?.path == expectedPath else { return }
                            if isLoading && !showPlayerSurface {
                                loadingMessage = "Still loading. This file may be very large or damaged."
                            }
                        }
                    }
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard self.currentURL?.path == expectedPath else {
                        isLoading = false
                        return
                    }
                    loadError = "Could not load video: \(error.localizedDescription)"
                    isLoading = false
                    loadingTask = nil
                }
            }
        }
    }

    private func moveCurrentVideoToTrash() {
        guard let currentURL else { return }
        let removedPath = currentURL.path

        do {
            var resultingURL: NSURL?
            try FileManager.default.trashItem(at: currentURL, resultingItemURL: &resultingURL)
            onMoveToTrash?(removedPath)

            let removedIndex = currentIndex
            if paths.indices.contains(removedIndex) {
                paths.remove(at: removedIndex)
            }

            if paths.isEmpty {
                closePreview()
                return
            }

            currentIndex = min(removedIndex, paths.count - 1)
            loadCurrentVideo()
        } catch {
            loadError = "Could not move file to Trash: \(error.localizedDescription)"
        }
    }

    private func togglePlayback() {
        guard let player = player else { return }
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.play()
        }
    }

    private func refreshCurrentMetadata(for url: URL) {
        currentChannelName = url.deletingLastPathComponent().lastPathComponent

        let resourceKeys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        if let values = try? url.resourceValues(forKeys: resourceKeys),
           let size = values.fileSize {
            let sizeFormatter = ByteCountFormatter()
            sizeFormatter.countStyle = .file
            currentFileSize = sizeFormatter.string(fromByteCount: Int64(size))
        } else {
            currentFileSize = "Unknown"
        }

        if let modified = try? url.resourceValues(forKeys: resourceKeys).contentModificationDate {
            let dateFormatter = DateFormatter()
            dateFormatter.dateStyle = .short
            dateFormatter.timeStyle = .short
            currentModifiedAt = dateFormatter.string(from: modified)
        } else {
            currentModifiedAt = "Unknown"
        }
    }
}

private struct RecordingPlayerView: NSViewRepresentable {
    let player: AVPlayer
    var videoGravity: AVLayerVideoGravity = .resizeAspect

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = videoGravity
        view.showsFullScreenToggleButton = true
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
        nsView.videoGravity = videoGravity
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player = nil
    }
}

struct ChannelInfoView: View {
    let info: ChannelInfo
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Channel Status")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Spacer()
                    Text(channelStatusLabel)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(channelStatusColor)
                }

                LazyVGrid(columns: [
                    GridItem(.flexible()),
                    GridItem(.flexible())
                ], spacing: 4) {
                    if info.isOnline && !info.isInvalid {
                        if let onlineSinceAt = info.onlineSinceAt {
                            InfoCard(title: "Online Since", value: onlineSinceAt, icon: "clock")
                        }
                    } else if let lastOnlineAt = info.lastOnlineAt {
                        InfoCard(title: "Last Online", value: lastOnlineAt, icon: "clock.badge.checkmark")
                    }

                    if info.isOnline && !info.isInvalid {
                        let personDetectionText: String = {
                            if let isPersonDetected = info.isPersonDetected {
                                return isPersonDetected ? "Detected" : "Not detected"
                            }
                            return info.isNoPersonDetected
                                ? "Not detected · \(formatNoPersonDuration(info.noPersonDurationSeconds))"
                                : "Detected"
                        }()

                        let personDetectionColor: Color = {
                            if let isPersonDetected = info.isPersonDetected {
                                return isPersonDetected ? .primary : .orange
                            }
                            return info.isNoPersonDetected ? .orange : .primary
                        }()

                        ColoredInfoCard(title: "Person Detection", value: personDetectionText, icon: "figure.stand", valueColor: personDetectionColor)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Recording Status")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Spacer()
                    Text(recordingStatusLabel)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(recordingStatusColor)
                }

                LazyVGrid(columns: [
                    GridItem(.flexible()),
                    GridItem(.flexible())
                ], spacing: 4) {
                    InfoCard(title: "Duration", value: info.duration, icon: "clock")
                    InfoCard(title: "File Size", value: info.filesize, icon: "doc")
                    InfoCard(title: "Split After Duration", value: info.maxDuration, icon: "timer")
                    InfoCard(title: "Split After File Size", value: info.maxFilesize, icon: "externaldrive")
                }

                if let filename = info.filename {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Current File")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text((filename as NSString).lastPathComponent)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                }

                LazyVGrid(columns: [
                    GridItem(.flexible()),
                    GridItem(.flexible())
                ], spacing: 4) {
                    if let streamedAt = info.streamedAt {
                        InfoCard(title: "Recording Started", value: streamedAt, icon: "play.circle")
                    }

                    ColoredInfoCard(
                        title: "Segment Retries",
                        value: "\(info.segmentRetryCount)",
                        icon: "arrow.triangle.2.circlepath",
                        valueColor: .primary
                    )

                    ColoredInfoCard(
                        title: "Segment Failures",
                        value: "\(info.consecutiveSegmentFailures)",
                        icon: "exclamationmark.circle",
                        valueColor: info.consecutiveSegmentFailures > 0 ? .orange : .primary
                    )

                    ColoredInfoCard(
                        title: "Timeline Mismatches",
                        value: "\(info.timelineMismatchCount)",
                        icon: "exclamationmark.triangle",
                        valueColor: info.timelineMismatchCount > 0 ? .red : .primary
                    )

                    if let lastFailureAt = info.lastSegmentFailureAt {
                        InfoCard(title: "Last Segment Failure", value: lastFailureAt, icon: "clock.badge.xmark")
                    }

                    if let lastTimelineMismatchAt = info.lastTimelineMismatchAt {
                        InfoCard(title: "Last Timeline Mismatch", value: lastTimelineMismatchAt, icon: "clock.badge.xmark")
                    }
                }
            }
        }
    }

    private var channelStatusLabel: String {
        if info.isInvalid {
            return info.invalidReason == .banned ? "Banned" : "Not Found"
        }
        if info.isPrivate { return "Private (Online)" }
        if info.isAway { return "Away (Online)" }
        if info.isHidden { return "Hidden (Online)" }
        return info.isOnline ? "Online" : "Offline"
    }

    private var channelStatusColor: Color {
        if info.isInvalid { return .red }
        if info.isPrivate { return .purple }
        if info.isAway { return .orange }
        if info.isHidden { return .indigo }
        return info.isOnline ? .mint : .secondary
    }

    private var recordingStatusLabel: String {
        if info.isManualRecording { return "Manual Recording" }
        if info.isActivelyRecording { return "Recording" }
        if info.isWaitingForRecordingSlot { return "Waiting for Slot" }
        if info.isPausedBySessionLimit { return "Paused by Session Limit" }
        if !info.isAutoRecordEnabled { return "Auto-Record Paused" }
        if !info.globalRecordingEnabled { return "Recording Paused" }
        return "Not Recording"
    }

    private var recordingStatusColor: Color {
        if info.isActivelyRecording { return .green }
        if info.isWaitingForRecordingSlot { return .blue }
        return .secondary
    }
}

struct InfoCard: View {
    let title: String
    let value: String
    let icon: String
    
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(value)
                .font(.body)
                .fontWeight(.medium)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
}

struct ColoredInfoCard: View {
    let title: String
    let value: String
    let icon: String
    let valueColor: Color
    
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(value)
                .font(.body)
                .fontWeight(.medium)
                .foregroundColor(valueColor)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }
}

struct BioMetadataView: View {
    let info: ChannelInfo
    let manager: ChannelManager
    let username: String
    var onSelectTag: ((String) -> Void)? = nil
    @State private var isFetchingBio = false
    @State private var localBioMetadata: BioMetadata?
    
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Bio Metadata")
                .font(.headline)
                .fontWeight(.semibold)
            
            if let bioMetadata = localBioMetadata ?? info.bioMetadata {
                LazyVGrid(columns: [
                    GridItem(.flexible()),
                    GridItem(.flexible())
                ], spacing: 4) {
                    if let gender = bioMetadata.gender {
                        InfoCard(title: "Gender", value: gender, icon: "figure")
                    }

                    if let followers = bioMetadata.followers {
                        InfoCard(
                            title: "Followers",
                            value: followers.formatted(),
                            icon: "person.2"
                        )
                    }

                    if let location = bioMetadata.location {
                        InfoCard(title: "Location", value: location, icon: "mappin")
                    }

                    if let body = bioMetadata.body {
                        InfoCard(title: "Body", value: body, icon: "figure.wave")
                    }

                    if let language = bioMetadata.language {
                        InfoCard(title: "Language", value: language, icon: "globe")
                    }

                    if let lastBioRefresh = bioMetadata.lastBioRefresh {
                        InfoCard(title: "Last Refreshed", value: formatTimestamp(lastBioRefresh), icon: "clock")
                    }

                    if let tags = bioMetadata.tags, !tags.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Label("Tags", systemImage: "tag")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            FlowLayout(horizontalSpacing: 5, verticalSpacing: 5) {
                                ForEach(tags, id: \.self) { tag in
                                    TagPill(tag: tag) {
                                        onSelectTag?(tag)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(8)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No bio data yet")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button(action: fetchBio) {
                        if isFetchingBio {
                            HStack(spacing: 8) {
                                ProgressView().scaleEffect(0.7)
                                Text("Fetching...")
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            Label("Fetch Bio Data", systemImage: "arrow.down.circle")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isFetchingBio)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
                .cornerRadius(8)
            }
        }
        .onAppear {
            localBioMetadata = info.bioMetadata
        }
        .onChange(of: info.bioMetadata?.lastBioRefresh) { _, _ in
            if localBioMetadata == nil {
                localBioMetadata = info.bioMetadata
            }
        }
    }
    
    private func fetchBio() {
        isFetchingBio = true
        Task { @MainActor in
            await manager.refreshBioMetadata(username: username)
            if let updated = await manager.getChannelInfo(username: username) {
                localBioMetadata = updated.bioMetadata
            }
            isFetchingBio = false
        }
    }
    
    private func formatTimestamp(_ timestamp: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

struct ImportChannelsView: View {
    @ObservedObject var manager: ChannelManager
    @Environment(\.dismiss) var dismiss
    @State private var importStatusMessage: String?
    @State private var isImporting = false
    @State private var importErrorMessage: String?
    @State private var showingImportError = false
    @State private var followedImportPreview: FollowedImportPreview?
    @State private var diagnosticsStatus: String? = nil
    @State private var canAccessFollowedChannels: Bool?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Import Channels")
                    .font(.title2)
                    .fontWeight(.semibold)
                Spacer()
                Button(action: { dismiss() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(24)
            .background(Color(NSColor.controlBackgroundColor))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Quick Import")
                            .font(.headline)
                            .foregroundColor(.secondary)

                        HStack(spacing: 12) {
                            Button(action: importChannelsFromFolder) {
                                Label("Import Channels From Folders", systemImage: "tray.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isImporting)

                            Button(action: importFollowedCams) {
                                Label("Import Followed Cams", systemImage: "person.2.badge.gearshape")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isImporting || canAccessFollowedChannels != true)

                            if isImporting {
                                ProgressView()
                                    .scaleEffect(0.8)
                            }
                        }

                        HStack(spacing: 12) {
                            Button(action: runDiagnostics) {
                                Label("Export Followed Import Diagnostics", systemImage: "stethoscope")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isImporting || canAccessFollowedChannels != true)
                        }

                        Group {
                            switch canAccessFollowedChannels {
                            case nil:
                                Text("Checking whether the current Chaturbate account is signed in…")
                            case true:
                                Text("Import from folders or directly from your followed cams list (online + offline).")
                            case false:
                                Text("Followed-cam import and diagnostics require a signed-in Chaturbate account. Folder import remains available in anonymous mode.")
                            }
                        }
                        .font(.caption)
                        .foregroundColor(.secondary)

                        Text("Bio metadata refresh is available in Settings.")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        if let importStatusMessage {
                            Text(importStatusMessage)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        if let diagnosticsStatus {
                            Text(diagnosticsStatus)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        if let preview = followedImportPreview {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Review Followed Import")
                                    .font(.subheadline)
                                    .fontWeight(.semibold)

                                Text("Found \(preview.found.count) followed channels: \(preview.existing.count) already exist, \(preview.toAdd.count) ready to add.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)

                                ScrollView {
                                    VStack(alignment: .leading, spacing: 4) {
                                        if preview.toAdd.isEmpty {
                                            Text("No new channels to add.")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        } else {
                                            ForEach(preview.toAdd, id: \.self) { username in
                                                Text("+ \(username)")
                                                    .font(.system(.caption, design: .monospaced))
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                        }
                                    }
                                }
                                .frame(maxHeight: 180)
                                .padding(8)
                                .background(Color(NSColor.textBackgroundColor))
                                .cornerRadius(6)

                                HStack(spacing: 10) {
                                    Button("Cancel") {
                                        followedImportPreview = nil
                                        importStatusMessage = nil
                                    }
                                    .buttonStyle(.bordered)

                                    Button("Add \(preview.toAdd.count) Channels") {
                                        confirmFollowedImport(preview)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(preview.toAdd.isEmpty || isImporting)
                                }
                            }
                            .padding(10)
                            .background(Color(NSColor.textBackgroundColor).opacity(0.6))
                            .cornerRadius(8)
                        }
                    }
                    .padding(16)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(10)
                }
                .padding(24)
            }

            Divider()

            HStack {
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(24)
            .background(Color(NSColor.controlBackgroundColor))
        }
        .frame(width: 700, height: 520)
        .task {
            canAccessFollowedChannels = await manager.canAccessFollowedChannels()
        }
        .alert("Import Error", isPresented: $showingImportError) {
            Button("OK") { }
        } message: {
            Text(importErrorMessage ?? "Unknown import error")
        }
    }

    private func importChannelsFromFolder() {
        followedImportPreview = nil
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Import"
        panel.message = "Select the parent folder that contains channel subfolders"
        panel.directoryURL = URL(fileURLWithPath: manager.appConfig.getOutputPath())

        guard panel.runModal() == .OK, let url = panel.url else { return }

        isImporting = true
        importStatusMessage = "Scanning folders..."

        Task { @MainActor in
            let result = await manager.importChannelsFromFolders(parentDirectory: url.path)
            isImporting = false
            importStatusMessage = "Imported \(result.imported) channel\(result.imported == 1 ? "" : "s"), skipped \(result.skipped)."
        }
    }

    private func importFollowedCams() {
        followedImportPreview = nil
        isImporting = true
        importStatusMessage = "Loading followed cams preview..."

        Task { @MainActor in
            do {
                let preview = try await manager.prepareFollowedImport(progress: { message in
                    Task { @MainActor in
                        importStatusMessage = message
                    }
                })
                isImporting = false
                followedImportPreview = preview
                importStatusMessage = "Preview ready: \(preview.toAdd.count) new, \(preview.existing.count) existing. Confirm to add."
            } catch {
                isImporting = false
                importStatusMessage = nil
                importErrorMessage = error.localizedDescription
                showingImportError = true
            }
        }
    }

    private func confirmFollowedImport(_ preview: FollowedImportPreview) {
        isImporting = true
        importStatusMessage = "Adding selected followed channels..."

        Task { @MainActor in
            let result = await manager.importFollowedChannelsFromPreview(preview)
            isImporting = false
            followedImportPreview = nil
            importStatusMessage = "Imported \(result.imported) followed channel\(result.imported == 1 ? "" : "s"), skipped \(result.skipped)."
        }
    }

    private func runDiagnostics() {
        followedImportPreview = nil
        diagnosticsStatus = "Running diagnostics..."
        isImporting = true
        importStatusMessage = nil

        Task { @MainActor in
            let client = ChaturbateClient(config: manager.appConfig)
            await client.exportFollowedImportDebugPayloads(progress: { message in
                Task { @MainActor in
                    diagnosticsStatus = message
                }
            })
            isImporting = false
            diagnosticsStatus = "Diagnostics export complete. See Application Support/ChaturbateDVR/FollowedImportDebug."
        }
    }
}

struct AddChannelView: View {
    @ObservedObject var manager: ChannelManager
    @Environment(\.dismiss) var dismiss
    @Binding var errorMessage: String?
    @Binding var showingError: Bool
    var onChannelCreated: ((String) -> Void)? = nil
    
    @State private var username = ""
    @State private var isAutoRecordEnabled = false
    @State private var resolution = 1080
    @State private var framerate = 30
    @State private var maxDuration = 0
    @State private var maxFilesize = 0
    @State private var maxSessionDuration = 0
    @State private var maxSessionFilesize = 0
    @State private var outputDirectory = ""
    @State private var pattern = "{{.Username}}_{{.Year}}-{{.Month}}-{{.Day}}_{{.Hour}}-{{.Minute}}-{{.Second}}{{if .Sequence}}_{{.Sequence}}{{end}}"
    @State private var isSubmitting = false
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Add Channel")
                    .font(.title2)
                    .fontWeight(.semibold)
                Spacer()
                Button(action: { dismiss() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(24)
            .background(Color(NSColor.controlBackgroundColor))
            
            Divider()
            
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    // Channel Section
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Channel")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Username")
                                .font(.subheadline)
                                .fontWeight(.medium)
                            TextField("Enter channel username", text: $username)
                                .textFieldStyle(.roundedBorder)
                                .textContentType(.username)
                                .autocorrectionDisabled()

                            Divider()
                                .padding(.vertical, 4)

                            Toggle(isOn: $isAutoRecordEnabled) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Auto-Record")
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                    Text("Start recording automatically when this channel is online.")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .padding(16)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(10)
                    }
                    
                    // Quality Section
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Quality")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        
                        VStack(spacing: 12) {
                            HStack {
                                Text("Resolution")
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                    .frame(width: 100, alignment: .leading)
                                Picker("", selection: $resolution) {
                                    Text("360p").tag(360)
                                    Text("480p").tag(480)
                                    Text("720p").tag(720)
                                    Text("1080p").tag(1080)
                                    Text("1440p").tag(1440)
                                    Text("2160p").tag(2160)
                                }
                                .pickerStyle(.menu)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            
                            Divider()
                            
                            HStack {
                                Text("Framerate")
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                    .frame(width: 100, alignment: .leading)
                                Picker("", selection: $framerate) {
                                    Text("30 fps").tag(30)
                                    Text("60 fps").tag(60)
                                }
                                .pickerStyle(.menu)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(16)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(10)
                    }
                    
                    // Limits Section
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Limits")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        
                        VStack(spacing: 12) {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Split After Duration")
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                    Text("Split recording after duration limit")
                                }
                                Spacer()
                                HStack(spacing: 12) {
                                    Text(maxDuration == 0 ? "Unlimited" : "\(maxDuration) min")
                                        .foregroundColor(maxDuration == 0 ? .secondary : .primary)
                                        .frame(minWidth: 80, alignment: .trailing)
                                    Stepper("", value: $maxDuration, in: 0...1440, step: 15)
                                        .labelsHidden()
                                }
                            }
                            
                            Divider()
                            
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Split After File Size")
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                    Text("Split recording after file size limit")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                HStack(spacing: 12) {
                                    Text(maxFilesize == 0 ? "Unlimited" : "\(maxFilesize) MB")
                                        .foregroundColor(maxFilesize == 0 ? .secondary : .primary)
                                        .frame(minWidth: 80, alignment: .trailing)
                                    Stepper("", value: $maxFilesize, in: 0...10240, step: 100)
                                        .labelsHidden()
                                }
                            }
                            
                            Divider()
                            
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Max Session Duration")
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                    Text("Pause recording after session duration limit")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                HStack(spacing: 12) {
                                    Text(maxSessionDuration == 0 ? "Unlimited" : "\(maxSessionDuration) min")
                                        .foregroundColor(maxSessionDuration == 0 ? .secondary : .primary)
                                        .frame(minWidth: 80, alignment: .trailing)
                                    Stepper("", value: $maxSessionDuration, in: 0...1440, step: 15)
                                        .labelsHidden()
                                }
                            }

                            Divider()

                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Max Session File Size")
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                    Text("Pause recording after total session file size limit")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                HStack(spacing: 12) {
                                    Text(maxSessionFilesize == 0 ? "Unlimited" : "\(maxSessionFilesize) MB")
                                        .foregroundColor(maxSessionFilesize == 0 ? .secondary : .primary)
                                        .frame(minWidth: 80, alignment: .trailing)
                                    Stepper("", value: $maxSessionFilesize, in: 0...102400, step: 500)
                                        .labelsHidden()
                                }
                            }
                        }
                        .padding(16)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(10)
                    }
                    
                    // Output Section
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Output")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Output Directory")
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                
                                if outputDirectory.isEmpty {
                                    Text("Uses app default output directory")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .italic()
                                } else {
                                    Text(outputDirectory)
                                        .font(.caption)
                                        .foregroundColor(.primary)
                                        .padding(8)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Color(NSColor.textBackgroundColor))
                                        .cornerRadius(6)
                                }
                            }
                            
                            HStack(spacing: 12) {
                                Button(action: chooseDirectory) {
                                    Label("Choose Directory", systemImage: "folder")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                
                                if !outputDirectory.isEmpty {
                                    Button(action: { outputDirectory = "" }) {
                                        Label("Clear", systemImage: "xmark.circle")
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                        .padding(16)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(10)
                        
                        Divider()
                            .padding(.vertical, 4)
                        
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Naming Pattern")
                                .font(.subheadline)
                                .fontWeight(.medium)
                            
                            TextField("Filename pattern", text: $pattern, axis: .vertical)
                                .textFieldStyle(.roundedBorder)
                                .lineLimit(2...4)
                                .font(.system(.caption, design: .monospaced))
                            
                            Text("Available: {{.Username}}, {{.Year}}, {{.Month}}, {{.Day}}, {{.Hour}}, {{.Minute}}, {{.Second}}, {{.Sequence}}")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(24)
            }
            
            Divider()
            
            // Footer Actions
            HStack(spacing: 12) {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
                .disabled(isSubmitting)
                
                Spacer()

                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                }
                
                Button("Add Channel") {
                    addChannel()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
            }
            .padding(24)
            .background(Color(NSColor.controlBackgroundColor))
        }
        .frame(width: 600, height: 640)
        .onAppear {
            resolution = manager.appConfig.resolution
            framerate = manager.appConfig.framerate
            maxDuration = manager.appConfig.maxDuration
            maxFilesize = manager.appConfig.maxFilesize
            pattern = manager.appConfig.pattern
        }
    }
    
    private func addChannel() {
        if isSubmitting { return }

        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUsername.isEmpty else { return }

        isSubmitting = true
        
        let config = ChannelConfig(
            isAutoRecordEnabled: isAutoRecordEnabled,
            username: trimmedUsername,
            outputDirectory: outputDirectory,
            framerate: framerate,
            resolution: resolution,
            pattern: pattern,
            maxDuration: maxDuration,
            maxFilesize: maxFilesize,
            maxSessionDuration: maxSessionDuration,
            maxSessionFilesize: maxSessionFilesize
        )
        
        Task { @MainActor in
            do {
                let createdUsername = try await manager.createChannel(config: config)
                onChannelCreated?(createdUsername)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                showingError = true
                isSubmitting = false
            }
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        if panel.runModal() == .OK, let url = panel.url {
            outputDirectory = url.path
        }
    }
}

struct EditChannelView: View {
    @ObservedObject var manager: ChannelManager
    let username: String
    @Environment(\.dismiss) var dismiss
    @Binding var errorMessage: String?
    @Binding var showingError: Bool
    var onRenamed: ((String) -> Void)? = nil
    
    @State private var editedUsername = ""
    @State private var isAutoRecordEnabled = false
    @State private var resolution = 1080
    @State private var framerate = 30
    @State private var maxDuration = 0
    @State private var maxFilesize = 0
    @State private var maxSessionDuration = 0
    @State private var maxSessionFilesize = 0
    @State private var outputDirectory = ""
    @State private var pattern = ""
    @State private var isLoading = true
    @State private var canEditUsername = true
    @State private var aliases: [String] = []
    @State private var mergeTarget = ""
    @State private var isMerging = false
    @State private var showingMergeConfirm = false
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Edit \(username)")
                    .font(.title2)
                    .fontWeight(.semibold)
                Spacer()
                Button(action: { dismiss() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(24)
            .background(Color(NSColor.controlBackgroundColor))
            
            Divider()
            
            if isLoading {
                ProgressView("Loading channel settings...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        // Identity Section
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Identity")
                                .font(.headline)
                                .foregroundColor(.secondary)

                            VStack(alignment: .leading, spacing: 8) {
                                Text("Username")
                                    .font(.subheadline)
                                    .fontWeight(.medium)

                                TextField("Username", text: $editedUsername)
                                    .textFieldStyle(.roundedBorder)
                                    .autocorrectionDisabled()
                                    .disabled(!canEditUsername)

                                if let usernameValidationError {
                                    Text(usernameValidationError)
                                        .font(.caption)
                                        .foregroundColor(.red)
                                } else if let usernameValidationNote {
                                    Text(usernameValidationNote)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                if !canEditUsername {
                                    Text("Username can only be changed when the channel is not currently recording.")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                Divider()
                                    .padding(.vertical, 4)

                                Toggle(isOn: $isAutoRecordEnabled) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Auto-Record")
                                            .font(.subheadline)
                                            .fontWeight(.medium)
                                        Text("Record automatically when this channel is online.")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                            .padding(16)
                            .background(Color(NSColor.controlBackgroundColor))
                            .cornerRadius(10)
                        }

                        // Aliases & Merge Section
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Aliases")
                                .font(.headline)
                                .foregroundColor(.secondary)

                            VStack(alignment: .leading, spacing: 8) {
                                Text(aliases.isEmpty
                                     ? "No former names recorded."
                                     : "Former names that redirect here: \(aliases.joined(separator: ", "))")
                                    .font(.caption)
                                    .foregroundColor(.secondary)

                                Text("Merge into another channel")
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                    .padding(.top, 4)

                                Text("Use this when this channel is a renamed copy of another. Recording history moves to the target; files stay on disk. This channel is removed.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)

                                if let suggested = manager.mergeSuggestions[username] {
                                    HStack {
                                        Text("Chaturbate redirects \(username) to \(suggested).")
                                            .font(.caption)
                                        Spacer()
                                        Button("Use \(suggested)") {
                                            mergeTarget = suggested
                                        }
                                        .font(.caption)
                                    }
                                }

                                HStack {
                                    TextField("Target username", text: $mergeTarget)
                                        .textFieldStyle(.roundedBorder)
                                        .autocorrectionDisabled()
                                    Button("Merge\u{2026}") {
                                        showingMergeConfirm = true
                                    }
                                    .disabled(isLoading || isMerging || mergeTargetSanitized.isEmpty)
                                }

                                if !mergeSuggestions.isEmpty {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(mergeSuggestions, id: \.self) { name in
                                            Button(name) {
                                                mergeTarget = name
                                            }
                                            .buttonStyle(.plain)
                                            .font(.caption)
                                            .foregroundColor(.accentColor)
                                        }
                                    }
                                }
                            }
                            .padding(16)
                            .background(Color(NSColor.controlBackgroundColor))
                            .cornerRadius(10)
                        }

                        // Quality Section
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Quality")
                                .font(.headline)
                                .foregroundColor(.secondary)
                            
                            VStack(spacing: 12) {
                                HStack {
                                    Text("Resolution")
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                        .frame(width: 100, alignment: .leading)
                                    Picker("", selection: $resolution) {
                                        Text("360p").tag(360)
                                        Text("480p").tag(480)
                                        Text("720p").tag(720)
                                        Text("1080p").tag(1080)
                                        Text("1440p").tag(1440)
                                        Text("2160p").tag(2160)
                                    }
                                    .pickerStyle(.menu)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                
                                Divider()
                                
                                HStack {
                                    Text("Framerate")
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                        .frame(width: 100, alignment: .leading)
                                    Picker("", selection: $framerate) {
                                        Text("30 fps").tag(30)
                                        Text("60 fps").tag(60)
                                    }
                                    .pickerStyle(.menu)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(16)
                            .background(Color(NSColor.controlBackgroundColor))
                            .cornerRadius(10)
                        }
                        
                        // Limits Section
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Limits")
                                .font(.headline)
                                .foregroundColor(.secondary)
                            
                            VStack(spacing: 12) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Split After Duration")
                                            .font(.subheadline)
                                            .fontWeight(.medium)
                                        Text("Split recording after duration limit")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    HStack(spacing: 12) {
                                        Text(maxDuration == 0 ? "Unlimited" : "\(maxDuration) min")
                                            .foregroundColor(maxDuration == 0 ? .secondary : .primary)
                                            .frame(minWidth: 80, alignment: .trailing)
                                        Stepper("", value: $maxDuration, in: 0...1440, step: 15)
                                            .labelsHidden()
                                    }
                                }
                                
                                Divider()
                                
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Split After File Size")
                                            .font(.subheadline)
                                            .fontWeight(.medium)
                                        Text("Split recording after file size limit")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    HStack(spacing: 12) {
                                        Text(maxFilesize == 0 ? "Unlimited" : "\(maxFilesize) MB")
                                            .foregroundColor(maxFilesize == 0 ? .secondary : .primary)
                                            .frame(minWidth: 80, alignment: .trailing)
                                        Stepper("", value: $maxFilesize, in: 0...10240, step: 100)
                                            .labelsHidden()
                                    }
                                }

                                Divider()

                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Max Session Duration")
                                            .font(.subheadline)
                                            .fontWeight(.medium)
                                        Text("Pause recording after session duration limit")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    HStack(spacing: 12) {
                                        Text(maxSessionDuration == 0 ? "Unlimited" : "\(maxSessionDuration) min")
                                            .foregroundColor(maxSessionDuration == 0 ? .secondary : .primary)
                                            .frame(minWidth: 80, alignment: .trailing)
                                        Stepper("", value: $maxSessionDuration, in: 0...1440, step: 15)
                                            .labelsHidden()
                                    }
                                }

                                Divider()

                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Max Session File Size")
                                            .font(.subheadline)
                                            .fontWeight(.medium)
                                        Text("Pause recording after total session file size limit")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    HStack(spacing: 12) {
                                        Text(maxSessionFilesize == 0 ? "Unlimited" : "\(maxSessionFilesize) MB")
                                            .foregroundColor(maxSessionFilesize == 0 ? .secondary : .primary)
                                            .frame(minWidth: 80, alignment: .trailing)
                                        Stepper("", value: $maxSessionFilesize, in: 0...102400, step: 500)
                                            .labelsHidden()
                                    }
                                }
                            }
                            .padding(16)
                            .background(Color(NSColor.controlBackgroundColor))
                            .cornerRadius(10)
                        }
                        
                        // Output Section 
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Output")
                                .font(.headline)
                                .foregroundColor(.secondary)
                            
                            VStack(alignment: .leading, spacing: 12) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Output Directory")
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                    
                                    if outputDirectory.isEmpty {
                                        Text("Uses app default output directory")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .italic()
                                    } else {
                                        Text(outputDirectory)
                                            .font(.caption)
                                            .foregroundColor(.primary)
                                            .padding(8)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(Color(NSColor.textBackgroundColor))
                                            .cornerRadius(6)
                                    }
                                }
                                
                                HStack(spacing: 12) {
                                    Button(action: chooseDirectory) {
                                        Label("Choose Directory", systemImage: "folder")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.bordered)
                                    
                                    if !outputDirectory.isEmpty {
                                        Button(action: { outputDirectory = "" }) {
                                            Label("Clear", systemImage: "xmark.circle")
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }
                            .padding(16)
                            .background(Color(NSColor.controlBackgroundColor))
                            .cornerRadius(10)
                            
                            Divider()
                                .padding(.vertical, 4)
                            
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Naming Pattern")
                                    .font(.subheadline)
                                    .fontWeight(.medium)
                                
                                TextField("Filename pattern", text: $pattern, axis: .vertical)
                                    .textFieldStyle(.roundedBorder)
                                    .lineLimit(2...4)
                                    .font(.system(.caption, design: .monospaced))
                                
                                Text("Available: {{.Username}}, {{.Year}}, {{.Month}}, {{.Day}}, {{.Hour}}, {{.Minute}}, {{.Second}}, {{.Sequence}}")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(24)
                }
                
                Divider()
                
                // Footer Actions
                HStack(spacing: 12) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.large)
                    
                    Spacer()
                    
                    Button("Save Changes") {
                        saveChanges()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(isSaveDisabled)
                }
                .padding(24)
                .background(Color(NSColor.controlBackgroundColor))
            }
        }
        .frame(width: 600, height: 650)
        .onAppear {
            loadChannelConfig()
        }
        .alert("Merge \(username) into \(mergeTargetSanitized)?", isPresented: $showingMergeConfirm) {
            Button("Merge", role: .destructive) { mergeIntoTarget() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(username) will be removed and its recording history moved to \(mergeTargetSanitized). Files stay on disk.")
        }
    }
    
    private func loadChannelConfig() {
        Task {
            if let config = await manager.getChannelConfig(username: username) {
                let channelInfo = await manager.getChannelInfo(username: username)
                await MainActor.run {
                    editedUsername = config.username
                    isAutoRecordEnabled = config.isAutoRecordEnabled
                    resolution = config.resolution
                    framerate = config.framerate
                    maxDuration = config.maxDuration
                    maxFilesize = config.maxFilesize
                    maxSessionDuration = config.maxSessionDuration
                    maxSessionFilesize = config.maxSessionFilesize
                    outputDirectory = config.outputDirectory
                    pattern = config.pattern
                    aliases = config.aliases
                    canEditUsername = !(channelInfo?.isOnline == true && channelInfo?.isAutoRecordEnabled == true)
                    isLoading = false
                }
            } else {
                await MainActor.run {
                    errorMessage = "Failed to load channel configuration"
                    showingError = true
                    dismiss()
                }
            }
        }
    }
    
    private func saveChanges() {
        Task { @MainActor in
            do {
                if let usernameValidationError {
                    errorMessage = usernameValidationError
                    showingError = true
                    return
                }

                // Get current config first to preserve username and other fields
                guard let currentConfig = await manager.getChannelConfig(username: username) else {
                    throw ChaturbateError.networkError("Channel not found")
                }
                
                let updatedConfig = ChannelConfig(
                    isAutoRecordEnabled: isAutoRecordEnabled,
                    username: sanitizedEditedUsername,
                    outputDirectory: outputDirectory,
                    framerate: framerate,
                    resolution: resolution,
                    pattern: pattern,
                    maxDuration: maxDuration,
                    maxFilesize: maxFilesize,
                    maxSessionDuration: maxSessionDuration,
                    maxSessionFilesize: maxSessionFilesize,
                    createdAt: currentConfig.createdAt,
                    lastOnlineAt: currentConfig.lastOnlineAt,
                    recordingHistory: currentConfig.recordingHistory,
                    isInvalid: currentConfig.isInvalid,
                    invalidReason: currentConfig.invalidReason,
                    bioMetadata: currentConfig.bioMetadata,
                    aliases: currentConfig.aliases,
                    breakScreenTemplate: currentConfig.breakScreenTemplate,
                    isFavorite: currentConfig.isFavorite
                )
                
                let resultingUsername = try await manager.updateChannel(username: username, newConfig: updatedConfig)
                onRenamed?(resultingUsername)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                showingError = true
            }
        }
    }

    private func mergeIntoTarget() {
        Task { @MainActor in
            isMerging = true
            defer { isMerging = false }
            do {
                guard let owner = await manager.canonicalUsername(for: mergeTargetSanitized) else {
                    throw ChaturbateError.networkError("Channel \(mergeTargetSanitized) not found")
                }
                if owner == username {
                    throw ChaturbateError.networkError("Cannot merge a channel into itself")
                }
                try await manager.mergeChannel(source: username, into: owner)
                onRenamed?(owner)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                showingError = true
            }
        }
    }

    private var mergeSuggestions: [String] {
        let query = mergeTargetSanitized.lowercased()
        let currentLower = username.lowercased()
        let candidates = manager.channels.keys
            .filter { $0.lowercased() != currentLower }
            .sorted { $0.lowercased() < $1.lowercased() }
        guard !query.isEmpty else { return Array(candidates.prefix(6)) }
        let matches = candidates.filter { $0.lowercased().contains(query) && $0.lowercased() != query }
        return Array(matches.prefix(6))
    }

    private var mergeTargetSanitized: String {
        sanitizeUsername(mergeTarget)
    }

    private var sanitizedEditedUsername: String {
        sanitizeUsername(editedUsername)
    }

    private var usernameValidationError: String? {
        let sanitized = sanitizedEditedUsername
        if sanitized.isEmpty {
            return "Username cannot be empty"
        }

        let currentLower = username.lowercased()
        let targetLower = sanitized.lowercased()
        let hasDuplicate = manager.channels.keys.contains { $0.lowercased() == targetLower && $0.lowercased() != currentLower }
        if hasDuplicate {
            return "Channel \(sanitized) already exists"
        }

        return nil
    }

    private var usernameValidationNote: String? {
        let trimmed = editedUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != sanitizedEditedUsername {
            return "Username will be saved as: \(sanitizedEditedUsername)"
        }
        return nil
    }

    private var isSaveDisabled: Bool {
        isLoading || usernameValidationError != nil
    }

    private func sanitizeUsername(_ username: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        return username
            .components(separatedBy: allowed.inverted)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        
        if panel.runModal() == .OK, let url = panel.url {
            outputDirectory = url.path
        }
    }
}
