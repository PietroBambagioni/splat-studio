import ImageIO
import SwiftUI

/// Frame thumbnails decoded off the main thread at 384 px and kept in memory. Decoded at full
/// size, 500 frames of 1080×1920 would take about 4 GB.
final class ThumbnailCache {
    nonisolated static let maxPixelSize = 384
    private let cache = NSCache<NSString, CGImage>()

    init() {
        cache.totalCostLimit = 512 << 20  // about 1500 portrait thumbnails
    }

    func image(forKey key: String) -> CGImage? {
        cache.object(forKey: key as NSString)
    }

    func insert(_ image: CGImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    /// JPEG frames are decoded with DCT downscaling, so a thumbnail costs a few milliseconds.
    @concurrent nonisolated static func load(_ url: URL) async -> CGImage? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }
}

struct ThumbnailView: View {
    let url: URL
    let key: String
    let cache: ThumbnailCache
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: 4).fill(.quaternary)
            }
        }
        .task(id: key) {
            if let cached = cache.image(forKey: key) {
                image = cached
                return
            }
            image = nil
            guard let loaded = await ThumbnailCache.load(url) else { return }
            cache.insert(loaded, forKey: key)
            image = loaded
        }
    }
}
