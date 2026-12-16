import XCTest
@testable import ChaturbateDVR

final class ChannelAliasTests: XCTestCase {
    func testNormalizeAliasesDropsCanonicalNameAndDuplicates() {
        let result = ChannelConfig.normalizeAliases(
            ["OldName", "oldname", "newname", "", "Canonical"],
            excluding: "canonical"
        )

        XCTAssertEqual(result.map { $0.lowercased() }, ["oldname", "newname"])
    }

    func testInitNormalizesAliases() {
        let config = ChannelConfig(username: "canonical", aliases: ["canonical", "former"])

        XCTAssertEqual(config.aliases.map { $0.lowercased() }, ["former"])
    }

    func testDecodingLegacyConfigWithoutAliasesDefaultsToEmpty() throws {
        let original = ChannelConfig(username: "someone")
        let data = try JSONEncoder().encode(original)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "aliases")
        let legacyData = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(ChannelConfig.self, from: legacyData)

        XCTAssertEqual(decoded.aliases, [])
        XCTAssertEqual(decoded.username.lowercased(), "someone")
    }

    func testAliasesRoundTripThroughCodable() throws {
        let original = ChannelConfig(username: "current", aliases: ["former"])
        let data = try JSONEncoder().encode(original)

        let decoded = try JSONDecoder().decode(ChannelConfig.self, from: data)

        XCTAssertEqual(decoded.aliases.map { $0.lowercased() }, ["former"])
    }

    func testDeletedChannelRoundTripsThroughCodable() throws {
        let deletedAt: Int64 = 1_735_689_600
        let original = ChannelConfig(username: "archived", deletedAt: deletedAt)

        let decoded = try JSONDecoder().decode(
            ChannelConfig.self,
            from: JSONEncoder().encode(original)
        )

        XCTAssertTrue(decoded.isDeleted)
        XCTAssertEqual(decoded.deletedAt, deletedAt)
        XCTAssertEqual(decoded.username, "archived")
    }

    func testLegacyChannelDefaultsToNotDeleted() throws {
        let original = ChannelConfig(username: "active")
        let data = try JSONEncoder().encode(original)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "deletedAt")

        let decoded = try JSONDecoder().decode(
            ChannelConfig.self,
            from: JSONSerialization.data(withJSONObject: json)
        )

        XCTAssertFalse(decoded.isDeleted)
        XCTAssertNil(decoded.deletedAt)
    }

    @MainActor
    func testDeletedChannelRemainsBlockedFromFolderImportAfterReload() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let recordingsFolder = folder.appendingPathComponent("recordings")
        let channelFolder = recordingsFolder.appendingPathComponent("archived")
        try FileManager.default.createDirectory(at: channelFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let deletedConfig = ChannelConfig(
            isAutoRecordEnabled: false,
            username: "archived",
            isFavorite: true,
            deletedAt: 1_735_689_600
        )
        try JSONEncoder().encode([deletedConfig]).write(to: folder.appendingPathComponent("channels.json"))
        try Data("recording".utf8).write(to: channelFolder.appendingPathComponent("recording.mp4"))

        let manager = ChannelManager(testingAppFolder: folder)
        let canonical = await manager.canonicalUsername(for: "archived")
        let protectedChannels = await manager.retentionProtectedChannelNames()

        XCTAssertEqual(canonical, "archived")
        XCTAssertEqual(protectedChannels, ["archived"])

        let result = await manager.importChannelsFromFolders(parentDirectory: recordingsFolder.path)
        XCTAssertEqual(result.imported, 0)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertNil(manager.channels["archived"])
    }
}
