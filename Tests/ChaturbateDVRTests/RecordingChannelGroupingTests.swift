import XCTest
@testable import ChaturbateDVR

final class RecordingChannelGroupingTests: XCTestCase {
    private struct Item {
        let channel: String
        let modifiedAt: Date
        let size: Int64
    }

    func testGroupsRecordingsByChannelAndCountsMembers() {
        let items = [
            Item(channel: "alpha", modifiedAt: Date(timeIntervalSince1970: 10), size: 100),
            Item(channel: "beta", modifiedAt: Date(timeIntervalSince1970: 20), size: 200),
            Item(channel: "alpha", modifiedAt: Date(timeIntervalSince1970: 30), size: 300)
        ]

        let groups = RecordingChannelGrouping.groups(from: items, channelName: \.channel)

        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.first(where: { $0.channelName == "alpha" })?.items.count, 2)
        XCTAssertEqual(groups.first(where: { $0.channelName == "beta" })?.items.count, 1)
    }

    func testChannelSortingUsesChannelNameAndRecordingActivity() {
        let items = [
            Item(channel: "zeta", modifiedAt: Date(timeIntervalSince1970: 10), size: 100),
            Item(channel: "alpha", modifiedAt: Date(timeIntervalSince1970: 30), size: 1000),
            Item(channel: "beta", modifiedAt: Date(timeIntervalSince1970: 20), size: 500)
        ]
        let groups = RecordingChannelGrouping.groups(from: items, channelName: \.channel)

        let az = RecordingChannelGrouping.sorted(
            groups,
            sortOption: .channelAZ,
            channelName: \.channel,
            modifiedAt: \.modifiedAt,
            sizeBytes: \.size
        )
        XCTAssertEqual(az.map(\.channelName), ["alpha", "beta", "zeta"])

        let newest = RecordingChannelGrouping.sorted(
            groups,
            sortOption: .newest,
            channelName: \.channel,
            modifiedAt: \.modifiedAt,
            sizeBytes: \.size
        )
        XCTAssertEqual(newest.map(\.channelName), ["alpha", "beta", "zeta"])

        let largest = RecordingChannelGrouping.sorted(
            groups,
            sortOption: .largest,
            channelName: \.channel,
            modifiedAt: \.modifiedAt,
            sizeBytes: \.size
        )
        XCTAssertEqual(largest.map(\.channelName), ["alpha", "beta", "zeta"])
    }

    func testSplitSuggestionsHonorVisibleRecordingFilters() {
        let alphaA = makeEntry(path: "/alpha-a.mp4", channel: "alpha")
        let alphaB = makeEntry(path: "/alpha-b.mp4", channel: "alpha")
        let betaA = makeEntry(path: "/beta-a.mp4", channel: "beta")
        let group = SplitRecordingGroup(
            id: 1,
            channelUsername: "alpha",
            members: [alphaA, alphaB, betaA],
            missingCount: 0
        )

        let matches = SplitRecordingSuggestionFilter.matching(
            [group],
            visiblePaths: Set(["/alpha-a.mp4", "/alpha-b.mp4"])
        )
        XCTAssertEqual(matches.count, 1)

        let filtered = SplitRecordingSuggestionFilter.filteredMembers(
            from: group,
            visiblePaths: Set(["/alpha-a.mp4", "/alpha-b.mp4"])
        )
        XCTAssertEqual(filtered?.paths, ["/alpha-a.mp4", "/alpha-b.mp4"])

        let noMatch = SplitRecordingSuggestionFilter.matching(
            [group],
            visiblePaths: Set(["/alpha-a.mp4"])
        )
        XCTAssertTrue(noMatch.isEmpty)
    }

    private func makeEntry(path: String, channel: String) -> RecordingLedgerEntry {
        RecordingLedgerEntry(
            path: path,
            workingFilePath: nil,
            channelUsername: channel,
            fileExtension: "mp4",
            fileSizeBytes: 100,
            durationSeconds: 1,
            mediaDurationSeconds: nil,
            mediaDurationCheckedAt: nil,
            startedAt: Date(timeIntervalSince1970: 10),
            endedAt: nil,
            modifiedAt: Date(timeIntervalSince1970: 10),
            fileExists: true,
            status: "final",
            isFavorite: false
        )
    }
}
