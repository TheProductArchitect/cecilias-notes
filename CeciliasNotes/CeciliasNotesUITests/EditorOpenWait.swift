import XCTest

extension XCUIApplication {
    /// True once the editor is on screen. Do NOT key this off
    /// `toolbars["Toolbar"]`: that AX element is the Customise sheet's
    /// keyboard accessory bar (present only while the title field is
    /// focused with an on-screen keyboard). The editor chrome itself is
    /// custom SwiftUI and never appears as a UIToolbar, so on runs where
    /// the accessory bar doesn't render (hardware keyboard, parallel
    /// clones, iOS 27 sims) the old wait failed with the editor open.
    /// Signals: the palette's undo button (iPad) or the mic (every
    /// device, canRecord == true everywhere).
    func waitForEditor(timeout: TimeInterval = 10) -> Bool {
        let signals = [
            buttons["arrow.uturn.backward"].firstMatch,
            buttons["mic"].firstMatch,
            toolbars["Toolbar"],
        ]
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if signals.contains(where: { $0.exists }) { return true }
            // iOS 17 hides the editor from tests while a new notebook's setup sheet is open.
            if #unavailable(iOS 18) {
                let done = buttons.matching(NSPredicate(format: "label ==[c] 'done'")).firstMatch
                if done.exists, done.isHittable { done.tap() }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
        print("CN-BUTTONS " + buttons.allElementsBoundByIndex.map { "\($0.label)|\($0.identifier)" }.joined(separator: "; "))
        return false
    }
}

extension XCTestCase {
    /// iPhone deliberately has no handwriting surface (canDraw == false):
    /// no tool palette, no Apple Pencil settings. Drawing-flow tests skip
    /// there, mirroring PhoneUITests' skip on iPad.
    var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    func skipOnPhone(_ why: String = "Drawing flows are iPad-only (iPhone has no handwriting)") throws {
        if isPhone { throw XCTSkip(why) }
    }
}
