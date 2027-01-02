import XCTest

/// Files and devices the app was not designed around. Run by
/// `.verify/tools/rough.sh`, which puts each simulator's settings and the
/// path of its share inbox in `/tmp/cn-chaos/<udid>.json`.
@MainActor
final class RoughUITests: XCTestCase {
    struct Setup: Decodable { var inbox: String; var args: [String]; var part: Int?; var parts: Int? }
    let app = XCUIApplication()
    var setup: Setup!
    var out = ""

    override func setUpWithError() throws {
        continueAfterFailure = true
        let id = ProcessInfo.processInfo.environment["SIMULATOR_UDID"] ?? ""
        guard let data = FileManager.default.contents(atPath: "/tmp/cn-chaos/\(id).json") else { throw XCTSkip("rough run only") }
        setup = try JSONDecoder().decode(Setup.self, from: data)
        out = "/tmp/cn-chaos/out-\(id)"
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { XCUIDevice.shared.orientation = .portrait }

    func shot(_ name: String) {
        try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
    }
    func launch(_ root: String, _ extra: [String] = []) {
        app.launchArguments = ["-CNHermeticRoot", root, "-app.onboarding.completed", "YES",
                               "-ceciliasnotes.resume.enabled", "NO"] + setup.args + extra
        app.launch()
    }
    func freshRoot(_ name: String) throws -> String {
        let root = "\(out)/root-\(name)"
        try? FileManager.default.removeItem(atPath: root)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    /// Every file in /tmp/cn-chaos/rough, shared into the app one at a time.
    func test_hostileFiles() throws {
        let fm = FileManager.default, source = "/tmp/cn-chaos/rough"
        for (i, name) in try fm.contentsOfDirectory(atPath: source).sorted().enumerated() where i % (setup.parts ?? 1) == setup.part ?? 0 {
            try? fm.removeItem(atPath: setup.inbox)
            try fm.createDirectory(atPath: setup.inbox, withIntermediateDirectories: true)
            try fm.copyItem(atPath: "\(source)/\(name)", toPath: "\(setup.inbox)/\(name)")
            launch(try freshRoot("files"), ["-CNKeepShareInbox"])
            sleep(4)
            shot("file-\(name)")
            let done = app.buttons["Done"].firstMatch
            if name.hasSuffix(".pdf"), done.exists {
                let all = app.buttons["Select All"].firstMatch
                if all.exists { all.tap(); usleep(500_000) }
                shot("file-\(name)-picked")
                if done.isEnabled {
                    done.tap(); let start = Date()
                    while Date().timeIntervalSince(start) < 60, !((try? fm.contentsOfDirectory(atPath: setup.inbox)) ?? []).isEmpty { usleep(500_000) }
                    print("CN-ROUGH \(name): in after \(Int(Date().timeIntervalSince(start))) s")
                    XCTAssertEqual(try? fm.contentsOfDirectory(atPath: setup.inbox), [], "\(name) was not imported")
                    sleep(4); shot("file-\(name)-in")
                }
            }
            if app.state == .runningForeground { app.swipeUp(); sleep(1) }
            let left = (try? fm.contentsOfDirectory(atPath: setup.inbox)) ?? []
            print("CN-ROUGH \(name): \(app.state == .runningForeground ? "alive" : "DIED") left=\(left)")
            XCTAssertEqual(app.state, .runningForeground, name)
            app.terminate()
        }
        try? fm.removeItem(atPath: setup.inbox)
    }

    /// Settings opened, and the app left and reopened, while a long PDF is added.
    func test_otherThingsDuringALongImport() throws {
        let fm = FileManager.default, name = "g-300-pages.pdf"
        try? fm.removeItem(atPath: setup.inbox)
        try fm.createDirectory(atPath: setup.inbox, withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/tmp/cn-chaos/rough/\(name)", toPath: "\(setup.inbox)/\(name)")
        launch(try freshRoot("long"), ["-CNKeepShareInbox"])
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        let all = app.buttons["Select All"].firstMatch
        XCTAssertTrue(all.waitForExistence(timeout: 10)); all.tap()
        XCTAssertTrue(app.buttons["Deselect All"].firstMatch.waitForExistence(timeout: 5)); done.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'importing'")).firstMatch.waitForExistence(timeout: 3), "it says so")
        shot("importing")
        XCUIDevice.shared.press(.home); sleep(1); app.activate(); sleep(1)
        XCTAssertFalse(app.buttons["Done"].firstMatch.exists, "the same file is not offered again")
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 3)); settings.tap()
        let start = Date()
        while Date().timeIntervalSince(start) < 40, !((try? fm.contentsOfDirectory(atPath: setup.inbox)) ?? []).isEmpty { usleep(500_000) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: setup.inbox), [])
        sleep(4); shot("settings-still-open")
        closeSheet(); sleep(2); shot("library")
        let books = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] '300'"))
        XCTAssertTrue(books.firstMatch.waitForExistence(timeout: 5)); books.firstMatch.tap()
        XCTAssertTrue(app.waitForEditor(timeout: 15), "touches still work"); shot("opened")
    }

    /// The everyday path on an unusual device.
    func test_deviceTour() throws {
        launch(try freshRoot("tour"))
        let subject = app.buttons["+ new subject"].firstMatch
        if !subject.waitForExistence(timeout: 15) { shot("no-library"); openSidebar() }
        XCTAssertTrue(subject.waitForExistence(timeout: 5)); check("library")
        subject.tap()
        if app.keyboards.firstMatch.waitForExistence(timeout: 4) { app.typeText("\n") }
        let notebook = app.buttons["+ new notebook"].firstMatch
        XCTAssertTrue(notebook.waitForExistence(timeout: 10)); notebook.tap()
        sleep(2); check("setup-sheet")
        closeSheet()
        XCTAssertTrue(app.waitForEditor(timeout: 15)); check("editor")
        if !isPhone {
            pick("Pen"); drag(0.3, 0.4, 0.6, 0.45); drag(0.3, 0.5, 0.6, 0.55)
            pick("Shape"); drag(0.3, 0.6, 0.5, 0.7); pick("Cursor"); check("written")
        }
        for (name, side) in [("landscape", UIDeviceOrientation.landscapeLeft), ("portrait", .portrait)] {
            XCUIDevice.shared.orientation = side; sleep(2); check("editor-" + name)
        }
        let strip = app.buttons["rectangle.bottomthird.inset.filled"].firstMatch
        if strip.exists { strip.tap(); sleep(1); let add = app.buttons["add-page"].firstMatch; if add.waitForExistence(timeout: 3) { add.tap(); sleep(1) }; check("pages") }
        let more = app.buttons["ellipsis"].firstMatch
        if more.exists { more.tap(); sleep(1); check("menu"); app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.9)).tap(); sleep(1) }
        XCUIDevice.shared.press(.home); sleep(1); app.activate(); XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15)); sleep(1); check("back-again")
        let back = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Back'")).firstMatch
        XCTAssertTrue(back.exists, "way back to the library"); if back.exists { back.tap() }
        sleep(2); check("library-again")
        let gear = app.buttons["gearshape"].firstMatch
        XCTAssertTrue(gear.waitForExistence(timeout: 5)); gear.tap(); sleep(2); check("settings")
    }

    /// One tap on + adds one page, every time.
    func test_addPageTwentyTimes() throws {
        launch(try freshRoot("pages"))
        XCTAssertTrue(app.buttons["+ new subject"].firstMatch.waitForExistence(timeout: 15))
        app.buttons["+ new subject"].firstMatch.tap()
        if app.keyboards.firstMatch.waitForExistence(timeout: 4) { app.typeText("\n") }
        XCTAssertTrue(app.buttons["+ new notebook"].firstMatch.waitForExistence(timeout: 10)); app.buttons["+ new notebook"].firstMatch.tap()
        sleep(2); closeSheet()
        app.buttons["rectangle.bottomthird.inset.filled"].firstMatch.tap()
        let add = app.buttons["add-page"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        for i in 1...20 {
            let before = add.frame
            add.tap(); usleep(1_200_000)
            if i < 5 { print("CN-ROUGH add \(i): \(before.minX) -> \(add.frame.minX)"); if before.minX == add.frame.minX { shot("add-\(i)") } }
        }
        app.buttons["chevron.left"].firstMatch.exists ? app.buttons["chevron.left"].firstMatch.tap() : app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Back'")).firstMatch.tap()
        sleep(2)
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] ' pages'")).firstMatch
        print("CN-ROUGH card: \(card.exists ? card.label : "none")"); shot("card")
        XCTAssertTrue(card.label.contains("21 pages"), card.label)
    }

    /// The first tap on + after turning the device and opening the strip.
    func test_addPageAfterTurning() throws {
        for round in 1...3 {
            launch(try freshRoot("turning"))
            XCTAssertTrue(app.buttons["+ new subject"].firstMatch.waitForExistence(timeout: 15))
            app.buttons["+ new subject"].firstMatch.tap()
            if app.keyboards.firstMatch.waitForExistence(timeout: 4) { app.typeText("\n") }
            XCTAssertTrue(app.buttons["+ new notebook"].firstMatch.waitForExistence(timeout: 10)); app.buttons["+ new notebook"].firstMatch.tap()
            sleep(2); closeSheet()
            let strip = app.buttons["rectangle.bottomthird.inset.filled"].firstMatch, add = app.buttons["add-page"].firstMatch
            for i in 1...3 {
                XCUIDevice.shared.orientation = .landscapeLeft; usleep(1_500_000)
                XCUIDevice.shared.orientation = .portrait; usleep(1_500_000)
                strip.tap()
                XCTAssertTrue(add.waitForExistence(timeout: 5))
                var tries = 0, x = add.frame.minX
                repeat { x = add.frame.minX; add.tap(); usleep(1_300_000); tries += 1 } while add.frame.minX == x && tries < 4
                print("CN-ROUGH round \(round) turn \(i): \(tries) taps, + at \(add.frame)")
                XCTAssertEqual(tries, 1)
                strip.tap(); usleep(700_000)
            }
        }
    }

    /// Links to notebooks that are gone, half a link, nonsense; then a
    /// recording with the microphone refused (`rough.sh` refuses it).
    func test_oddLinksAndNoMicrophone() throws {
        launch(try freshRoot("links"))
        XCTAssertTrue(app.buttons["+ new subject"].firstMatch.waitForExistence(timeout: 15))
        let gone = UUID().uuidString
        for link in ["open/\(gone)", "open/", "open/%F0%9F%93%93", "notebook/\(gone)/page/\(gone)", "notebook/page/", "notebook/\(gone)/page", "nothing?a=b#c", "inbox", "", "settings", "library"] {
            app.open(URL(string: "ceciliasnotes://" + link)!)
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), link); usleep(700_000)
            XCTAssertEqual(app.state, .runningForeground, link)
        }
        shot("links")
        let done = app.buttons["done"].firstMatch; if done.exists, done.isHittable { done.tap(); sleep(1) }
        app.open(URL(string: "ceciliasnotes://quick-capture")!)
        XCTAssertTrue(app.waitForEditor(timeout: 15)); sleep(1); closeSheet()
        for choice in ["voice", "dictat"] {
            app.buttons["mic"].firstMatch.tap(); sleep(1); shot("mic-menu")
            let item = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", choice)).allElementsBoundByIndex.first { $0.isHittable }
            XCTAssertNotNil(item, choice); item?.tap(); sleep(3)
            shot("mic-" + choice)
            let alert = app.alerts.firstMatch
            print("CN-ROUGH mic \(choice): \(alert.exists ? alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " / ") : "no message")")
            XCTAssertTrue(alert.exists, "says why it can't record")
            if alert.exists { alert.buttons["OK"].firstMatch.tap(); sleep(1) }
            if app.state != .runningForeground { app.activate(); sleep(1) }
        }
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// Every kind of thing on a page is handled the same way: press and
    /// hold moves it, and a hold let go in place offers Delete.
    /// `/tmp/cn-chaos/things.ceciliabook` has one of each on two pages.
    func test_holdMovesAndDeletesEverything() throws {
        try openThings()
        let places: [(String, Double, Double)] = [("recording", 0.5, 0.08), ("text", 0.2, 0.18), ("photo", 0.25, 0.32),
                                                  ("sticky", 0.7, 0.32), ("shape", 0.25, 0.51), ("pdf", 0.7, 0.55)]
        for (name, x, y) in places {
            let end = (name == "recording" || name == "text") ? x : 0.5
            let oldBefore = look(at: y), newBefore = look(at: 0.84)
            on(x, y).press(forDuration: 0.6, thenDragTo: on(end, 0.84), withVelocity: 300, thenHoldForDuration: 0.3); sleep(1)
            shot("hold-\(name)-moved")
            XCTAssertNotEqual(look(at: y), oldBefore, "\(name) left its old place")
            XCTAssertNotEqual(look(at: 0.84), newBefore, "\(name) is where it was dropped")
            XCTAssertTrue(menuOpens(at: on(end, 0.84)), "\(name) has a menu"); shot("hold-\(name)-menu")
            let delete = menuItem("Delete"); if delete.exists { delete.tap(); sleep(1) }
            XCTAssertEqual(look(at: 0.84), newBefore, "\(name) was deleted")
        }
        shot("hold-empty")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "holding something never opens the keyboard")
    }

    /// A recording moves the same way whatever tool is chosen, also when
    /// the finger draws.
    func test_holdMovesARecordingWithEveryTool() throws {
        try openThings(["-ceciliasnotes.canvas.fingerDrawingMode", "always"])
        for (i, tool) in ["Pen", "Highlighter", "Eraser", "Lasso", "Shape", "Text", "Cursor"].enumerated() {
            let button = app.buttons.matching(NSPredicate(format: "label ==[c] %@ OR label ==[c] %@", tool, tool + ", selected"))
                .allElementsBoundByIndex.first { $0.frame.width > 1 && $0.frame.width < 100 }
            print("CN-ROUGH \(tool) \(button == nil ? "has no button" : "chosen")")
            button?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); sleep(1)
            // Away from the top and bottom, where the page scrolls along.
            let start = clip.frame.midY, by = i == 0 ? 0.35 : i % 2 == 1 ? -0.15 : 0.15
            let middle = (start - page.minY) / page.height
            on(0.5, middle).press(forDuration: 0.6, thenDragTo: on(0.5, middle + by), withVelocity: 300, thenHoldForDuration: 0.3); sleep(1)
            shot("tool-\(tool)")
            XCTAssertEqual(clip.frame.midY - start, by * page.height, accuracy: 30, "moved with \(tool)")
        }
    }

    /// The pixels of a thin band across the page.
    func look(at y: Double) -> Data? {
        let image = app.screenshot().image, scale = image.scale
        let band = CGRect(x: page.minX + 0.08 * page.width, y: page.minY + (y - 0.035) * page.height, width: 0.84 * page.width, height: 0.07 * page.height)
        return image.cgImage?.cropping(to: band.applying(CGAffineTransform(scaleX: scale, y: scale)).integral).flatMap { UIImage(cgImage: $0).pngData() }
    }

    func test_holdAndTheRestOfThePage() throws {
        try openThings()
        // Flicking over a recording scrolls.
        let first = clip.frame
        on(0.6, 0.08).press(forDuration: 0.02, thenDragTo: on(0.6, -0.04), withVelocity: .default, thenHoldForDuration: 0.1); sleep(1); shot("rest-scrolled")
        XCTAssertLessThan(clip.frame.minY, first.minY - 30, "a quick drag scrolls the page")
        for _ in 0..<2 { on(0.5, 0.6).press(forDuration: 0.02, thenDragTo: on(0.5, 0.9), withVelocity: .default, thenHoldForDuration: 0); sleep(1) }
        shot("rest-back"); measure()
        on(0.6, 0.08).press(forDuration: 0.02, thenDragTo: on(0.32, 0.08), withVelocity: .default, thenHoldForDuration: 0); sleep(1); shot("rest-seeked")
        // A tap plays, another pauses.
        on(0.14, 0.08).tap()
        XCTAssertTrue(app.buttons["Pause"].firstMatch.waitForExistence(timeout: 5), "a tap plays"); shot("rest-playing")
        on(0.14, 0.08).tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 5), "another pauses")
        // Adjust shows handles; a tap beside hides them.
        XCTAssertTrue(menuOpens(at: on(0.25, 0.32))); if menuItem("Adjust").exists { menuItem("Adjust").tap() }; sleep(1); shot("rest-adjust-photo")
        on(0.5, 0.95).tap(); sleep(1); shot("rest-adjust-done")
        on(0.7, 0.32).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "a tap on a sticky note types in it"); app.typeText("more "); shot("rest-sticky")
        on(0.1, 0.62).tap(); sleep(1); on(0.25, 0.32).tap(); sleep(1); shot("rest-photo-tapped")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "a tap on a photo does not start text")
        on(0.1, 0.62).tap(); sleep(1)
        if isPhone {
            on(0.2, 0.75).tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "a tap on the page types again"); app.typeText("new"); shot("rest-text")
            on(0.2, 0.68).tap(); sleep(1)
        }
        // Held at the bottom edge the page moves along, onto the next page.
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97))
        on(0.5, 0.08).press(forDuration: 0.6, thenDragTo: bottom, withVelocity: 300, thenHoldForDuration: 3.5); sleep(2); shot("rest-carried")
        XCTAssertTrue(clip.exists && app.frame.intersects(clip.frame), "the recording came along")
        print("CN-ROUGH carried: \(first) -> \(clip.frame)")
        XCTAssertEqual(app.state, .runningForeground)
    }

    var clip: XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Audio recording'")).firstMatch
    }
    var page = CGRect.zero
    func openThings(_ extra: [String] = []) throws {
        let fm = FileManager.default
        try? fm.removeItem(atPath: setup.inbox)
        try fm.createDirectory(atPath: setup.inbox, withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/tmp/cn-chaos/things.ceciliabook", toPath: "\(setup.inbox)/things.ceciliabook")
        launch(try freshRoot("things"), ["-CNKeepShareInbox"] + extra)
        // It opens by itself; a tap while it does would land on the page.
        if !clip.waitForExistence(timeout: 10) {
            let card = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'last modified'")).firstMatch
            XCTAssertTrue(card.waitForExistence(timeout: 10)); card.tap()
        }
        XCTAssertTrue(clip.waitForExistence(timeout: 12)); sleep(2); shot("things")
        measure()
    }
    func measure() {
        // The recording is 0.8 of an A4 page wide and sits at 0.05 of its height.
        let f = clip.frame, zoom = f.width / (595 * 0.8)
        page = CGRect(x: f.midX - 595 * zoom / 2, y: f.midY - (0.05 * 842 + 25) * zoom, width: 595 * zoom, height: 842 * zoom)
        print("CN-ROUGH page \(page) clip \(f) screen \(app.frame.size)")
    }
    func on(_ x: Double, _ y: Double) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: page.minX + x * page.width, dy: page.minY + y * page.height))
    }
    func menuItem(_ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND (elementType == %d OR elementType == %d)", name,
            XCUIElement.ElementType.menuItem.rawValue, XCUIElement.ElementType.button.rawValue)).firstMatch
    }
    func menuOpens(at point: XCUICoordinate) -> Bool {
        point.press(forDuration: 0.7)
        return menuItem("Delete").waitForExistence(timeout: 1.5)
    }

    func openSidebar() { app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'sidebar'")).firstMatch.tap(); sleep(1) }
    func closeSheet() {
        if app.keyboards.firstMatch.exists { app.typeText("\n"); usleep(600_000) }
        let done = app.buttons.matching(NSPredicate(format: "label ==[c] 'done'")).allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(done, "the setup sheet can be closed"); done?.tap(); sleep(1)
    }
    func pick(_ name: String) {
        let tool = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", name, name + ", selected")).allElementsBoundByIndex.first { $0.frame.width > 1 && $0.frame.width < 100 }
        XCTAssertNotNil(tool, name); tool?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); usleep(500_000)
    }
    func drag(_ x: Double, _ y: Double, _ x2: Double, _ y2: Double) {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: x2, dy: y2)), withVelocity: .default, thenHoldForDuration: 0)
    }
    /// A picture, and any small control partly off the screen.
    func check(_ step: String) {
        XCTAssertEqual(app.state, .runningForeground, step)
        shot("tour-" + step)
        let screen = app.frame
        for b in app.buttons.allElementsBoundByIndex.prefix(70) {
            let f = b.frame
            if f.width > 1, f.width < 90, f.height < 90, screen.intersects(f.insetBy(dx: -60, dy: -60)), !screen.insetBy(dx: -2, dy: -2).contains(f) {
                print("CN-OFF \(step): \(b.label) \(f) screen \(screen.size)")
            }
        }
    }
}
