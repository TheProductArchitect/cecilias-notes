import PDFKit
import SwiftUI

enum MacPDFRenderer {
    static func renderPage(url: URL, pageIndex: Int, scale: CGFloat) async -> NSImage? {
        await Task.detached(priority: .userInitiated) {
            guard let document = PDFDocument(url: url),
                  pageIndex < document.pageCount,
                  let page = document.page(at: pageIndex) else { return nil }
            let bounds = page.bounds(for: .mediaBox)
            let pixelSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            return page.thumbnail(of: pixelSize, for: .mediaBox)
        }.value
    }
}
