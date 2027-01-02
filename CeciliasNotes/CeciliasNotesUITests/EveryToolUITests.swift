import XCTest

/// Everything a person can pick while writing, used the way they would use
/// it. Run by `.verify/tools/rough.sh`; the pictures are for looking at.
extension RoughUITests {
    // MARK: Drawing (iPad)

    func test_everyInk() throws {
        try newPage()
        let inks = [("Pen", ["Pen", "Fountain Pen", "Monoline"]), ("Pencil", ["Pencil", "Crayon"]), ("Brush", ["Brush", "Marker"]), ("Highlighter", ["Highlighter"])]
        var row = 0.24
        for (tile, kinds) in inks {
            for kind in kinds {
                if kinds.count > 1 {
                    tool(tile).press(forDuration: 0.9)
                    let choice = button(kind, wide: true)
                    XCTAssertTrue(choice.waitForExistence(timeout: 3), "\(kind) is offered"); choice.tap(); usleep(600_000)
                } else { tool(tile).tap(); usleep(400_000) }
                XCTAssertTrue(changes(row) { scribble(row) }, "\(kind) draws")
                row += 0.07
            }
        }
        shot("inks")
        for _ in 0..<8 { app.buttons["arrow.uturn.backward"].firstMatch.tap(); usleep(250_000) }
        sleep(1); shot("inks-undone")
        XCTAssertFalse(app.buttons["arrow.uturn.backward"].firstMatch.isEnabled, "every stroke was undone")
        for _ in 0..<8 { app.buttons["arrow.uturn.forward"].firstMatch.tap(); usleep(250_000) }
        sleep(1); shot("inks-redone")
    }

    func test_everyColourWidthAndOpacity() throws {
        try newPage()
        tool("Pen").tap(); usleep(400_000)
        openInk()
        let names = swatches(); print("CN-ROUGH colours \(names)"); shot("colour-picker")
        XCTAssertEqual(names.count, 8, "eight colours to choose")
        closePopover()
        var row = 0.22
        for name in names where name != "white" {
            openInk(); app.buttons[name].firstMatch.tap(); sleep(1)
            XCTAssertTrue(changes(row) { scribble(row) }, "\(name) draws")
            row += 0.05
        }
        shot("colours")
        for (place, label) in [(0.0, "thinnest"), (0.5, "middle"), (1.0, "thickest")] {
            openInk(); slide("Width", place); closePopover()
            XCTAssertTrue(changes(row) { scribble(row) }, "\(label) draws"); row += 0.055
        }
        openInk(); slide("Width", 0.5); slide("Opacity", 0.1); shot("faint-set"); closePopover()
        XCTAssertTrue(changes(row) { scribble(row) }, "faint ink draws")
        shot("widths")
    }

    func test_everyEraser() throws {
        try newPage()
        tool("Pen").tap(); usleep(400_000)
        let clean = look(0.3), cleanBelow = look(0.5)
        line(0.3); line(0.5); sleep(1)
        let drawn = look(0.3)
        eraser("Whole Stroke"); cross(0.3); sleep(1); shot("erase-whole")
        XCTAssertEqual(look(0.3), clean, "the whole stroke went")
        undo(); sleep(1); shot("erase-whole-undone"); XCTAssertEqual(look(0.3), drawn, "and came back")
        eraser("Pixel Eraser"); cross(0.3); sleep(1); shot("erase-pixel")
        XCTAssertNotEqual(look(0.3), drawn, "the pixel eraser cut it"); XCTAssertNotEqual(look(0.3), clean, "and left the rest")
        eraser("Erase Page")
        let confirm = app.buttons["Erase"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "asks first"); if confirm.exists { confirm.tap() }; sleep(1); shot("erase-page")
        XCTAssertEqual(look(0.3), clean); XCTAssertEqual(look(0.5), cleanBelow, "the page is empty")
        undo(); sleep(1); XCTAssertNotEqual(look(0.5), cleanBelow, "undo brings the page back"); shot("erase-undone")
        tool("Ruler").tap(); sleep(1); shot("ruler")
        XCTAssertEqual(app.state, .runningForeground)
    }

    func test_everyShape() throws {
        try newPage()
        var seen: [String: Data] = [:]
        for kind in ["rectangle", "rounded rect", "ellipse", "triangle", "arrow", "line", "star", "heart", "callout"] {
            tool("Shape").press(forDuration: 0.9)
            let choice = button(kind, wide: true)
            XCTAssertTrue(choice.waitForExistence(timeout: 3), "\(kind) is offered"); choice.tap(); sleep(1)
            let empty = look(0.35, 0.1)
            drag(0.3, 0.3, 0.6, 0.4); sleep(1); shot("shape-\(kind)")
            let drawn = look(0.35, 0.1)
            XCTAssertNotEqual(drawn, empty, "\(kind) is drawn")
            if let same = seen.first(where: { $0.value == drawn }) { XCTFail("\(kind) looks like \(same.key)") }
            seen[kind] = drawn
            undo(); sleep(1); XCTAssertEqual(look(0.35, 0.1), empty, "undo takes \(kind) away")
        }
    }

    // MARK: Text (every device)

    func test_everyTextStyle() throws {
        try newPage()
        if !isPhone { tool("Text").tap(); usleep(500_000) }
        let spot = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.3))
        spot.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6), "a tap starts text")
        app.typeText("Hello note"); sleep(1); shot("text-plain")
        app.typeKey("a", modifierFlags: .command); sleep(1)
        let bar = app.scrollViews.containing(.button, identifier: "bold").firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 4), "the style bar is there")
        print("CN-ROUGH bar \(bar.buttons.allElementsBoundByIndex.map { $0.label })")
        for name in ["bold", "italic", "underline", "strikethrough"] {
            XCTAssertTrue(textChanges { inBar(bar, name) }, "\(name) shows"); shot("text-\(name)")
            XCTAssertTrue(textChanges { inBar(bar, name) }, "\(name) goes off again")
        }
        let plain = words()
        for (menu, choices) in [("Body", ["H1", "H2", "H3", "Body"]), ("Sans", ["Serif", "Mono", "Sans"])] {
            var current = menu
            for choice in choices {
                XCTAssertTrue(textChanges { inBar(bar, current); let item = app.buttons[choice].firstMatch; if item.waitForExistence(timeout: 3) { item.tap() } else { XCTFail("\(choice) is offered") }; usleep(600_000) }, "\(choice) shows")
                shot("text-\(choice)"); current = choice
            }
            XCTAssertEqual(words(), plain, "back to \(menu) looks as before")
        }
        for name in ["S", "L", "M"] { XCTAssertTrue(textChanges { inBar(bar, name) }, "size \(name) shows") }
        let marks = bar.buttons.allElementsBoundByIndex.map(\.label)
        for name in ["Align Centre", "Align Right", "Align Left"] { XCTAssertTrue(textChanges { inBar(bar, name) }, "\(name) shows"); shot("text-\(name)") }
        for name in marks where name.lowercased().contains("list") || name.contains("number") {
            let before = words(); XCTAssertTrue(textChanges { inBar(bar, name) }, "\(name) shows"); shot("text-\(name)")
            inBar(bar, name); XCTAssertEqual(words(), before, "\(name) goes off again")
        }
        if let first = marks.firstIndex(of: "Default colour") {
            let colours = marks[first...].filter { !$0.isEmpty }
            XCTAssertEqual(colours.count, 9, "eight text colours and the default")
            for name in colours.dropFirst(2) { XCTAssertTrue(textChanges { inBar(bar, name) }, "\(name) text shows") }
            shot("text-coloured")
        } else { XCTFail("no colours") }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.16)).tap(); sleep(1); shot("text-done")
        XCTAssertEqual(app.state, .runningForeground)
    }

    func test_everyStickyColour() throws {
        try openThings()
        XCTAssertTrue(menuOpens(at: on(0.7, 0.32))); menuItem("Adjust").tap(); sleep(1)
        for name in ["Pink", "Blue", "Green", "Yellow"] {
            let dot = app.descendants(matching: .any)[name].firstMatch
            XCTAssertTrue(dot.waitForExistence(timeout: 4), "\(name) is offered")
            let before = look(at: 0.32); if dot.exists { dot.tap() }; sleep(1); shot("sticky-\(name)")
            XCTAssertNotEqual(look(at: 0.32), before, "\(name) shows")
        }
    }

    // MARK: Paper and covers

    func test_everyTemplateAndCover() throws {
        launch(try freshRoot("paper")); let sheet = makeNotebook(); XCTAssertTrue(sheet)
        if app.keyboards.firstMatch.exists { app.typeText("\n"); sleep(1) }
        let covers = ["Parchment", "Studio White", "Ash", "Coal", "Midnight", "Moss", "Dusk", "Ink Black"]
        if setup.part ?? 0 == 0 {
            for name in covers { reach(app.buttons["Cover \(name)"].firstMatch); XCTAssertTrue(app.buttons["Cover \(name)"].firstMatch.isSelected, name); shot("cover-\(name)") }
        }
        let all = ["blank", "narrow ruled", "wide ruled", "college ruled", "two column", "dot grid 5mm", "dot grid 10mm", "iso dots", "grid 5mm", "grid 10mm",
                   "engineering", "cornell", "music", "storyboard", "mind map", "week", "day", "tasks", "habits"]
        var previous: Data?
        for (i, name) in all.enumerated() where i % (setup.parts ?? 1) == setup.part ?? 0 {
            let choice = app.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] %@", "Template \(name)")).firstMatch
            if isPhone, !choice.exists { app.swipeUp(velocity: .slow); sleep(1) }
            XCTAssertTrue(choice.exists, "\(name) is offered"); guard choice.exists else { continue }
            reach(choice)
            if isPhone { for _ in 0..<2 { app.swipeDown(velocity: .fast) } }
            closeSheet(); sleep(1); shot("paper-\(name)")
            let now = look(0.5); XCTAssertNotEqual(now, previous, "\(name) looks different"); previous = now
            reopenSheet()
        }
    }

    // MARK: Recording

    func test_recordThenPlay() throws {
        try newPage()
        app.buttons["mic"].firstMatch.tap()
        let voice = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Voice note'")).firstMatch
        XCTAssertTrue(voice.waitForExistence(timeout: 4)); voice.tap(); sleep(3); shot("rec-going")
        let stop = app.buttons["Stop recording"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 5)); stop.tap(); sleep(2); shot("rec-made")
        playsTwice()
        // Closed and opened again, as the next day.
        app.terminate(); app.launch(); sleep(3)
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'last modified'")).firstMatch
        if !clip.exists, card.waitForExistence(timeout: 8) { card.tap() }
        XCTAssertTrue(clip.waitForExistence(timeout: 10)); sleep(1); playsTwice(); shot("rec-later")
    }
    private func playsTwice() {
        for round in 1...2 {
            let play = app.buttons["Play"].firstMatch, pause = app.buttons["Pause"].firstMatch
            XCTAssertTrue(play.waitForExistence(timeout: 5)); play.tap()
            XCTAssertTrue(pause.waitForExistence(timeout: 3), "plays, round \(round)")
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '0:02'")).firstMatch.waitForExistence(timeout: 6), "moves on, round \(round)")
            XCTAssertTrue(play.waitForExistence(timeout: 7), "stops at its end, round \(round)")
        }
    }

    // MARK: Helpers

    private func makeNotebook() -> Bool {
        let subject = app.buttons["+ new subject"].firstMatch
        if !subject.waitForExistence(timeout: 12) { openSidebar() }
        guard subject.waitForExistence(timeout: 5) else { return false }
        subject.tap()
        if app.keyboards.firstMatch.waitForExistence(timeout: 4) { app.typeText("\n") }
        let notebook = app.buttons["+ new notebook"].firstMatch
        guard notebook.waitForExistence(timeout: 10) else { return false }
        notebook.tap(); sleep(2); return true
    }
    private func newPage() throws {
        launch(try freshRoot("every")); XCTAssertTrue(makeNotebook()); closeSheet()
        XCTAssertTrue(app.waitForEditor(timeout: 15))
    }
    private func tool(_ name: String) -> XCUICoordinate {
        let match = app.buttons.matching(NSPredicate(format: "label == %@ OR label == %@", name, name + ", selected")).allElementsBoundByIndex
            .first { $0.frame.width > 1 && $0.frame.width < 100 }
        XCTAssertNotNil(match, name)
        return (match ?? app.buttons.firstMatch).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    }
    private func button(_ label: String, wide: Bool) -> XCUIElement {
        let all = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label))
        _ = all.firstMatch.waitForExistence(timeout: 3)
        return all.allElementsBoundByIndex.first { $0.frame.width > 55 && $0.isHittable && ($0.label == label || $0.label.hasPrefix(label + ",") ) } ?? all.firstMatch
    }
    private func openInk() { tool("Pen").tap(); _ = app.staticTexts["Presets"].firstMatch.waitForExistence(timeout: 3); usleep(400_000) }
    private func swatches() -> [String] {
        let top = app.staticTexts["Presets"].firstMatch.frame
        return app.buttons.allElementsBoundByIndex.filter { $0.frame.minY > top.minY && $0.frame.minY < top.maxY + 45 && $0.frame.width < 45 && $0.frame.minX >= top.minX - 10 && $0.frame.maxX < top.minX + 320 }.map(\.label)
    }
    private func closePopover() {
        let dim = app.otherElements["PopoverDismissRegion"].firstMatch
        if dim.exists { dim.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.95)).tap() }
        usleep(800_000)
    }
    private func slide(_ name: String, _ place: Double) { let s = app.sliders[name].firstMatch; XCTAssertTrue(s.exists, name); if s.exists { s.adjust(toNormalizedSliderPosition: place); usleep(300_000) } }
    private func eraser(_ mode: String) {
        tool("Eraser").press(forDuration: 0.9)
        let row = button(mode, wide: true); XCTAssertTrue(row.waitForExistence(timeout: 3), mode); row.tap(); sleep(1)
    }
    private func undo() { app.buttons["arrow.uturn.backward"].firstMatch.tap() }
    private func line(_ y: Double) { drag(0.25, y, 0.7, y) }
    private func cross(_ y: Double) { drag(0.45, y - 0.04, 0.46, y + 0.04) }
    private func scribble(_ y: Double) { drag(0.25, y - 0.01, 0.7, y + 0.01); usleep(900_000) }
    private func look(_ y: Double, _ half: Double = 0.02, from x: Double = 0.2) -> Data? {
        let image = app.screenshot().image, size = image.size, scale = image.scale
        let band = CGRect(x: x * size.width, y: (y - half) * size.height, width: 0.55 * size.width, height: 2 * half * size.height)
        return image.cgImage?.cropping(to: band.applying(CGAffineTransform(scaleX: scale, y: scale)).integral).flatMap { UIImage(cgImage: $0).pngData() }
    }
    private func changes(_ y: Double, _ act: () -> Void) -> Bool { let before = look(y); act(); return look(y) != before }
    private func words() -> Data? { look(0.33, 0.06, from: 0.04) }
    private func textChanges(_ act: () -> Void) -> Bool { let before = words(); act(); usleep(300_000); return words() != before }
    private func inBar(_ bar: XCUIElement, _ name: String) {
        let b = bar.buttons[name].firstMatch
        for _ in 0..<6 where b.exists && (b.frame.maxX > app.frame.maxX - 4 || b.frame.minX < 4) {
            let most = 0.7 * app.frame.width, by = max(-most, min(most, app.frame.midX - b.frame.midX))
            let from = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX - by / 2, dy: bar.frame.midY))
            from.press(forDuration: 0.02, thenDragTo: from.withOffset(CGVector(dx: by, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.1); usleep(300_000)
        }
        XCTAssertTrue(b.exists, name); if b.exists { b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }; usleep(300_000)
    }
    private func reach(_ element: XCUIElement) {
        XCTAssertTrue(element.exists); guard element.exists else { return }
        element.tap(); usleep(500_000)
    }
    private func reopenSheet() {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'more'")).firstMatch.tap(); usleep(700_000)
        let item = app.buttons["Customise Notebook…"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 3), "the sheet opens again"); if item.exists { item.tap() }; sleep(1)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the keyboard would cover the choices")
    }
}
