import XCTest
import AppKit
import AVFoundation
@testable import ChaturbateDVR

final class ChannelPreviewCaptureTests: XCTestCase {
    @MainActor
    func testThumbnailCaptureUsesDisplayedFileAndDoesNotFallBackFromVideo() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = NSImage(size: NSSize(width: 48, height: 27))
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(x: 0, y: 0, width: 24, height: 27).fill()
        NSColor.blue.setFill()
        NSRect(x: 24, y: 0, width: 24, height: 27).fill()
        image.unlockFocus()
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let path = directory.appendingPathComponent("thumbnail.png")
        try png.write(to: path)
        let expected = try XCTUnwrap(NSImage(contentsOf: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let capture = ChannelPreviewCapture()
        let actual = try XCTUnwrap(capture.image(thumbnailPath: path.path))
        XCTAssertEqual(
            Channel.breakScreenSignature(from: actual, width: 48, height: 27),
            Channel.breakScreenSignature(from: expected, width: 48, height: 27)
        )
        XCTAssertNil(capture.image(thumbnailPath: directory.appendingPathComponent("missing.png").path))

        let item = AVPlayerItem(url: directory.appendingPathComponent("missing.mp4"))
        let player = AVPlayer(playerItem: item)
        capture.attach(to: item, player: player)
        XCTAssertNil(capture.image(thumbnailPath: path.path))
        capture.reset()
        XCTAssertNotNil(capture.image(thumbnailPath: path.path))
    }
}
