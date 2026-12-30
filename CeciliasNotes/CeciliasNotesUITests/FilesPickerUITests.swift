import XCTest

/// The two entry points to Apple's Files picker. The picker runs in its
/// own process, so a dropped presentation looks like "nothing happened".
final class FilesPickerUITests: XCTestCase {

    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor
    private func completeOnboarding(name: String, in app: XCUIApplication) {
        let nameField = app.textFields["Your name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10))
        nameField.tap()
        nameField.typeText(name)
        let continueButton = app.buttons["Continue"]
        XCTAssertTrue(continueButton.waitForExistence(timeout: 5))
        continueButton.tap()
        for label in ["OK", "Allow", "Continue", "Don't Allow"] {
            let button = app.alerts.buttons[label].firstMatch
            if button.waitForExistence(timeout: 2) { button.tap(); break }
        }
    }

    @MainActor
    private func openNewNotebook() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting"]
        app.launch()
        completeOnboarding(name: "Reviewer", in: app)

        // Onboarding ends behind a full-screen "Personalising your
        // app…" overlay that lingers over the library for several
        // seconds; taps during it land on the overlay and silently
        // do nothing. Wait it out before driving the library.
        let personalising = app.staticTexts["Personalising your app…"]
        let overlayDeadline = Date().addingTimeInterval(20)
        while personalising.exists && Date() < overlayDeadline {
            Thread.sleep(forTimeInterval: 0.5)
        }

        // The "You have changed the icon for Cecilia's Notes" alert
        // surfaces AFTER the personalising overlay clears — not
        // during onboarding, where completeOnboarding already looks
        // for it. It scrims the whole library; dismiss it or every
        // tap below lands on the scrim.
        let iconAlertOK = app.alerts.buttons["OK"].firstMatch
        if iconAlertOK.waitForExistence(timeout: 8) {
            iconAlertOK.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }

        // Step: create a new subject.
        let newSubjectCTA = app.buttons["+ new subject"].firstMatch
        XCTAssertTrue(newSubjectCTA.waitForExistence(timeout: 8),
                      "Library empty-state '+ new subject' CTA should appear")
        let hittableDeadline = Date().addingTimeInterval(10)
        while !newSubjectCTA.isHittable && Date() < hittableDeadline {
            Thread.sleep(forTimeInterval: 0.5)
        }
        newSubjectCTA.tap()
        // Commit the inline subject rename WITHOUT typing: on
        // hardware-keyboard simulators the rename field may never
        // receive keyboard focus, so `typeText` fails the test
        // before the flow under test even runs. Tapping a neutral
        // spot ends editing and keeps the default subject name.
        Thread.sleep(forTimeInterval: 1.0)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        Thread.sleep(forTimeInterval: 1.0)

        // Step (implicit in the report): a notebook, so the editor
        // and its mic button exist. Use the library toolbar's primary
        // "New notebook" button — it enables once a subject exists;
        // the sidebar's "+ new notebook" footer proved untappable in
        // automation (bottom-edge hit region).
        let newNotebookCTA = app.buttons["New notebook"].firstMatch
        XCTAssertTrue(newNotebookCTA.waitForExistence(timeout: 8),
                      "Library toolbar 'New notebook' button should exist")
        let enabledDeadline = Date().addingTimeInterval(8)
        while !newNotebookCTA.isEnabled && Date() < enabledDeadline {
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(newNotebookCTA.isEnabled,
                      "'New notebook' should enable once a subject exists")
        newNotebookCTA.tap()

        XCTAssertTrue(app.buttons["mic"].firstMatch.waitForExistence(timeout: 15), "editor should open")
        return app
    }

    /// Files shows either its own Cancel button or a browser bar.
    @MainActor
    private func assertPicker(in app: XCUIApplication, _ what: String) {
        let doc = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'DOC.'")).firstMatch
        let shown = doc.waitForExistence(timeout: 10)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = what; shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(shown, "\(what) should show the Files picker")
    }

    @MainActor
    func test_saveToFiles_showsPicker() throws {
        let app = openNewNotebook()
        let done = app.buttons["done"].firstMatch
        if done.waitForExistence(timeout: 3) { done.tap() }
        let export = app.buttons["Share or export"].firstMatch
        XCTAssertTrue(export.waitForExistence(timeout: 8))
        export.tap()
        let markdown = app.buttons["Markdown"].firstMatch
        XCTAssertTrue(markdown.waitForExistence(timeout: 8))
        markdown.tap()
        app.buttons["Export Markdown"].firstMatch.tap()
        let save = app.buttons["Save to Files…"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 20))
        save.tap()
        assertPicker(in: app, "Save to Files")
    }

    @MainActor
    func test_openPDF_showsPicker() throws {
        let app = openNewNotebook()
        app.buttons["Back to library"].firstMatch
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let open = app.buttons["Open PDF"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        open.tap()
        assertPicker(in: app, "Open PDF")
    }
}
