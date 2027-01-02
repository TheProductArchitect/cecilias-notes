import SwiftUI
import UIKit

/// Tap or drag sideways to seek. Up and down is left to the page, so a
/// recording never stops it scrolling; SwiftUI's drag takes both.
struct SeekSurface: UIViewRepresentable {
    /// 0...1 along the bar. `finished` is nil when the touch was taken over.
    let moved: (CGFloat) -> Void
    let finished: (CGFloat?) -> Void

    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) {
        view.moved = moved
        view.finished = finished
    }

    final class Surface: UIView, UIGestureRecognizerDelegate {
        var moved: (CGFloat) -> Void = { _ in }
        var finished: (CGFloat?) -> Void = { _ in }
        private let pan = UIPanGestureRecognizer()

        init() {
            super.init(frame: .zero)
            backgroundColor = .clear
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.addTarget(self, action: #selector(panned))
            addGestureRecognizer(pan)
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            var view = superview
            while let current = view {
                // Decided at once: sideways seeks, anything else scrolls.
                if let scroll = current as? UIScrollView { return scroll.panGestureRecognizer.require(toFail: pan) }
                view = current.superview
            }
        }

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard gesture === pan else { return true }
            let speed = pan.velocity(in: self)
            return abs(speed.x) > abs(speed.y)
        }

        private func place(_ gesture: UIGestureRecognizer) -> CGFloat {
            min(1, max(0, gesture.location(in: self).x / max(1, bounds.width)))
        }
        @objc private func tapped(_ tap: UITapGestureRecognizer) { finished(place(tap)) }
        @objc private func panned() {
            switch pan.state {
            case .began, .changed: moved(place(pan))
            case .ended: finished(place(pan))
            default: finished(nil)
            }
        }
    }
}
