import UIKit

/// Text view that reliably opens the keyboard. Asking once is not enough:
/// iOS refuses while the view is not on screen yet, or while another
/// field is closing.
final class FocusingTextView: UITextView, UIScribbleInteractionDelegate {
    /// The page text being edited, if any.
    static private(set) weak var focused: FocusingTextView?

    /// Whether this view should have the keyboard.
    var wantsFocus = false {
        didSet { if wantsFocus != oldValue { updateFocus() } }
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        // After an Apple Pencil tap iPadOS expects handwriting and leaves
        // the keyboard closed. These fields are for typing; handwriting
        // goes on the page.
        addInteraction(UIScribbleInteraction(delegate: self))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool { false }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateFocus()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { Self.focused = self }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted, Self.focused === self { Self.focused = nil }
        return accepted
    }

    /// Runs after the current SwiftUI update, and tries for about a second.
    private func updateFocus(attemptsLeft: Int = 12) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, self.wantsFocus != self.isFirstResponder else { return }
            guard self.wantsFocus else {
                _ = self.resignFirstResponder()
                return
            }
            if !self.becomeFirstResponder(), attemptsLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    self?.updateFocus(attemptsLeft: attemptsLeft - 1)
                }
            }
        }
    }
}
