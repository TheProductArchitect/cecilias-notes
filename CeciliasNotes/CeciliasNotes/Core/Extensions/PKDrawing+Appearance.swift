import PencilKit
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

extension PKDrawing {
    #if canImport(UIKit)
    typealias RenderedImage = UIImage
    #else
    typealias RenderedImage = NSImage
    #endif

    /// PencilKit lightens dark ink when the system is in Dark Mode. Say
    /// which paper the ink is for, so it stays readable whatever the system uses.
    nonisolated func image(from rect: CGRect, scale: CGFloat, onDarkPaper: Bool) -> RenderedImage {
        var result = RenderedImage()
        #if canImport(UIKit)
        UITraitCollection(userInterfaceStyle: onDarkPaper ? .dark : .light).performAsCurrent {
            result = image(from: rect, scale: scale)
        }
        #else
        NSAppearance(named: onDarkPaper ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            result = image(from: rect, scale: scale)
        }
        #endif
        return result
    }
}
