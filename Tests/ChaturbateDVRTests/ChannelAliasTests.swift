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

    func testChannelDefaultsToChaturbate() {
        let config = ChannelConfig(username: "current")

        XCTAssertEqual(config.siteID, .chaturbate)
    }

    func testLegacyChannelWithoutSiteDefaultsToChaturbate() throws {
        var config = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(ChannelConfig(username: "legacy"))
        ) as? [String: Any]
        config?.removeValue(forKey: "siteID")

        let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(config))
        let decoded = try JSONDecoder().decode(ChannelConfig.self, from: data)

        XCTAssertEqual(decoded.siteID, .chaturbate)
    }

    func testSiteIDRoundTripsThroughChannelConfig() throws {
        let testSite = CamSiteID(rawValue: "test-site")
        let original = ChannelConfig(siteID: testSite, username: "current")

        let decoded = try JSONDecoder().decode(
            ChannelConfig.self,
            from: JSONEncoder().encode(original)
        )

        XCTAssertEqual(decoded.siteID, testSite)
        XCTAssertEqual(decoded.id, "test-site:current")
    }

    func testRegistryExposesSupportedSiteURL() {
        XCTAssertEqual(
            CamSiteRegistry.channelURL(for: .chaturbate, username: "model")?.absoluteString,
            "https://chaturbate.com/model"
        )
        XCTAssertNil(CamSiteRegistry.channelURL(
            for: CamSiteID(rawValue: "unknown"),
            username: "model"
        ))
    }
}
