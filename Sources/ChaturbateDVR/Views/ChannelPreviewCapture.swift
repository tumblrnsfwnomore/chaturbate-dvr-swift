import AppKit
import AVFoundation
import CoreImage

@MainActor
final class ChannelPreviewCapture: ObservableObject {
    private var player: AVPlayer?
    private var output: AVPlayerItemVideoOutput?
    private let imageContext = CIContext()

    func attach(to item: AVPlayerItem, player: AVPlayer) {
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        item.add(output)
        self.output = output
        self.player = player
    }

    func reset() {
        if let output, let item = player?.currentItem {
            item.remove(output)
        }
        player = nil
        output = nil
    }

    func image(thumbnailPath: String?) -> CGImage? {
        if let player {
            guard let output, let item = player.currentItem,
                  let buffer = output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil) else {
                return nil
            }
            let image = CIImage(cvPixelBuffer: buffer)
            return imageContext.createCGImage(image, from: image.extent)
        }
        guard let thumbnailPath, let image = NSImage(contentsOfFile: thumbnailPath) else { return nil }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}
