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
}
