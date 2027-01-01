import XCTest

/// A first launch as a new user gets it. Every other UI test passes
/// `-uiTesting`, which turns off iCloud and the icon change, so none of
/// them covers what App Review sees.
///
/// Needs a fresh install (delete the app first); otherwise it skips the
/// name step and still walks the rest.
final class RealFirstRunUITests: XCTestCase {

    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    private func check(_ app: XCUIApplication, _ step: String) {
        XCTAssertEqual(app.state, .runningForeground, "App is not running after: \(step)")
        print("CN-FIRSTRUN ok: \(step)")
    }

    /// System alerts (icon change, local network, microphone) belong to SpringBoard.
    @MainActor
    private func clearAlerts(_ app: XCUIApplication, wait: TimeInterval = 2) {
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let alert = [app.alerts.firstMatch, board.alerts.firstMatch].first { $0.waitForExistence(timeout: wait) }
            guard let alert else { return }
            let button = alert.buttons.element(boundBy: max(0, alert.buttons.count - 1))
            print("CN-FIRSTRUN alert: \(alert.label) -> \(button.label)")
            button.tap()
        }
    }

    @MainActor
    func test_realFirstRun() throws {
        let app = XCUIApplication()
        app.launch()
        check(app, "launch")

        let name = app.textFields["Your name"]
        if name.waitForExistence(timeout: 8) {
            name.tap()
            name.typeText("Alex")
            // A new device shows a keyboard tip with its own "Continue".
            let tip = app.otherElements["UIContinuousPathIntroductionView"]
            if tip.waitForExistence(timeout: 2) { tip.buttons.firstMatch.tap() }
            app.buttons["Continue"].firstMatch.tap()
            check(app, "name entered")
        } else {
            print("CN-FIRSTRUN no name step")
        }
        // The library must work while the icon alert is still up. This query
        // times out if the main thread is stuck.
        sleep(3)
        _ = app.buttons["+ new subject"].firstMatch.exists
        check(app, "library behind the icon alert")
        clearAlerts(app, wait: 4)
        check(app, "icon change")

        let subject = app.buttons["+ new subject"].firstMatch
        if subject.waitForExistence(timeout: 8) {
            subject.tap()
            if app.keyboards.firstMatch.waitForExistence(timeout: 4) { app.typeText("\n") }
            check(app, "new subject")
        }
        let notebook = app.buttons["+ new notebook"].firstMatch
        XCTAssertTrue(notebook.waitForExistence(timeout: 8))
        notebook.tap()
        XCTAssertTrue(app.waitForEditor(timeout: 15))
        check(app, "editor open")

        let a = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        a.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.6)))
        check(app, "first stroke")

        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        check(app, "return from home screen")

        app.terminate()
        app.launch()
        sleep(5)
        check(app, "second launch")
        clearAlerts(app)
        check(app, "end")
    }
}
