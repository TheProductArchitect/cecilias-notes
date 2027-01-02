import XCTest

/// Rough treatment, run by `.verify/tools/chaos.sh`, which meanwhile sends
/// low-memory warnings, slows the app's processor and freezes it from outside.
@MainActor
final class ChaosUITests: XCTestCase {
    private let app = XCUIApplication()
    private let home = "/tmp/cn-chaos"

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(FileManager.default.fileExists(atPath: home + "/enabled"), "chaos run only")
    }

    private func launch(root: String, _ extra: [String] = []) {
        app.launchArguments = ["-CNHermeticRoot", root, "-app.onboarding.completed", "YES",
                               "-ceciliasnotes.resume.enabled", "NO"] + extra
        app.launch()
    }
    private func fresh(_ name: String) throws -> String {
        let root = "\(home)/\(name)"
        try? FileManager.default.removeItem(atPath: root)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }
    private func makeNotebook() {
        let subject = app.buttons["+ new subject"].firstMatch
        XCTAssertTrue(subject.waitForExistence(timeout: 20))
        subject.tap()
        if app.keyboards.firstMatch.waitForExistence(timeout: 4) { app.typeText("\n") }
        let notebook = app.buttons["+ new notebook"].firstMatch
        XCTAssertTrue(notebook.waitForExistence(timeout: 10))
        notebook.tap()
        XCTAssertTrue(app.waitForEditor(timeout: 20))
    }
    private func drag(_ x: Double, _ y: Double, _ x2: Double, _ y2: Double) {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
            .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x2, dy: y2)),
                   withVelocity: .fast, thenHoldForDuration: 0)
    }
    private func openNotebook(_ title: String) {
        let all = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH[c] 'all notes'")).firstMatch
        if all.waitForExistence(timeout: 15) { all.tap() }
        let book = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", title)).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 25))
        book.tap()
        if !app.waitForEditor(timeout: 8) {
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", title)).firstMatch.doubleTap()
            XCTAssertTrue(app.waitForEditor(timeout: 15))
        }
    }

    private func closeCustomise() {
        sleep(1)
        if app.keyboards.firstMatch.exists { app.typeText("\n"); usleep(500_000) }
        let done = app.buttons.matching(NSPredicate(format: "label ==[c] 'done'"))
        for i in 0..<done.count where done.element(boundBy: i).isHittable {
            done.element(boundBy: i).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); break
        }
        sleep(1)
    }
    /// The only notebook in "all notes", on an iPad in portrait.
    private func openFirstCard() {
        let all = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH[c] 'all notes'")).firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 15))
        all.tap(); sleep(1)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.32)).tap()
        XCTAssertTrue(app.waitForEditor(timeout: 15), "the notebook did not open")
        sleep(1)
    }
    private func pickPen() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: 0, dy: 0)).tap()
        let pen = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'pen'")).allElementsBoundByIndex.first { $0.isHittable }
        pen?.tap()
        usleep(600_000)
    }

    /// Handwriting made in an older release must still be there after the
    /// update. `.verify/tools/upgrade.sh` runs the first half against the old
    /// app and the second against the new one, with no launch arguments.
    func test_updateMakesNotes() throws {
        try skipOnPhone()
        app.launch()
        let name = app.textFields["Your name"]
        if name.waitForExistence(timeout: 6) {
            name.tap(); name.typeText("Alex")
            let tip = app.otherElements["UIContinuousPathIntroductionView"]
            if tip.waitForExistence(timeout: 2) { tip.buttons.firstMatch.tap() }
            app.buttons["Continue"].firstMatch.tap()
        }
        clearSystemAlerts()
        makeNotebook(); closeCustomise(); pickPen()
        for i in 0..<5 { drag(0.3, 0.35 + Double(i) * 0.06, 0.65, 0.38 + Double(i) * 0.06) }
        sleep(4)
        try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: home + "/update-before.png"))
        XCUIDevice.shared.press(.home); sleep(3)
    }
    func test_updateKeepsNotes() throws {
        try skipOnPhone()
        app.launch(); clearSystemAlerts(); openFirstCard(); sleep(2)
        try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: home + "/update-after.png"))
        pickPen(); drag(0.3, 0.7, 0.65, 0.72); sleep(4)
        XCUIDevice.shared.press(.home); sleep(3)
    }
    private func clearSystemAlerts() {
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            guard let alert = [app.alerts.firstMatch, board.alerts.firstMatch].first(where: { $0.waitForExistence(timeout: 3) }) else { return }
            alert.buttons.element(boundBy: max(0, alert.buttons.count - 1)).tap()
        }
    }

    /// The welcome step and the library behind it, over and over.
    func test_manyFirstLaunches() throws {
        for round in 0..<10 {
            app.launchArguments = ["-uiTesting"]
            app.launchEnvironment["DYLD_INSERT_LIBRARIES"] = home + "/rec.dylib"   // writes a crash trace
            app.launch()
            let name = app.textFields["Your name"]
            if name.waitForExistence(timeout: 6) { name.tap(); name.typeText("Alex"); app.buttons["Continue"].firstMatch.tap() }
            else { print("CN-CHAOS no name step") }
            for _ in 0..<5 { _ = app.buttons["Allow"].waitForExistence(timeout: 1) }
            XCTAssertEqual(app.state, .runningForeground, "round \(round)")
        }
    }

    /// Tools that also answer to a long press must still answer to a tap,
    /// once. On iOS 17 the long press used to swallow it.
    func test_toolsAnswerToTapAndHold() throws {
        try skipOnPhone()
        launch(root: try fresh("tools"))
        makeNotebook(); closeCustomise()
        func tool(_ name: String) throws -> XCUICoordinate {
            let all = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", name, name + ", selected")).allElementsBoundByIndex
            return try XCTUnwrap(all.first { $0.frame.width > 1 && $0.frame.width < 100 }, name)
                .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        }
        for name in ["Pen", "Pencil", "Brush", "Highlighter", "Eraser", "Lasso", "Pen"] {
            try tool(name).tap()
            XCTAssertTrue(app.buttons[name + ", selected"].waitForExistence(timeout: 3), "\(name) was not picked")
            try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: home + "/tool-\(name).png"))
        }
        drag(0.3, 0.4, 0.6, 0.45)
        XCTAssertTrue(app.buttons["arrow.uturn.backward"].firstMatch.waitForExistence(timeout: 3))
        sleep(1)
        XCTAssertTrue(app.buttons.matching(identifier: "arrow.uturn.backward").firstMatch.isEnabled, "the pen did not write")
        try tool("Pen").press(forDuration: 0.9); sleep(1)
        try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: home + "/tool-hold.png"))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'monoline'")).allElementsBoundByIndex.contains { $0.frame.width > 1 }
                      || app.staticTexts["Monoline"].exists, "holding the pen shows its kinds")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.8)).tap(); sleep(1)

        app.buttons["rectangle.bottomthird.inset.filled"].firstMatch.tap()
        let add = app.buttons["add-page"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap(); sleep(2)
        try app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: home + "/tool-page.png"))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS '2 pages'")).firstMatch.waitForExistence(timeout: 3), "one tap adds one page")
    }

    /// A minute of random use of a notebook full of large photos.
    func test_photosUnderPressure() throws {
        launch(root: home + "/photos", ["-CNStallLog", home + "/photos-stalls.jsonl"])
        openNotebook("Photos")
        var random = SystemRandomNumberGenerator()
        let pid = app.value(forKey: "processID") as? Int32
        let end = Date().addingTimeInterval(60)
        var steps = 0
        while Date() < end {
            switch Int.random(in: 0..<10, using: &random) {
            case 0...5: app.swipeUp(velocity: .fast)
            case 6: app.swipeDown(velocity: .fast)
            case 7: app.pinch(withScale: 1.6, velocity: 2)
            case 8: XCUIDevice.shared.orientation = Bool.random() ? .landscapeLeft : .portrait
            default:
                XCUIDevice.shared.press(.home); sleep(1); app.activate()
            }
            steps += 1
            // A swipe from the edge can go to the Home Screen; only stopping is a failure.
            if app.state != .runningForeground { XCTAssertNotEqual(app.state, .notRunning, "app died at step \(steps)"); app.activate() }
        }
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(app.waitForEditor(timeout: 15))
        XCTAssertEqual(pid, app.value(forKey: "processID") as? Int32, "the app was restarted")
        print("CN-CHAOS photos: survived \(steps) steps")
    }

    /// Kill the app at random moments while writing, six times.
    func test_killedWhileWriting() throws {
        try skipOnPhone()
        let root = try fresh("killed")
        var certain = 0
        for round in 0..<6 {
            launch(root: root)
            if round == 0 { makeNotebook(); closeCustomise() } else { openFirstCard() }
            pickPen()
            var drawn: [Date] = []
            for i in 0..<Int.random(in: 4...8) {
                let y = 0.35 + Double((i + round * 3) % 12) * 0.03
                drag(0.35, y, 0.6, y + 0.01)
                drawn.append(Date())
            }
            XCTAssertTrue(app.buttons["arrow.uturn.backward"].firstMatch.isEnabled, "round \(round): nothing was drawn")
            usleep(UInt32.random(in: 0...2_500_000))
            let pid = try XCTUnwrap(app.value(forKey: "processID") as? Int32)
            certain += drawn.filter { Date().timeIntervalSince($0) > 3 }.count
            kill(pid, SIGKILL)
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 10))
        }
        try "\(certain)".write(toFile: root + "/expected", atomically: true, encoding: .utf8)
    }

    /// Fill the disk while writing, then make room again.
    func test_diskFillsUp() throws {
        let disk = "/tmp/cn-chaos-disk"
        try XCTSkipUnless(FileManager.default.fileExists(atPath: disk + "/READY"), "no chaos disk")
        let root = disk + "/app", filler = disk + "/filler"
        try? FileManager.default.removeItem(atPath: root)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: filler); try? FileManager.default.removeItem(atPath: root) }
        launch(root: root)
        makeNotebook()
        FileManager.default.createFile(atPath: filler, contents: nil)
        let fd = Darwin.open(filler, O_WRONLY)
        for size in [1 << 20, 4096, 512] { let b = [UInt8](repeating: 1, count: size); while write(fd, b, size) == size {} }
        close(fd)
        for i in 0..<6 { drag(0.35, 0.4 + Double(i) * 0.03, 0.6, 0.41 + Double(i) * 0.03) }
        let warning = app.descendants(matching: .any)["low-storage"]
        XCTAssertTrue(warning.waitForExistence(timeout: 25), "no warning that the device is full")
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: home + "/full-\(UIDevice.current.userInterfaceIdiom.rawValue).png"))
        XCTAssertEqual(app.state, .runningForeground)
        // Opening the app while the disk is still full must not crash it.
        app.terminate(); launch(root: root); sleep(4)
        XCTAssertEqual(app.state, .runningForeground)
        let blocked = app.descendants(matching: .any)["storage-problem"].exists
        print("CN-CHAOS full disk, relaunch: \(blocked ? "explains the problem" : "library opens")")
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: home + "/full2-\(UIDevice.current.userInterfaceIdiom.rawValue).png"))
        try FileManager.default.removeItem(atPath: filler)
        app.terminate(); launch(root: root)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'page'")).firstMatch.waitForExistence(timeout: 15),
                      "the notebook is gone")
        XCTAssertFalse(app.descendants(matching: .any)["low-storage"].exists)
    }

    /// Open, write, close, forty times. chaos.sh records the memory: it must level off.
    func test_longSession() throws {
        try skipOnPhone()
        launch(root: try fresh("session"))
        makeNotebook(); closeCustomise()
        let back = app.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.05))
        for round in 0..<40 {
            if round > 0 { openFirstCard() }
            pickPen()
            for i in 0..<3 { let y = 0.35 + Double((round + i * 5) % 16) * 0.025; drag(0.35, y, 0.6, y + 0.01) }
            try "\(round)".write(toFile: home + "/session-round", atomically: true, encoding: .utf8)
            back.tap(); sleep(1)
            XCTAssertEqual(app.state, .runningForeground, "round \(round)")
        }
    }
}
