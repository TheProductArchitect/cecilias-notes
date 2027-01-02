#if os(iOS)
import ImageIO
import UIKit

/// Photos decoded no larger than they are needed. A 48-megapixel photo takes
/// about 190 MB decoded at full size, and a few on nearby pages are enough
/// for iOS to close the app. Comes out upright, so crops line up too.
nonisolated enum SizedImage {
    /// On a page, with room to zoom in.
    static let page = 2600
    static let thumbnail = 700
    /// What the photo picker stores; also enough for print.
    static let stored = 4096

    /// `cropped`: the part of the width or height that is shown (0...1), so a
    /// small crop of a large photo stays sharp.
    static func load(_ data: Data, maxPixels: Int, cropped: (w: Double?, h: Double?) = (nil, nil)) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return UIImage(data: data) }
        return load(source, maxPixels, cropped) ?? UIImage(data: data)
    }

    static func load(path: String, maxPixels: Int, cropped: (w: Double?, h: Double?) = (nil, nil)) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, options) else { return nil }
        return load(source, maxPixels, cropped) ?? UIImage(contentsOfFile: path)
    }

    private static func load(_ source: CGImageSource, _ maxPixels: Int, _ cropped: (w: Double?, h: Double?)) -> UIImage? {
        let shown = min(1, max(0.1, min(positive(cropped.w), positive(cropped.h))))
        let limit = min(max(maxPixels, stored), Int(Double(maxPixels) / shown))
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
        ] as CFDictionary)
        return image.map { UIImage(cgImage: $0) }
    }

    private static func positive(_ value: Double?) -> Double {
        guard let value, value > 0 else { return 1 }
        return value
    }
}
#endif
