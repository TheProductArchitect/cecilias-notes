import XCTest

/// Exhaustive control crawler. Opens a surface (library, editor,
/// settings), lists every interactive element in the accessibility
/// tree, taps each one the way a finger would (screen coordinate at
/// the element's centre), follows whatever opens (menus, popovers,
/// sheets) a few levels deep, and logs for every control whether the
/// app crashed, stalled, left the foreground, or did nothing visible.
///
/// Opt-in: runs only when `/tmp/cn-crawl-enabled` exists on the host,
/// so the normal `ui` gate skips it. Results are appended as JSON
/// lines to `/tmp/cn-crawl/<idiom>-<surface>.jsonl`.
@MainActor
final class CrawlUITests: XCTestCase {

    // MARK: Model

    struct Node {
        let key: String
        let type: XCUIElement.ElementType
        let label: String
        let identifier: String
        let frame: CGRect
        let enabled: Bool
    }

    private var app: XCUIApplication!
    private var surface = ""
    private var visited = Set<String>()
    private var actions = 0
    private var deadline = Date()
    private var screen = CGRect.zero
    private var setup: (() -> Void)!
    private var homeSig = Set<String>()
    private var relaunches = 0
    /// Controls that leave the surface (covered by another surface's
    /// crawl and by setup itself). Matched as key substrings.
    private var exclude: [String] = []
    /// Controls that are only long-pressed (their tap leaves the surface).
    private var noTap: [String] = []
    private var frames: [String: CGRect] = [:]
    private var lastState = 0
    /// True when the last snapshot showed Apple's Files picker.
    private var systemPickerUp = false
    private var pickerStreak = 0

    private let maxDepth = 3
    private let maxActions = 700
    private let interactive: Set<XCUIElement.ElementType> = [
        .button, .switch, .toggle, .slider, .cell, .link, .menuItem, .tab,
        .textField, .secureTextField, .searchField, .textView, .stepper,
        .segmentedControl, .picker, .pickerWheel, .colorWell, .checkBox,
        .radioButton, .popUpButton, .menuButton, .disclosureTriangle, .image,
    ]
    private let dismissLabels: Set<String> = [
        "cancel", "close", "done", "dismiss", "ok", "not now", "back", "xmark",
        "chevron.left", "chevron.down", "xmark.circle.fill", "skip", "later",
    ]

    
    /// System text-editing menu items — Apple's UI, not the app's.
    private static let systemLabels: Set<String> = [
        "AutoFill", "Contact", "Passwords", "Credit Card", "Previous Page", "Next Page",
        "Scan Text", "Paste", "Select", "Select All", "Cut", "Copy", "Look Up", "Translate",
        "Share…", "Search Web", "Format", "Writing Tools", "Forward", "Replace…",
    ]

    private var extraArguments: [String] = []

    /// Ten minutes of simulated speech in about a minute, pressing
    /// controls meanwhile. Stalls land in /tmp/cn-stalls (StallMonitor).
    func test_longDictation() throws {
        try FileManager.default.createDirectory(atPath: "/tmp/cn-stalls", withIntermediateDirectories: true)
        let tag = ProcessInfo.processInfo.environment["STALL_TAG"] ?? "new"
        extraArguments = ["-CNSimulatedSpeech", "-CNStallLog", "/tmp/cn-stalls/\(idiom)-dictation-\(tag).jsonl"]
        toEditor()
        XCTAssertTrue(app.buttons["mic"].firstMatch.waitForExistence(timeout: 30))
        app.buttons["mic"].firstMatch.tap()
        let dictate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'dictat'")).firstMatch
        XCTAssertTrue(dictate.waitForExistence(timeout: 8))
        dictate.tap()
        XCTAssertTrue(app.buttons["Stop recording"].firstMatch.waitForExistence(timeout: 15))
        let end = Date().addingTimeInterval(65)
        var slowest = 0.0
        while Date() < end {
            let start = Date()
            app.swipeUp(); app.swipeDown()
            slowest = max(slowest, Date().timeIntervalSince(start))
        }
        let start = Date()
        app.buttons["Stop recording"].firstMatch.tap()
        let stopped = app.buttons["Stop recording"].firstMatch.waitForNonExistence(timeout: 20)
        print("CN-DICTATION \(idiom) \(tag) slowestSwipePair=\(slowest) stop=\(Date().timeIntervalSince(start)) stopped=\(stopped)")
        try XCUIScreen.main.screenshot().pngRepresentation
            .write(to: URL(fileURLWithPath: "/tmp/cn-stalls/\(idiom)-\(tag).png"))
        XCTAssertTrue(stopped)
        // 1500 words need about ten pages, and the open editor shows them.
        if !isPhone {
            let pages = app.staticTexts.allElementsBoundByIndex.compactMap { text -> Int? in
                let parts = text.label.split(separator: " ")
                return parts.count >= 2 && parts[1].hasPrefix("page") ? Int(parts[0]) : nil
            }.max() ?? 0
            XCTAssertTrue((6...16).contains(pages), "\(pages) pages")
        }
    }

    // MARK: Layout sweep
    //
    // Library, editor and settings in portrait and landscape, at the
    // default and the largest accessibility text size. Saves a picture of
    // each to /tmp/cn-layout and lists buttons cut off by a screen edge
    // (rows that scroll sideways also show up there: read the pictures).

    func test_layout_defaultText() throws { try layoutSweep("default", []) }
    func test_layout_largestText() throws {
        try layoutSweep("largest", ["-UIPreferredContentSizeCategoryName",
                                    "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    private func layoutSweep(_ text: String, _ arguments: [String]) throws {
        extraArguments = arguments
        let dir = URL(fileURLWithPath: "/tmp/cn-layout")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { XCUIDevice.shared.orientation = .portrait }
        let surfaces: [(String, () -> Void)] = [
            ("library", toLibraryWithNotebook), ("editor", toEditor), ("settings", toSettings),
        ]
        var report = ""
        for (name, open) in surfaces {
            XCUIDevice.shared.orientation = .portrait
            open()
            for (side, orientation) in [("portrait", UIDeviceOrientation.portrait), ("landscape", .landscapeLeft)] {
                XCUIDevice.shared.orientation = orientation
                settle(1.5)
                XCTAssertEqual(app.state, .runningForeground, "\(name) \(side) \(text)")
                let bounds = app.frame
                let tag = "\(idiom)-\(Int(min(bounds.width, bounds.height)))-\(name)-\(side)-\(text)"
                try XCUIScreen.main.screenshot().pngRepresentation
                    .write(to: dir.appendingPathComponent(tag + ".png"))
                let cut = flatten().filter {
                    $0.type == .button && $0.frame.maxX > 0 && $0.frame.minX < bounds.maxX
                        && ($0.frame.minX < -2 || $0.frame.maxX > bounds.maxX + 2)
                }
                report += "\(tag) \(Int(bounds.width))x\(Int(bounds.height)) cut=\(cut.map { "\($0.label) \($0.frame.integral)" })\n"
            }
        }
        try report.write(to: dir.appendingPathComponent("\(idiom)-\(text).txt"), atomically: true, encoding: .utf8)
    }

    private var idiom: String { isPhone ? "iphone" : "ipad" }

    nonisolated override func setUpWithError() throws {
        guard FileManager.default.fileExists(atPath: "/tmp/cn-crawl-enabled") else {
            throw XCTSkip("Crawler is opt-in (touch /tmp/cn-crawl-enabled)")
        }
    }

    // MARK: Tests (one per surface)

    @MainActor func test_crawl_library() {
        exclude = ["|gearshape|"]; noTap = ["last modified"]
        crawl("library") { self.toLibraryWithNotebook() }
    }
    @MainActor func test_crawl_editor() {
        exclude = ["Back to library", "|chevron.left|Back"]
        crawl("editor") { self.toEditor() }
    }
    @MainActor func test_crawl_settings() {
        exclude = ["||done"]
        crawl("settings") { self.toSettings() }
    }
    @MainActor func test_crawl_onboarding() { crawl("onboarding") { self.launchFresh() } }

    /// Gesture battery on the page with every palette tool selected.
    @MainActor func test_gestures_editor() {
        surface = "gestures"
        exclude = ["Back to library"]
        resetLog()
        toEditor()
        screen = app.frame
        let toolKeys = flatten().filter { $0.type == .button && $0.frame.width < 80 }
        // No tool selected first, then each small button that keeps the
        // editor on screen (palette tools); others are skipped by the
        // "still in editor" check.
        var tools: [Node?] = [nil]
        tools.append(contentsOf: toolKeys.map { Optional($0) })
        let editorSig = keys()
        for tool in tools.prefix(40) {
            if let tool {
                tapPoint(tool.frame.center)
                settle(0.6)
                if !similar(keys(), editorSig) {
                    // Opened something — not a plain tool. Put it back.
                    if !restore(path: [], sig: editorSig) { continue }
                    continue
                }
            }
            let name = tool.map { $0.key } ?? "(default tool)"
            for gesture in Gesture.allCases {
                guard Date() < deadline || deadline == .distantPast else { break }
                let start = Date()
                perform(gesture)
                settle(0.4)
                let alive = ensureAlive()
                let took = Date().timeIntervalSince(start)
                log(["tool": name, "gesture": gesture.rawValue,
                     "result": alive ? (took > 12 ? "slow" : "ok") : "crash",
                     "seconds": round(took * 10) / 10])
                if !alive { toEditor() }
            }
            // Leave the page usable for the next tool.
            _ = restore(path: [], sig: editorSig)
        }
    }

    enum Gesture: String, CaseIterable {
        case tap, doubleTap, longPress, dragRight, dragDown, dragDiagonal, scribble
        case swipeLeft, swipeRight, swipeUp, swipeDown
        case pinchOut, pinchIn, rotate, twoFingerTap, edgeDragLeft, edgeDragTop
    }

    private func perform(_ g: Gesture) {
        let root = app.coordinate(withNormalizedOffset: .zero)
        func pt(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            root.withOffset(CGVector(dx: screen.width * x, dy: screen.height * y))
        }
        let target = app.windows.firstMatch
        switch g {
        case .tap: pt(0.5, 0.5).tap()
        case .doubleTap: pt(0.5, 0.5).doubleTap()
        case .longPress: pt(0.45, 0.55).press(forDuration: 1.2)
        case .dragRight: pt(0.3, 0.45).press(forDuration: 0.05, thenDragTo: pt(0.7, 0.45))
        case .dragDown: pt(0.5, 0.35).press(forDuration: 0.05, thenDragTo: pt(0.5, 0.65))
        case .dragDiagonal: pt(0.3, 0.4).press(forDuration: 0.05, thenDragTo: pt(0.65, 0.6))
        case .scribble:
            pt(0.35, 0.5).press(forDuration: 0.05, thenDragTo: pt(0.45, 0.42))
            pt(0.45, 0.42).press(forDuration: 0.05, thenDragTo: pt(0.55, 0.55))
            pt(0.55, 0.55).press(forDuration: 0.05, thenDragTo: pt(0.62, 0.44))
        case .swipeLeft: target.swipeLeft()
        case .swipeRight: target.swipeRight()
        case .swipeUp: target.swipeUp()
        case .swipeDown: target.swipeDown()
        case .pinchOut: target.pinch(withScale: 2.0, velocity: 1.5)
        case .pinchIn: target.pinch(withScale: 0.5, velocity: -1.5)
        case .rotate: target.rotate(0.6, withVelocity: 1.0)
        case .twoFingerTap:
            // XCUITest cannot place a two-finger tap on the full-screen
            // page (it reports the page as occluded); a near-1x pinch
            // puts two fingers down and up instead.
            target.pinch(withScale: 1.02, velocity: 0.5)
        case .edgeDragLeft: pt(0.005, 0.5).press(forDuration: 0.05, thenDragTo: pt(0.4, 0.5))
        case .edgeDragTop: pt(0.5, 0.005).press(forDuration: 0.05, thenDragTo: pt(0.5, 0.4))
        }
    }

    // MARK: Crawl driver
    //
    // A walk with memory, not a path replayer: press anything on screen
    // that has not been pressed yet (things the last press revealed
    // first, close/done buttons last). When nothing new is on screen,
    // reopen whatever revealed a still-unpressed control, then try
    // dismissing, then relaunch. Ends when a fresh launch has nothing
    // left.

    private var opener: [String: String] = [:]
    private var attempts: [String: Int] = [:]
    private var lastAdded = Set<String>()
    /// Reopen taps that revealed nothing unpressed, per opener: after a
    /// few, stop trying it so the walk can dismiss or relaunch instead.
    private var futile: [String: Int] = [:]

    private func crawl(_ name: String, minutes: Double = Double(ProcessInfo.processInfo.environment["CRAWL_MINUTES"] ?? "") ?? 50, _ setup: @escaping () -> Void) {
        continueAfterFailure = true
        surface = name
        self.setup = setup
        resetLog()
        deadline = Date().addingTimeInterval(minutes * 60)
        if extraArguments.isEmpty {
            extraArguments = ["-CNStallLog", "/tmp/cn-stalls/\(idiom)-walk-\(name).jsonl"]
        }
        setup()
        screen = app.frame
        settle(1.0)
        homeSig = keys()
        log(["event": "home", "elements": homeSig.count])
        var idle = 0
        var stoppedBy = "complete"
        while true {
            if actions >= maxActions { stoppedBy = "actionBudget"; break }
            if Date() >= deadline { stoppedBy = "timeBudget"; break }
            guard ensureAlive() else {
                log(["event": "crashOutsideAction"])
                relaunch()
                continue
            }
            let nodes = flatten()
            if systemPickerUp {
                // Apple's Files picker: note it, cancel it, never drive it.
                pickerStreak += 1
                log(["event": "openedSystemPicker"])
                if pickerStreak > 3 { relaunch(); pickerStreak = 0; continue }
                let cancel = app.buttons["Cancel"].firstMatch
                if cancel.exists { cancel.tap() }
                else {
                    let root = app.coordinate(withNormalizedOffset: .zero)
                    root.withOffset(CGVector(dx: screen.width * 0.5, dy: screen.height * 0.1))
                        .press(forDuration: 0.05, thenDragTo:
                            root.withOffset(CGVector(dx: screen.width * 0.5, dy: screen.height * 0.97)))
                }
                settle(1.0)
                lastAdded = []
                continue
            }
            pickerStreak = 0
            if let (node, press) = choose(nodes) {
                idle = 0
                act(node, press: press)
                continue
            }
            if reopenSomething(nodes) { continue }
            idle += 1
            if idle <= 3 { dismissOnce(toward: homeSig, attempt: idle - 1) }
            else if idle == 4 { relaunch() }
            else { break }
        }
        let never = opener.keys.filter { !visited.contains($0) }
        for key in never.sorted() { log(["key": key, "result": "unreachable", "via": opener[key] ?? ""]) }
        log(["event": "finished", "actions": actions, "relaunches": relaunches,
             "neverReached": never.count, "stoppedBy": stoppedBy])
    }

    private func pressEligible(_ n: Node) -> Bool {
        n.type == .cell || ([.button, .image].contains(n.type) && n.frame.width >= 110 && n.frame.height >= 40)
    }

    private func isCloser(_ n: Node) -> Bool {
        dismissLabels.contains(n.label.lowercased()) || dismissLabels.contains(n.identifier.lowercased())
    }

    private func choose(_ nodes: [Node]) -> (Node, Bool)? {
        var fresh: [(Node, Bool)] = []
        var normal: [(Node, Bool)] = []
        var closers: [(Node, Bool)] = []
        for n in nodes {
            if !n.enabled {
                if !visited.contains(n.key) { visited.insert(n.key); log(["key": n.key, "result": "disabled"]) }
                continue
            }
            let tapAllowed = !noTap.contains { n.key.contains($0) }
            var item: (Node, Bool)?
            if tapAllowed, !visited.contains(n.key) { item = (n, false) }
            else if pressEligible(n), !visited.contains("press:" + n.key) { item = (n, true) }
            guard let item else { continue }
            if isCloser(n) { closers.append(item) }
            else if lastAdded.contains(n.key) { fresh.append(item) }
            else { normal.append(item) }
        }
        return fresh.first ?? normal.first ?? closers.first
    }

    /// Tap the control that revealed a still-unpressed one (or the
    /// control that revealed *that*), if it is on screen.
    private func reopenSomething(_ nodes: [Node]) -> Bool {
        let present = Dictionary(nodes.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for target in opener.keys.sorted() where !visited.contains(target) && attempts[target, default: 0] < 3 {
            var step = opener[target]
            var hops = 0
            while let s = step, hops < 6 {
                let press = s.hasPrefix("press:")
                let key = press ? String(s.dropFirst(6)) : s
                if let node = present[key], futile[s, default: 0] < 3 {
                    attempts[target, default: 0] += 1
                    if press { pressPoint(node.frame.center) } else { tapPoint(node.frame.center) }
                    settle(0.7)
                    handleSystemAlert()
                    lastAdded = keys().subtracting(Set(present.keys))
                    if lastAdded.allSatisfy({ visited.contains($0) }) { futile[s, default: 0] += 1 }
                    else { futile[s] = 0 }
                    return true
                }
                step = opener[key]
                hops += 1
            }
        }
        return false
    }

    private func act(_ node: Node, press: Bool) {
        actions += 1
        let id = (press ? "press:" : "") + node.key
        visited.insert(id)
        let before = keys()
        let stateBefore = lastState
        let shotBefore = press ? nil : app.screenshot().pngRepresentation
        let start = Date()
        if press { pressPoint(node.frame.center) } else { tapPoint(node.frame.center) }
        settle(0.7)
        handleSystemAlert()
        let alive = ensureAlive()
        let took = Date().timeIntervalSince(start)
        var entry: [String: Any] = [
            "key": node.key, "action": press ? "longPress" : "tap", "via": opener[node.key] ?? "",
            "frame": [Int(node.frame.minX), Int(node.frame.minY), Int(node.frame.width), Int(node.frame.height)],
            "seconds": round(took * 10) / 10,
        ]
        guard alive else {
            entry["result"] = "crash"
            log(entry)
            lastAdded = []
            relaunch()
            return
        }
        let after = keys()
        let added = after.subtracting(before)
        let removed = before.subtracting(after)
        var result = "ok"
        if added.isEmpty && removed.isEmpty {
            if press { result = "noMenu" }
            else if lastState == stateBefore, let shotBefore,
                    app.screenshot().pngRepresentation == shotBefore {
                result = "noVisibleChange"
            }
        }
        if took > 12 { result = "slow" }
        entry["result"] = result
        entry["added"] = added.count
        entry["removed"] = removed.count
        log(entry)
        for key in added where opener[key] == nil && !visited.contains(key) { opener[key] = id }
        lastAdded = added
    }

    // MARK: State restore

    private func similar(_ cur: Set<String>, _ sig: Set<String>) -> Bool {
        let extra = cur.subtracting(sig).count
        let missing = sig.subtracting(cur).count
        return extra <= 2 && missing <= max(2, sig.count / 10)
    }

    private func restore(path: [String], sig: Set<String>) -> Bool {
        if similar(keys(), sig) { return true }
        for attempt in 0..<4 {
            dismissOnce(toward: sig, attempt: attempt)
            if similar(keys(), sig) { return true }
        }
        return false
    }

    private func dismissOnce(toward sig: Set<String>, attempt: Int) {
        handleSystemAlert()
        let alert = app.alerts.firstMatch
        if alert.exists {
            let buttons = alert.buttons.allElementsBoundByIndex
            (buttons.first(where: { dismissLabels.contains($0.label.lowercased()) }) ?? buttons.first)?.tap()
            settle(0.5)
            return
        }
        let extras = flatten().filter { !sig.contains($0.key) }
        if let closer = extras.first(where: { $0.type == .button && isCloser($0) }) {
            tapPoint(closer.frame.center)
            settle(0.6)
            return
        }
        let root = app.coordinate(withNormalizedOffset: .zero)
        switch attempt % 3 {
        case 0:
            // Status-bar strip: outside every popover / menu, harmless.
            tapPoint(CGPoint(x: screen.width * 0.5, y: 6))
        case 1:
            root.withOffset(CGVector(dx: screen.width * 0.5, dy: screen.height * 0.12))
                .press(forDuration: 0.05, thenDragTo:
                    root.withOffset(CGVector(dx: screen.width * 0.5, dy: screen.height * 0.95)))
        default:
            tapPoint(CGPoint(x: screen.width * 0.5, y: 6))
        }
        settle(0.6)
    }

    private func relaunch() {
        relaunches += 1
        setup()
        settle(1.0)
        homeSig = keys()
        lastAdded = []
        futile = [:]
    }

    // MARK: Snapshot helpers

    private func flatten() -> [Node] {
        guard let snap = try? app.snapshot() else { return [] }
        var out: [Node] = []
        var seen: [String: Int] = [:]
        var hasher = Hasher()
        var picker = false
        // The word suggestions sit in the keyboard's area but outside its
        // element; they are the system's, and different on every key press.
        var keyboard = CGRect.null
        func findKeyboard(_ s: XCUIElementSnapshot) {
            if s.elementType == .keyboard { keyboard = s.frame.insetBy(dx: 0, dy: -60) }
            else { for c in s.children { findKeyboard(c) } }
        }
        findKeyboard(snap)
        func walk(_ s: XCUIElementSnapshot) {
            if s.elementType == .keyboard || s.elementType == .statusBar { return }
            if s.identifier.hasPrefix("DOC.") { picker = true; return }
            let f = s.frame
            if let v = s.value { hasher.combine(String("\(v)".prefix(80))) }
            hasher.combine(s.isSelected)
            hasher.combine(s.label)
            if interactive.contains(s.elementType), f.width >= 6, f.height >= 6,
               screen.isEmpty || screen.contains(f.center),
               s.label == "Done" || !keyboard.contains(f.center) {
                // Decorative images are not controls.
                if !(s.elementType == .image && s.label.isEmpty && s.identifier.isEmpty),
                   !Self.systemLabels.contains(s.label), !s.identifier.hasPrefix("assistant") {
                    let base = "\(s.elementType.rawValue)|\(Self.normalise(s.identifier))|\(Self.normalise(s.label))"
                    let n = seen[base, default: 0]
                    seen[base] = n + 1
                    let key = n == 0 ? base : "\(base)#\(n)"
                    if !exclude.contains(where: { key.contains($0) }) {
                        if frames[key] == nil { frames[key] = f }
                        out.append(Node(key: key, type: s.elementType,
                                        label: s.label, identifier: s.identifier, frame: f, enabled: s.isEnabled))
                    }
                }
            }
            for c in s.children { walk(c) }
        }
        walk(snap)
        systemPickerUp = picker
        lastState = hasher.finalize()
        return out
    }

    private func keys() -> Set<String> { Set(flatten().map(\.key)) }

    /// Timers, dates and counters must not look like new elements.
    private static func normalise(_ s: String) -> String {
        var out = ""
        var lastDigit = false
        for ch in s.prefix(60) {
            if ch.isNumber { if !lastDigit { out.append("0") }; lastDigit = true }
            else { out.append(ch); lastDigit = false }
        }
        return out
    }

    // MARK: Low-level actions

    private func tapPoint(_ p: CGPoint) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x, dy: p.y)).tap()
    }

    private func pressPoint(_ p: CGPoint) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: p.x, dy: p.y)).press(forDuration: 1.0)
    }

    private func settle(_ t: TimeInterval) { Thread.sleep(forTimeInterval: t) }

    /// False when the app died. Brings it back if a control sent the
    /// user to another app (Safari, Settings, Files).
    private func ensureAlive() -> Bool {
        switch app.state {
        case .runningForeground: return true
        case .runningBackground, .runningBackgroundSuspended:
            log(["event": "leftApp"])
            app.activate()
            settle(1.0)
            return app.state == .runningForeground
        default: return false
        }
    }

    private func handleSystemAlert() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        guard alert.exists else { return }
        let buttons = alert.buttons.allElementsBoundByIndex
        let preferred = ["Allow", "OK", "Allow While Using App", "Allow Full Access", "Continue"]
        (buttons.first(where: { preferred.contains($0.label) }) ?? buttons.last)?.tap()
        settle(0.5)
    }

    // MARK: Logging

    private var logURL: URL {
        URL(fileURLWithPath: "/tmp/cn-crawl/\(idiom)-\(surface).jsonl")
    }

    private func resetLog() {
        try? FileManager.default.createDirectory(atPath: "/tmp/cn-crawl", withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: logURL)
        if deadline < Date() { deadline = Date().addingTimeInterval(30 * 60) }
    }

    private func log(_ entry: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        var line = data
        line.append(0x0A)
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line); try? h.close()
        } else {
            try? line.write(to: logURL)
        }
    }

    // MARK: Surface setup

    private func launchFresh() {
        app?.terminate()
        app = XCUIApplication()
        app.launchArguments += ["-uiTesting"] + extraArguments
        app.launch()
        _ = app.textFields["Your name"].waitForExistence(timeout: 12)
    }

    private func toLibrary() {
        launchFresh()
        let nameField = app.textFields["Your name"]
        if nameField.exists {
            nameField.tap()
            nameField.typeText("Crawler")
            let continues = app.buttons.matching(identifier: "Continue").allElementsBoundByIndex
            (continues.first(where: { $0.isHittable }) ?? app.buttons["Continue"].firstMatch).tap()
        }
        for label in ["OK", "Allow", "Continue"] {
            let b = app.alerts.buttons[label]
            if b.waitForExistence(timeout: 2) { b.tap(); break }
        }
        let personalising = app.staticTexts["Personalising your app…"]
        let overlayDeadline = Date().addingTimeInterval(20)
        while personalising.exists && Date() < overlayDeadline { settle(0.5) }
        let ok = app.alerts.buttons["OK"].firstMatch
        if ok.waitForExistence(timeout: 6) { ok.tap(); settle(0.5) }
    }

    private func createSubjectAndNotebook() {
        let newSubject = app.buttons["+ new subject"].firstMatch
        guard newSubject.waitForExistence(timeout: 10) else { return }
        let hittable = Date().addingTimeInterval(10)
        while !newSubject.isHittable && Date() < hittable { settle(0.5) }
        newSubject.tap()
        settle(1.0)
        if isPhone {
            if app.keyboards.firstMatch.waitForExistence(timeout: 4) { app.typeText("\n") }
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        }
        settle(1.0)
        let cta = app.buttons[isPhone ? "+ new notebook" : "New notebook"].firstMatch
        guard cta.waitForExistence(timeout: 8) else { return }
        let enabled = Date().addingTimeInterval(8)
        while !cta.isEnabled && Date() < enabled { settle(0.5) }
        cta.tap()
        _ = app.waitForEditor(timeout: 12)
        dismissCustomisePanel()
    }

    private func dismissCustomisePanel() {
        settle(1.0)
        if isPhone, app.keyboards.firstMatch.exists { app.typeText("\n"); settle(0.5) }
        let done = app.buttons.matching(NSPredicate(format: "label ==[c] 'done'"))
        guard done.firstMatch.waitForExistence(timeout: 5) else { return }
        for i in 0..<done.count {
            let b = done.element(boundBy: i)
            guard b.exists, b.frame.width > 1, b.frame.height > 1 else { continue }
            b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            break
        }
        settle(1.0)
    }

    private func toEditor() {
        toLibrary()
        createSubjectAndNotebook()
    }

    private func toLibraryWithNotebook() {
        toEditor()
        let back = app.buttons["Back to library"].firstMatch
        if back.waitForExistence(timeout: 5) {
            back.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        settle(1.5)
    }

    private func toSettings() {
        toLibraryWithNotebook()
        let gear = app.buttons.matching(identifier: "gearshape").firstMatch
        if gear.waitForExistence(timeout: 8) { gear.tap() }
        settle(1.0)
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
