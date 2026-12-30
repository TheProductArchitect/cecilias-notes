import AppKit
import PencilKit
import Testing
@testable import CeciliasNotesMac

/// Black ink must stay black on light paper when the Mac is in Dark Mode.
@MainActor
struct InkAppearanceMacTests {

    @Test func inkFollowsThePaperNotTheSystem() throws {
        let points = (0...20).map {
            PKStrokePoint(location: CGPoint(x: 10 + $0 * 4, y: 20), timeOffset: 0, size: CGSize(width: 12, height: 12),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        let drawing = PKDrawing(strokes: [PKStroke(ink: PKInk(.monoline, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()))])
        let rect = CGRect(x: 0, y: 0, width: 100, height: 40)
        for system in [NSAppearance.Name.aqua, .darkAqua] {
            var light = NSImage(), dark = NSImage()
            NSAppearance(named: system)?.performAsCurrentDrawingAppearance {
                light = drawing.image(from: rect, scale: 1, onDarkPaper: false)
                dark = drawing.image(from: rect, scale: 1, onDarkPaper: true)
            }
            #expect(try brightness(light) < 0.2)
            #expect(try brightness(dark) > 0.8)
        }
    }

    private func brightness(_ image: NSImage) throws -> CGFloat {
        let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let color = try #require(NSBitmapImageRep(cgImage: cg).colorAt(x: cg.width / 2, y: cg.height / 2)?.usingColorSpace(.deviceRGB))
        try #require(color.alphaComponent > 0.5)
        return color.brightnessComponent
    }
}
