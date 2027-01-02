import PDFKit
import UIKit

/// A picture of a PDF page, never larger than `maxPixels` on its long side.
/// A poster or plan drawn at the usual sharpness takes gigabytes of memory.
nonisolated enum PDFPageImage {
    private static func size(_ page: CGSize, pixelsPerPoint: CGFloat, maxPixels: CGFloat) -> (size: CGSize, scale: CGFloat)? {
        let long = max(page.width, page.height)
        guard page.width > 0, page.height > 0, long.isFinite else { return nil }
        let scale = min(pixelsPerPoint, maxPixels / long)
        return (CGSize(width: max(1, page.width * scale), height: max(1, page.height * scale)), scale)
    }

    private static func draw(_ size: CGSize, scale: CGFloat, _ page: (CGContext) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.translateBy(x: 0, y: size.height)
            context.cgContext.scaleBy(x: scale, y: -scale)
            page(context.cgContext)
        }
    }

    static func render(_ page: PDFPage, pixelsPerPoint: CGFloat = 4, maxPixels: CGFloat = 4096) -> UIImage? {
        var shown = page.bounds(for: .mediaBox).size
        if page.rotation % 180 != 0 { shown = CGSize(width: shown.height, height: shown.width) }
        guard let (size, scale) = size(shown, pixelsPerPoint: pixelsPerPoint, maxPixels: maxPixels) else { return nil }
        return draw(size, scale: scale) { page.draw(with: .mediaBox, to: $0) }
    }
}
