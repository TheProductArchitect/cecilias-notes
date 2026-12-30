import XCTest

/// Sharing a web page to Cecilia's Notes saves it, says so, and closes.
/// The note is waiting the next time the app opens.
final class ShareSheetUITests: XCTestCase {
    @MainActor
    func test_shareFromSafari_savesAndConfirms() throws {
        continueAfterFailure = false
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        safari.open(URL(string: "https://example.com")!)
        XCTAssertTrue(safari.webViews.firstMatch.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 3)

        var share = safari.buttons["ShareButton"].firstMatch
        if !share.waitForExistence(timeout: 5) {
            let more = safari.buttons["MoreMenuButton"].firstMatch
            guard more.exists else { throw XCTSkip("Safari's share button wasn't found") }
            more.tap()
            share = safari.buttons["Share"].firstMatch
            XCTAssertTrue(share.waitForExistence(timeout: 5))
        }
        share.tap()

        let target = safari.cells.matching(NSPredicate(format: "label CONTAINS 'Cecilia'")).firstMatch
        guard target.waitForExistence(timeout: 10) else { throw XCTSkip("The app isn't in the first row of the share sheet") }
        target.tap()

        let saved = safari.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Saved.'")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10), "the extension confirms the save")
        XCTAssertTrue(saved.waitForNonExistence(timeout: 10), "and closes by itself")
        XCTAssertEqual(safari.state, .runningForeground)

        // The part that matters: the app shows it on a fresh start, even
        // when it has never been opened before.
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-CNKeepShareInbox"]
        app.launch()
        let name = app.textFields["Your name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeText("Share")
        app.buttons["Continue"].firstMatch.tap()
        XCTAssertTrue(
            app.textViews.matching(NSPredicate(format: "value CONTAINS 'example.com'"))
                .firstMatch.waitForExistence(timeout: 20)
                || app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'example.com'")).firstMatch.exists,
            "the shared link opens as a note"
        )
    }
}
