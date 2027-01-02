// Mac control crawler for Cecilia's Notes.
//
// Launches the Debug Mac app in a throwaway home folder and presses every
// control it exposes through the Accessibility API (windows, sheets,
// popovers, and every menu-bar command), following what opens a few levels
// deep. Logs one JSON line per control to /tmp/cn-crawl/mac-<name>.jsonl.
//
//   swiftc -O Scripts/mac-crawl.swift -o /tmp/mac-crawl
//   /tmp/mac-crawl <path to .app binary> <throwaway home dir> <name> [minutes] [--gestures]
//
// Needs Accessibility access for the terminal that runs it.

import Cocoa
import ApplicationServices

setvbuf(stdout, nil, _IOLBF, 0)

let args = CommandLine.arguments
guard args.count >= 4 else { print("usage: mac-crawl <binary> <home> <name> [minutes] [--gestures]"); exit(2) }
let binary = args[1]
let fakeHome = args[2]
let runName = args[3]
let minutes = args.count > 4 ? (Double(args[4]) ?? 45) : 45
let wantGestures = args.contains("--gestures")
let gesturesOnly = args.contains("--gestures-only")
let maxDepth = 5
let maxActions = 1500
let deadline = Date().addingTimeInterval(minutes * 60)

guard AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) else {
    print("NOT TRUSTED: enable this terminal under System Settings > Privacy & Security > Accessibility")
    exit(3)
}

// MARK: Logging

let logPath = "/tmp/cn-crawl/mac-\(runName).jsonl"
try? FileManager.default.createDirectory(atPath: "/tmp/cn-crawl", withIntermediateDirectories: true)
FileManager.default.createFile(atPath: logPath, contents: nil)
func log(_ entry: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
    data.append(0x0A)
    if let h = FileHandle(forWritingAtPath: logPath) { h.seekToEndOfFile(); h.write(data); try? h.close() }
}

// MARK: App lifecycle

var process: Process?
var appEl: AXUIElement!
var pid: pid_t = 0
var relaunches = 0

func launch() {
    // macOS may refuse to bring a background-launched app forward while
    // the user is busy elsewhere; without that the app opens no window.
    for attempt in 1...6 {
        launchOnce()
        if !windows().isEmpty { return }
        log(["event": "noWindowAfterLaunch", "attempt": attempt])
    }
}

func launchOnce() {
    if let p = process, p.isRunning { p.terminate(); p.waitUntilExit() }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: binary)
    p.arguments = ["-CNHermeticRoot", fakeHome + "/HermeticStore", "-ApplePersistenceIgnoreState", "YES"]
    var env = ProcessInfo.processInfo.environment
    env["CFFIXED_USER_HOME"] = fakeHome
    env["HOME"] = fakeHome
    p.environment = env
    p.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
    p.standardError = FileHandle(forWritingAtPath: "/dev/null")
    try? p.run()
    process = p
    pid = p.processIdentifier
    appEl = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appEl, 6)
    // A SwiftUI app started in the background (another app is frontmost)
    // does not open its window until it is activated.
    let end = Date().addingTimeInterval(12)
    while Date() < end {
        Thread.sleep(forTimeInterval: 1)
        if !windows().isEmpty { break }
        NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
        AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
    NSRunningApplication(processIdentifier: pid)?.activate()
    Thread.sleep(forTimeInterval: 2.0)
}

func alive() -> Bool { process?.isRunning ?? false }

/// False when the app stops answering accessibility queries for 20 s.
func responsive() -> Bool {
    let end = Date().addingTimeInterval(20)
    while Date() < end {
        var v: AnyObject?
        let err = AXUIElementCopyAttributeValue(appEl, kAXRoleAttribute as CFString, &v)
        if err == .success { return true }
        if !alive() { return false }
        Thread.sleep(forTimeInterval: 1)
    }
    return false
}

// MARK: AX helpers

/// The app's windows. macOS lists none while another desktop is in front,
/// but still hands out the main one.
func windows() -> [AXUIElement] {
    if let all = attr(appEl, kAXWindowsAttribute) as? [AXUIElement], !all.isEmpty { return all }
    return [kAXFocusedWindowAttribute, kAXMainWindowAttribute].compactMap { attr(appEl, $0) }.prefix(1).map { $0 as! AXUIElement }
}

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}
func str(_ el: AXUIElement, _ name: String) -> String { (attr(el, name) as? String) ?? "" }
func actions(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    return AXUIElementCopyActionNames(el, &names) == .success ? (names as? [String] ?? []) : []
}
func normalise(_ full: String) -> String {
    // "…, last modified 3 minutes ago" changes by itself; not a new control.
    let s = full.components(separatedBy: ", last modified").first ?? full
    var out = ""; var lastDigit = false
    for ch in s.prefix(60) {
        if ch.isNumber { if !lastDigit { out.append("0") }; lastDigit = true }
        else if ch == "\n" { out.append(" "); lastDigit = false }
        else { out.append(ch); lastDigit = false }
    }
    return out
}

struct Node {
    let el: AXUIElement
    let key: String
    let role: String
    let label: String
    let enabled: Bool
    let acts: [String]
    let inMenuBar: Bool
}

let pressRoles: Set<String> = [
    "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
    "AXDisclosureTriangle", "AXLink", "AXSlider", "AXIncrementor", "AXTextField", "AXTextArea",
    "AXComboBox", "AXColorWell", "AXRow", "AXTab", "AXSwitch", "AXToggle",
]
let skipSubroles: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXFullScreenButton", "AXZoomButton"]
let skipMenuTitles: Set<String> = [
    "Apple", "Services", "Hide Others", "Show All", "Minimize", "Minimize All", "Zoom", "Zoom All",
    "Enter Full Screen", "Exit Full Screen", "Bring All to Front", "Start Dictation…", "Start Dictation",
    "Emoji & Symbols", "Speech", "Substitutions", "Spelling and Grammar", "Transformations", "AutoFill",
    "Page Setup…", "Tile Window to Left of Screen", "Tile Window to Right of Screen",
    "Move Window to Left Side of Screen", "Move Window to Right Side of Screen",
    "Replace Tiled Window", "Remove Window from Set", "Fill", "Center", "Move & Resize", "Full Screen Tile",
    "Writing Tools", "Font", "Text", "Show Tab Bar", "Show All Tabs", "Merge All Windows",
    "Move Tab to New Window", "Customize Toolbar…",
]
func skipTitle(_ t: String) -> Bool {
    skipMenuTitles.contains(t) || t.hasPrefix("Quit") || t.hasPrefix("Hide ") || t.hasPrefix("About ")
        && false
}

/// stateHash: every visible value, so a toggle that flips counts as a change.
func snapshot() -> (nodes: [Node], state: Int) {
    var out: [Node] = []
    var seen: [String: Int] = [:]
    var hasher = Hasher()
    var count = 0
    func walk(_ el: AXUIElement, depth: Int, menuBar: Bool, skipSubtree: Bool) {
        guard depth < 60, count < 6000 else { return }
        count += 1
        let role = str(el, kAXRoleAttribute)
        let subrole = str(el, kAXSubroleAttribute)
        let title = str(el, kAXTitleAttribute)
        let isMenuBar = menuBar || role == "AXMenuBar"
        if isMenuBar, (role == "AXMenuBarItem" || role == "AXMenuItem"), skipTitle(title) { return }
        let children = (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        if !isMenuBar {
            if let v = attr(el, kAXValueAttribute) { hasher.combine("\(v)".prefix(80).description) }
            hasher.combine(role); hasher.combine(title)
        }
        if !skipSubroles.contains(subrole), role != "AXMenuBarItem", role != "AXMenuBar", role != "AXMenu" {
            let acts = actions(el)
            let hasSubmenu = role == "AXMenuItem" && children.contains { str($0, kAXRoleAttribute) == "AXMenu" }
            let pressable = (acts.contains("AXPress") || pressRoles.contains(role)) && !hasSubmenu
                && role != "AXWindow" && role != "AXApplication" && role != "AXScrollBar"
            if pressable {
                var label = title
                if label.isEmpty { label = str(el, kAXDescriptionAttribute) }
                let ident = str(el, kAXIdentifierAttribute)
                if label.isEmpty, role != "AXTextField", role != "AXTextArea" {
                    label = (attr(el, kAXValueAttribute) as? String) ?? ""
                }
                if !(role == "AXMenuItem" && label.isEmpty) {
                    let base = "\(role)|\(normalise(ident))|\(normalise(label))"
                    let n = seen[base, default: 0]; seen[base] = n + 1
                    let enabled = (attr(el, kAXEnabledAttribute) as? Bool) ?? true
                    out.append(Node(el: el, key: n == 0 ? base : "\(base)#\(n)", role: role, label: label,
                                    enabled: enabled, acts: acts, inMenuBar: isMenuBar))
                }
            }
        }
        for c in children { walk(c, depth: depth + 1, menuBar: isMenuBar, skipSubtree: false) }
    }
    walk(appEl, depth: 0, menuBar: false, skipSubtree: false)
    if ((attr(appEl, kAXWindowsAttribute) as? [AXUIElement]) ?? []).isEmpty {
        windows().forEach { walk($0, depth: 1, menuBar: false, skipSubtree: false) }
    }
    return (out, hasher.finalize())
}
func keys() -> Set<String> { Set(snapshot().nodes.map(\.key)) }

// MARK: Actions

func escape() {
    for down in [true, false] {
        CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)?.postToPid(pid)
        Thread.sleep(forTimeInterval: 0.05)
    }
}

func perform(_ node: Node, menu: Bool) {
    if menu { AXUIElementPerformAction(node.el, "AXShowMenu" as CFString); return }
    switch node.role {
    case "AXTextField", "AXTextArea", "AXComboBox":
        AXUIElementSetAttributeValue(node.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    case "AXRow":
        AXUIElementSetAttributeValue(node.el, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        if node.acts.contains("AXPress") { AXUIElementPerformAction(node.el, kAXPressAction as CFString) }
    case "AXSlider", "AXIncrementor":
        AXUIElementPerformAction(node.el, kAXIncrementAction as CFString)
        AXUIElementPerformAction(node.el, kAXDecrementAction as CFString)
    default:
        AXUIElementPerformAction(node.el, kAXPressAction as CFString)
    }
}

// MARK: Crawl
//
// A walk with memory: press anything on screen that has not been pressed
// yet (things the last press revealed first, close/done buttons and
// menu-bar commands last). When nothing new is on screen, reopen whatever
// revealed a still-unpressed control, then dismiss, then relaunch (the
// throwaway store persists, so created notebooks stay). Ends when a fresh
// launch has nothing left.

var visited = Set<String>()
var actionCount = 0
var homeSig = Set<String>()
var opener: [String: String] = [:]
var attempts: [String: Int] = [:]
var lastAdded = Set<String>()
var gesturesDone = false
let dismissLabels: Set<String> = ["cancel", "close", "done", "dismiss", "ok", "not now", "back", "skip", "later", "don’t save", "don't save"]

func isCloser(_ n: Node) -> Bool { n.role == "AXButton" && dismissLabels.contains(n.label.lowercased()) }

func dismissOnce() {
    let extras = snapshot().nodes.filter { !homeSig.contains($0.key) && !$0.inMenuBar }
    if let closer = extras.first(where: isCloser) {
        AXUIElementPerformAction(closer.el, kAXPressAction as CFString)
    } else {
        escape()
    }
    Thread.sleep(forTimeInterval: 0.7)
}

func relaunch() {
    relaunches += 1
    launch()
    homeSig = keys()
    lastAdded = []
}

/// System open / save / print panels: note them and cancel, never drive them.
func isSystemPanel(_ added: Set<String>) -> Bool {
    let labels = Set(added.compactMap { $0.split(separator: "|", omittingEmptySubsequences: false).last.map(String.init) })
    return labels.contains("Cancel") && (labels.contains("Save") || labels.contains("Open") || labels.contains("Print")
                                         || labels.contains("Choose") || labels.contains("Export"))
        && added.contains { $0.contains("AXPopUpButton") || $0.contains("AXTextField") }
        && added.count > 12
}

func choose(_ nodes: [Node]) -> (Node, Bool)? {
    var fresh: [(Node, Bool)] = [], normal: [(Node, Bool)] = [], menuBar: [(Node, Bool)] = [], closers: [(Node, Bool)] = []
    for n in nodes {
        if !n.enabled {
            if !visited.contains(n.key) { visited.insert(n.key); log(["key": n.key, "result": "disabled"]) }
            continue
        }
        var item: (Node, Bool)?
        if !visited.contains(n.key) { item = (n, false) }
        else if n.acts.contains("AXShowMenu"), !n.inMenuBar, n.role != "AXMenuItem", !visited.contains("menu:" + n.key) { item = (n, true) }
        guard let item else { continue }
        if isCloser(n) { closers.append(item) }
        else if n.inMenuBar { menuBar.append(item) }
        else if lastAdded.contains(n.key) { fresh.append(item) }
        else { normal.append(item) }
    }
    return fresh.first ?? normal.first ?? closers.first ?? menuBar.first
}

func reopenSomething(_ nodes: [Node]) -> Bool {
    let present = Dictionary(nodes.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    for target in opener.keys.sorted() where !visited.contains(target) && attempts[target, default: 0] < 3 {
        var step = opener[target]
        var hops = 0
        while let s = step, hops < 6 {
            let menu = s.hasPrefix("menu:")
            let key = menu ? String(s.dropFirst(5)) : s
            if let node = present[key] {
                attempts[target, default: 0] += 1
                perform(node, menu: menu)
                Thread.sleep(forTimeInterval: 0.8)
                lastAdded = keys().subtracting(Set(present.keys))
                return true
            }
            step = opener[key]
            hops += 1
        }
    }
    return false
}

func act(_ node: Node, menu: Bool) {
    actionCount += 1
    let id = (menu ? "menu:" : "") + node.key
    visited.insert(id)
    let before = snapshot()
    let beforeKeys = Set(before.nodes.map(\.key))
    let start = Date()
    perform(node, menu: menu)
    Thread.sleep(forTimeInterval: 0.8)
    var entry: [String: Any] = ["key": node.key, "action": menu ? "rightClickMenu" : "press", "via": opener[node.key] ?? ""]
    guard alive() else {
        entry["result"] = "crash"; log(entry); print("CRASH after \(node.key)"); relaunch(); return
    }
    guard responsive() else {
        entry["result"] = "hang"; log(entry); print("HANG after \(node.key)"); relaunch(); return
    }
    let after = snapshot()
    let afterKeys = Set(after.nodes.map(\.key))
    let added = afterKeys.subtracting(beforeKeys)
    let removed = beforeKeys.subtracting(afterKeys)
    let took = Date().timeIntervalSince(start)
    var result = "ok"
    if added.isEmpty, removed.isEmpty, after.state == before.state { result = menu ? "noMenu" : "noVisibleChange" }
    if took > 12 { result = "slow" }
    let panel = isSystemPanel(added)
    if panel { result = "openedSystemPanel" }
    entry["result"] = result
    entry["added"] = added.count
    entry["removed"] = removed.count
    entry["seconds"] = (took * 10).rounded() / 10
    log(entry)
    if panel {
        // Mark the panel's own controls as not ours, then cancel it.
        for k in added { visited.insert(k) }
        if let cancel = after.nodes.first(where: { added.contains($0.key) && $0.label == "Cancel" }) {
            AXUIElementPerformAction(cancel.el, kAXPressAction as CFString)
        } else { escape() }
        Thread.sleep(forTimeInterval: 0.8)
        lastAdded = []
        return
    }
    for key in added where opener[key] == nil && !visited.contains(key) { opener[key] = id }
    lastAdded = added
    // First time the editor is on screen, run the pointer battery there.
    if wantGestures, !gesturesDone, afterKeys.contains(where: { $0.contains("arrow.uturn.backward") || $0.contains("|Undo") && !$0.contains("AXMenuItem") }) {
        gesturesDone = true
        gestures()
    }
}

func crawl() -> String {
    var idle = 0
    while true {
        if actionCount >= maxActions { return "actionBudget" }
        if Date() >= deadline { return "timeBudget" }
        if !alive() || !responsive() { log(["event": "deadOutsideAction"]); relaunch(); continue }
        let nodes = snapshot().nodes
        if let (node, menu) = choose(nodes) { idle = 0; act(node, menu: menu); continue }
        if reopenSomething(nodes) { continue }
        idle += 1
        if idle <= 3 { dismissOnce() }
        else if idle == 4 { relaunch() }
        else { return "complete" }
    }
}

// MARK: Pointer gestures (takes the mouse for about a minute)

func gestures() {
    // The walk may have ended by closing the last window.
    if ((attr(appEl, kAXWindowsAttribute) as? [AXUIElement]) ?? []).isEmpty { relaunch() }
    guard alive(), let wins = attr(appEl, kAXWindowsAttribute) as? [AXUIElement], let win = wins.first else {
        log(["event": "gesturesSkipped", "why": "no window"]); return
    }
    NSRunningApplication(processIdentifier: pid)?.activate()
    AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    Thread.sleep(forTimeInterval: 1.5)
    var pos = CGPoint.zero, size = CGSize.zero
    if let p = attr(win, kAXPositionAttribute) { AXValueGetValue(p as! AXValue, .cgPoint, &pos) }
    if let s = attr(win, kAXSizeAttribute) { AXValueGetValue(s as! AXValue, .cgSize, &size) }
    guard size.width > 200 else { log(["event": "gesturesSkipped", "why": "window too small"]); return }
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: pos.x + size.width * x, y: pos.y + size.height * y) }
    func mouse(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton = .left, clicks: Int64 = 1) {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        e?.setIntegerValueField(.mouseEventClickState, value: clicks)
        e?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.03)
    }
    func drag(_ a: CGPoint, _ b: CGPoint) {
        mouse(.mouseMoved, a); mouse(.leftMouseDown, a)
        for i in 1...12 {
            let t = CGFloat(i) / 12
            mouse(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
        }
        mouse(.leftMouseUp, b)
    }
    let battery: [(String, () -> Void)] = [
        ("click", { mouse(.leftMouseDown, pt(0.55, 0.55)); mouse(.leftMouseUp, pt(0.55, 0.55)) }),
        ("doubleClick", {
            mouse(.leftMouseDown, pt(0.55, 0.55)); mouse(.leftMouseUp, pt(0.55, 0.55))
            mouse(.leftMouseDown, pt(0.55, 0.55), clicks: 2); mouse(.leftMouseUp, pt(0.55, 0.55), clicks: 2)
        }),
        ("dragRight", { drag(pt(0.45, 0.5), pt(0.7, 0.5)) }),
        ("dragDown", { drag(pt(0.55, 0.4), pt(0.55, 0.7)) }),
        ("dragDiagonal", { drag(pt(0.45, 0.4), pt(0.7, 0.65)) }),
        ("rightClick", { mouse(.rightMouseDown, pt(0.55, 0.55), .right); mouse(.rightMouseUp, pt(0.55, 0.55), .right) }),
        ("scrollDown", {
            mouse(.mouseMoved, pt(0.55, 0.55))
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -240, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        }),
        ("scrollUp", {
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 240, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        }),
        ("scrollSideways", {
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: -200, wheel3: 0)?.post(tap: .cghidEventTap)
        }),
    ]
    for (name, run) in battery {
        // Never click outside our own window if another app came forward.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            log(["gesture": name, "result": "skipped (app not frontmost)"]); continue
        }
        run()
        Thread.sleep(forTimeInterval: 0.8)
        let ok = alive() && responsive()
        log(["gesture": name, "result": ok ? "ok" : (alive() ? "hang" : "crash")])
        if !ok { relaunch(); return }
        gesturesDone = true
        escape()
        Thread.sleep(forTimeInterval: 0.4)
    }
}

// MARK: Run

launch()
guard alive() else { print("app did not launch"); exit(1) }
homeSig = keys()
log(["event": "home", "elements": homeSig.count])
print("home elements: \(homeSig.count)")
var stoppedBy = "gesturesOnly"
if gesturesOnly {
    // Open the first notebook card, then run the pointer battery on its page.
    if let card = snapshot().nodes.first(where: { $0.role == "AXButton" && !$0.inMenuBar && $0.key.lowercased().contains(" page") && $0.key.lowercased().contains("subject") }) {
        log(["event": "openedNotebook", "key": card.key])
        perform(card, menu: false)
        Thread.sleep(forTimeInterval: 2)
    } else {
        log(["event": "noNotebookCardFound"])
    }
    gestures()
} else {
    stoppedBy = crawl()
    if wantGestures, !gesturesDone { gestures() }
}
let never = opener.keys.filter { !visited.contains($0) }.sorted()
for key in never { log(["key": key, "result": "unreachable", "via": opener[key] ?? ""]) }
log(["event": "finished", "actions": actionCount, "relaunches": relaunches,
     "neverReached": never.count, "stoppedBy": stoppedBy, "gesturesRan": gesturesDone])
print("finished: \(actionCount) actions, \(relaunches) relaunches, \(never.count) never reached, \(stoppedBy)")
if let p = process, p.isRunning { p.terminate() }
