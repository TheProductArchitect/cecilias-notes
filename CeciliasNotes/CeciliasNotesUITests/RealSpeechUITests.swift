import XCTest

/// Records for real through the microphone and checks that a dictation
/// leaves a recording or a transcript, never an error or an empty page.
///
/// Opt-in: runs only when `/tmp/cn-speech/enabled` exists, because it
/// needs a microphone and someone (or `say`) speaking.
final class RealSpeechUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(FileManager.default.fileExists(atPath: "/tmp/cn-speech/enabled"),
                          "needs a microphone; see the comment above")
    }

    /// Accepts the microphone and speech prompts, which belong to the system.
    @MainActor
    private func acceptPrompts(for seconds: TimeInterval) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            for label in ["Allow", "OK"] {
                let button = springboard.alerts.buttons[label].firstMatch
                if button.exists { button.tap() }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    @MainActor
    func test_dictation_hearsSpeech() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-uiTesting"]
        app.launch()

        let nameField = app.textFields["Your name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10))
        nameField.tap()
        nameField.typeText("Speech")
        app.buttons["Continue"].tap()
        let ok = app.alerts.buttons["OK"].firstMatch
        if ok.waitForExistence(timeout: 8) { ok.tap() }

        let newSubject = app.buttons["+ new subject"].firstMatch
        XCTAssertTrue(newSubject.waitForExistence(timeout: 20))
        newSubject.tap()
        if app.keyboards.firstMatch.waitForExistence(timeout: 5) { app.typeText("\n") }
        let newNotebook = app.buttons["+ new notebook"].firstMatch
        XCTAssertTrue(newNotebook.waitForExistence(timeout: 8))
        newNotebook.tap()
        XCTAssertTrue(app.waitForEditor(timeout: 10))

        app.buttons["mic"].firstMatch.tap()
        let dictation = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Dictation'")).firstMatch
        XCTAssertTrue(dictation.waitForExistence(timeout: 8))
        dictation.tap()
        acceptPrompts(for: 10)

        // The script running this test speaks when it sees this file.
        FileManager.default.createFile(atPath: "/tmp/cn-speech/listening", contents: nil)
        acceptPrompts(for: 14)

        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
        let texts = app.descendants(matching: .any).allElementsBoundByIndex.prefix(400)
            .flatMap { [$0.label, $0.value as? String ?? ""] }
        try? texts.joined(separator: "\n").write(toFile: "/tmp/cn-speech/screen.txt", atomically: true, encoding: .utf8)
        if app.alerts.firstMatch.exists {
            let message = app.alerts.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            // Simulators often ship a speech model that can't load. The
            // app must say so rather than record on in silence.
            XCTAssertTrue(message.contains("without a live transcript"), message)
            throw XCTSkip("speech recognition doesn't work on this simulator; the app reported it")
        }
        XCTAssertTrue(texts.contains { $0.localizedCaseInsensitiveContains("Friday") },
                      "the spoken words should be on the page")
    }
}
