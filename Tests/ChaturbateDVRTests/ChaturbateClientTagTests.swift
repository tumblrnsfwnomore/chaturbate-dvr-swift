import XCTest
@testable import ChaturbateDVR

final class ChaturbateClientTagTests: XCTestCase {
    func testExtractRoomTagsFromOpenGraphDescription() async {
        let client = ChaturbateClient(config: AppConfig())
        let html = #"<meta content="Room #Blonde #tease&amp; #BLONDE" property="og:description">"#

        let tags = await client.extractRoomTagsFromOpenGraphDescription(html)

        XCTAssertEqual(tags, ["blonde", "tease"])
    }

    func testExtractRoomTagsReturnsEmptyListWhenDescriptionHasNoTags() async {
        let client = ChaturbateClient(config: AppConfig())
        let html = #"<meta property="og:description" content="Room description without tags">"#

        let tags = await client.extractRoomTagsFromOpenGraphDescription(html)

        XCTAssertEqual(tags, [])
    }
}
