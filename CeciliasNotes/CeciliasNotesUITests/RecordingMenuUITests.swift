import XCTest

/// While a voice note records, the editor toolbar must not re-render
/// with the 10 Hz recording clock. It used to: an open "More" menu was
/// rebuilt on every tick, pinning the main thread so each interaction
/// took a minute or more under XCUITest (and the menu was unusable by
/// hand).
final class RecordingMenuUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    private func makeApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting", "-CNSimulatedMic"]
        return app
    }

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
    func test_moreMenu_staysResponsiveWhileRecording() throws { try runMenuCheck(recording: true) }

    /// A new notebook opens with its name field focused and the keyboard
    /// up; the menu must cope with that on its own too.
    @MainActor
    func test_moreMenu_staysResponsiveWithKeyboardUp() throws { try runMenuCheck(recording: false) }

    /// Tapping the running timer scrolls to the page being recorded on.
    /// It used to freeze the app for good.
    @MainActor
    func test_timerPill_doesNotFreezeTheApp() throws { try runMenuCheck(recording: true, tapTimer: true) }

    @MainActor
    private func runMenuCheck(recording: Bool, tapTimer: Bool = false) throws {
        let app = makeApp()

        // The mic permission alert is a springboard alert — accept it
        // whenever it interrupts. (When the runner pre-grants via
        // `simctl privacy`, this monitor simply never fires.)
        addUIInterruptionMonitor(withDescription: "Microphone permission") { alert in
            for label in ["Allow", "OK"] {
                // firstMatch: the mic alert can expose two "Allow"
                // matches (iOS 27), and a bare query then can't tap.
                let button = alert.buttons[label].firstMatch
                if button.exists { button.tap(); return true }
            }
            return false
        }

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

        // Step: tap the microphone button. Its appearance is also the
        // "editor is open" signal — the editor toolbar is a custom
        // SwiftUI view, not a UIToolbar, so `app.toolbars` never
        // matches on iPad.
        let micButton = app.buttons["mic"].firstMatch
        XCTAssertTrue(micButton.waitForExistence(timeout: 15),
                      "Editor mic button should appear after creating a notebook")
        if recording { startRecording(micButton, in: app) }
        guard tapTimer else { return checkMenu(in: app) }
        let timer = app.buttons["Jump to active recording page"].firstMatch
        XCTAssertTrue(timer.waitForExistence(timeout: 8))
        // The first tap may scroll; the next ones find the page already
        // in place, which is the case that froze.
        for tap in 1...3 {
            let start = Date()
            timer.tap()
            XCTAssertTrue(app.buttons["Stop recording"].firstMatch.waitForExistence(timeout: 8),
                          "the app should still answer after tap \(tap) on the timer")
            XCTAssertLessThan(Date().timeIntervalSince(start), 20, "tap \(tap)")
        }
    }

    @MainActor
    private func startRecording(_ micButton: XCUIElement, in app: XCUIApplication) {
        micButton.tap()

        // Step: tap "Voice note".
        let voiceNoteOption = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Voice note'")
        ).firstMatch
        XCTAssertTrue(voiceNoteOption.waitForExistence(timeout: 8),
                      "Recording popover should present 'Voice note' option")
        voiceNoteOption.tap()

        // Interruption monitors only fire on the next interaction —
        // poke the app so a pending permission alert gets handled.
        app.tap()

        // THE assertion the reviewer's device failed: the app is
        // still alive in the seconds after the tap, while the
        // permission → session activation → engine start → placeholder
        // element sequence runs.
        let deadline = Date().addingTimeInterval(12)
        var sawRecordingUI = false
        while Date() < deadline {
            XCTAssertEqual(app.state, .runningForeground,
                           "App must not crash after tapping 'Voice note'")
            // Recording strip shows an elapsed timer + stop control.
            if app.buttons["Stop recording"].firstMatch.exists
                || app.buttons["stop.fill"].firstMatch.exists {
                sawRecordingUI = true
                break
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertEqual(app.state, .runningForeground)

        XCTAssertTrue(sawRecordingUI, "Recording UI should appear (simulated microphone)")
        addTeardownBlock {
            // Never leave the recorder running for the next test.
            app.terminate()
        }
    }

    @MainActor
    private func checkMenu(in app: XCUIApplication) {
        func timed(_ what: String, _ block: () -> Void) {
            let start = Date()
            block()
            let took = Date().timeIntervalSince(start)
            XCTAssertLessThan(took, 20, "\(what) took \(Int(took))s")
        }

        let more = app.buttons["More"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 8), "Editor toolbar should have a More menu")
        timed("Opening the More menu") { more.tap() }
        let customise = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Customise Notebook'")).firstMatch
        XCTAssertTrue(customise.waitForExistence(timeout: 8), "More menu should list Customise Notebook…")
        timed("Reading the open menu") { _ = app.buttons.count }
        timed("Choosing a menu item") { customise.tap() }
        timed("Reading the screen after the menu closed") { _ = app.buttons.count }
        XCTAssertEqual(app.state, .runningForeground)
    }
}
