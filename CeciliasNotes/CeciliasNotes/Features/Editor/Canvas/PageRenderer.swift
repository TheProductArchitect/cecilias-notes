import SwiftUI
import UIKit

/// Draws the page paper colour, the template pattern (lined, grid, dots,
/// cornell, etc.) and the page-boundary shadow.
///
/// Step 5.5: stripped of every PDF / highlight code path. PDF page
/// content renders via `PDFPageElementsOverlayView` (Step 4.5) and
/// highlights via `HighlightElementsOverlayView` (Step 5.5); both
/// mount as separate hosts inside the same renderer's subview
/// hierarchy. The legacy `pdfSourceURL` / `pdfPageIndex` /
/// `PDFTextAnnotationStore` / pulse-subscription scaffolding all
/// went away in one pass.
///
/// PageRenderer sits *behind* PKCanvasView inside the scroll view's
/// content view, so they zoom together. Its frame and the canvas
/// frame are kept in sync by the canvas container coordinator.
final class PageRenderer: UIView {

    // MARK: Configuration
    private(set) var pageSize: PageSize
    var template: PageTemplate {
        didSet { if template != oldValue { setNeedsDisplay() } }
    }

    /// Pin the paper colour to its light-mode value regardless of the
    /// trait collection. Used by the customise panel's template
    /// thumbnails — they draw off-screen, so the view's
    /// `traitCollection` doesn't always rebuild from
    /// `overrideUserInterfaceStyle` and the dark-mode colour branch
    /// would paint a near-black thumb.
    var forceLightAppearance: Bool = false

    // MARK: Init

    init(pageSize: PageSize, template: PageTemplate = .blank) {
        self.pageSize  = pageSize
        self.template  = template
        super.init(frame: CGRect(origin: .zero, size: pageSize.pointSize))
        configureLayer()
        contentMode  = .redraw
        isOpaque     = true
        clearsContextBeforeDrawing = false
        backgroundColor = .clear   // we paint in draw(_:)

        // iOS 17+ replacement for `traitCollectionDidChange`. Re-paint
        // the page when the interface style flips so the paper colour
        // tracks light/dark.
        registerForTraitChanges(
            [UITraitUserInterfaceStyle.self]
        ) { (view: PageRenderer, _: UITraitCollection) in
            view.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Public mutators

    /// Update the renderer's paper size. The frame is *not* touched
    /// here — the host (the canvas coordinator) owns layout and will
    /// resize the view directly. This separation is what lets the
    /// editor's last page auto-grow vertically without `update`
    /// snapping the renderer back to a fixed pageSize.pointSize.
    func update(pageSize: PageSize) {
        self.pageSize = pageSize
        setNeedsDisplay()
    }

    // MARK: Layer / shadow

    private func configureLayer() {
        // Page-boundary shadow — second of only two shadows in the entire app.
        layer.shadowColor   = UIColor.black.cgColor
        layer.shadowOffset  = CGSize(width: 0, height: 1)
        layer.shadowRadius  = 4
        layer.shadowOpacity = 0.08
        layer.masksToBounds = false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(rect: bounds).cgPath
    }

    // MARK: - Drawing

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let isDark = !forceLightAppearance
            && traitCollection.userInterfaceStyle == .dark
        let paper  = isDark ? UIColor(hex: "#1C1C1A") : UIColor(hex: "#FAFAF8")
        ctx.setFillColor(paper.cgColor)
        ctx.fill(self.bounds)
        TemplatePatternView(template: template)
            .draw(CGContextPen(context: ctx), size: bounds.size)
    }

}

private struct CGContextPen: TemplatePen {
    let context: CGContext

    func stroke(_ path: Path, color: Color, lineWidth: CGFloat) {
        context.addPath(path.cgPath)
        context.setStrokeColor(UIColor(color).cgColor)
        context.setLineWidth(lineWidth)
        context.strokePath()
    }

    func fill(_ path: Path, color: Color) {
        context.addPath(path.cgPath)
        context.setFillColor(UIColor(color).cgColor)
        context.fillPath()
    }
}
