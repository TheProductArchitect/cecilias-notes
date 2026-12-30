import Testing
import UIKit
@testable import CeciliasNotes

/// Lines and dots must cover the whole page. On iPhone they once stopped
/// two thirds of the way across, because the page starts partly off-screen.
@MainActor
struct PageTemplateDrawingTests {

    @Test(arguments: [PageTemplate.narrowRuled, .wideRuled, .collegeRuled, .dotGrid5, .dotGrid10, .squareGrid5])
    func patternReachesTheFarCorner(_ template: PageTemplate) throws {
        #expect(try inkedPixels(template) > 50)
    }

    @Test func blankPageHasNoPattern() throws {
        #expect(try inkedPixels(.blank) == 0)
    }

    @Test func changingTheTemplateRedraws() {
        let page = PageRenderer(pageSize: .a4)
        page.layer.displayIfNeeded()
        page.template = .wideRuled
        #expect(page.layer.needsDisplay())
    }

    /// Pixels that differ from the paper colour in the bottom-right 150 pt.
    private func inkedPixels(_ template: PageTemplate) throws -> Int {
        let page = PageRenderer(pageSize: .a4, template: template)
        let side = 150
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let context = try #require(CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: CGFloat(side) - page.bounds.width, y: CGFloat(side) - page.bounds.height)
        UIGraphicsPushContext(context)
        page.draw(page.bounds)
        UIGraphicsPopContext()
        let paper = pixels[0..<4]
        return stride(from: 0, to: pixels.count, by: 4).count { pixels[$0..<$0 + 4].elementsEqual(paper) == false }
    }
}
