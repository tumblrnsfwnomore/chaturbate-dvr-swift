import XCTest
@testable import ChaturbateDVR

final class ChannelListOrderingTests: XCTestCase {
    func testDefaultSortPreservesExistingPriorityOrder() {
        let channelInfos = [
            makeInfo(username: "zeta", onlineSinceAtUnix: 20),
            makeInfo(username: "alpha", onlineSinceAtUnix: 10)
        ]

        let result = ChannelListOrdering.filteredAndSorted(
            channelInfos,
            searchText: "",
            statusFilter: .all,
            genderFilter: nil,
            tagFilters: [],
            sortOption: .default,
            lastRecordedAtByUsername: [:]
        )

        XCTAssertEqual(result.map(\.username), ["zeta", "alpha"])
    }

    func testSortAndNavigationSequenceRespectSearchAndStatusFilters() {
        let channelInfos = [
            makeInfo(username: "zeta", isOnline: true, isActivelyRecording: true),
            makeInfo(username: "alpha", isOnline: true, isActivelyRecording: true),
            makeInfo(username: "alpine", isOnline: false, isActivelyRecording: false)
        ]

        let result = ChannelListOrdering.filteredAndSorted(
            channelInfos,
            searchText: "al",
            statusFilter: .recording,
            genderFilter: nil,
            tagFilters: [],
            sortOption: .nameAscending,
            lastRecordedAtByUsername: [:]
        )

        XCTAssertEqual(result.map(\.username), ["alpha"])
    }

    func testLastRecordedSortPutsNewestRecordingsFirstAndMissingLast() {
        let channelInfos = [
            makeInfo(username: "none"),
            makeInfo(username: "older"),
            makeInfo(username: "newer")
        ]

        let result = ChannelListOrdering.filteredAndSorted(
            channelInfos,
            searchText: "",
            statusFilter: .all,
            genderFilter: nil,
            tagFilters: [],
            sortOption: .lastRecorded,
            lastRecordedAtByUsername: ["older": 10, "newer": 20]
        )

        XCTAssertEqual(result.map(\.username), ["newer", "older", "none"])
    }

    func testTagFilterMatchesAllSelectedTagsAndSearchMatchesTags() {
        let channelInfos = [
            makeInfo(username: "alpha", tags: ["blonde", "tease"]),
            makeInfo(username: "beta", tags: ["tease", "heels"]),
            makeInfo(username: "delta", tags: ["tease"]),
            makeInfo(username: "gamma")
        ]

        let filtered = ChannelListOrdering.filteredAndSorted(
            channelInfos,
            searchText: "",
            statusFilter: .all,
            genderFilter: nil,
            tagFilters: ["tease", "heels"],
            sortOption: .default,
            lastRecordedAtByUsername: [:]
        )
        XCTAssertEqual(filtered.map(\.username), ["beta"])

        let searched = ChannelListOrdering.filteredAndSorted(
            channelInfos,
            searchText: "#BLONDE",
            statusFilter: .all,
            genderFilter: nil,
            tagFilters: [],
            sortOption: .default,
            lastRecordedAtByUsername: [:]
        )
        XCTAssertEqual(searched.map(\.username), ["alpha"])
    }

    private func makeInfo(
        username: String,
        isOnline: Bool = false,
        isActivelyRecording: Bool = false,
        onlineSinceAtUnix: Int64? = nil,
        tags: [String] = []
    ) -> ChannelInfo {
        ChannelInfo(
            isOnline: isOnline,
            isAutoRecordEnabled: true,
            isRecordingSessionBlocked: false,
            isPausedBySessionLimit: false,
            isActivelyRecording: isActivelyRecording,
            isManualRecording: false,
            username: username,
            duration: "0:00",
            filesize: "0 bytes",
            filename: nil,
            streamedAt: nil,
            lastOnlineAt: nil,
            lastOnlineAtUnix: nil,
            onlineSinceAt: nil,
            onlineSinceAtUnix: onlineSinceAtUnix,
            recordings: [],
            recordingsDirectory: "",
            maxDuration: "0:00",
            maxFilesize: "0 bytes",
            createdAt: 0,
            logs: [],
            thumbnailPath: nil,
            liveStreamURL: nil,
            isChecking: false,
            isWaitingForRecordingSlot: false,
            isInvalid: false,
            cloudflareBlockCount: 0,
            isPersonDetected: nil,
            isNoPersonDetected: false,
            noPersonDurationSeconds: 0,
            segmentRetryCount: 0,
            consecutiveSegmentFailures: 0,
            lastSegmentFailureAt: nil,
            timelineMismatchCount: 0,
            lastTimelineMismatchAt: nil,
            bioMetadata: tags.isEmpty ? nil : BioMetadata(tags: tags),
            globalRecordingEnabled: true,
            isManualBreakOverrideActive: false
        )
    }
}
