import PDFKit
import PencilKit
import SwiftData
import SwiftUI
import XCTest
@testable import CeciliasNotesMac

/// A page laid out on iPad, with one of everything, opened on the Mac.
@MainActor
final class MacPageTests: XCTestCase {
    private let storage = StorageService.shared
    private let pictures = URL(fileURLWithPath: "/tmp/cn-chaos/mac")

    private func makePage(_ template: PageTemplate = .blank) throws -> (Notebook, Page) {
        let notebook = try storage.createNotebook(title: "From iPad", subjectId: nil, coverColorHex: "#000000", coverTexture: .linen, pageSize: .a4, template: template)
        return (notebook, try XCTUnwrap(storage.fetchPages(in: notebook).first))
    }

    private func add(_ kind: ElementKind, _ rect: CGRect, to page: Page, in notebook: Notebook, z: Int = 1, _ fill: (PageElement) -> Void) -> PageElement {
        let element = PageElement(pageId: page.id, notebookId: notebook.id, kind: kind, normalizedX: rect.minX, normalizedY: rect.minY, normalizedWidth: rect.width, normalizedHeight: rect.height, zIndex: z)
        fill(element); storage.context.insert(element); return element
    }

    private func oneOfEverything() throws -> (Notebook, Page) {
        let (notebook, page) = try makePage(.cornell)
        func put(_ kind: ElementKind, _ rect: CGRect, _ fill: (PageElement) -> Void) { _ = add(kind, rect, to: page, in: notebook, fill) }
        put(.text, CGRect(x: 0.06, y: 0.05, width: 0.88, height: 0.06)) { $0.textContent = TextContent(text: "Words from iPad", source: .typed, size: .body) }
        put(.stickyNote, CGRect(x: 0.06, y: 0.15, width: 0.3, height: 0.12)) { $0.stickyNoteContent = StickyNoteContent(text: "blue note", colorVariant: "blue") }
        let image = NSImage(size: CGSize(width: 200, height: 100), flipped: false) { NSColor.systemOrange.setFill(); $0.fill(); return true }
        put(.image, CGRect(x: 0.55, y: 0.15, width: 0.35, height: 0.12)) {
            $0.imageContent = ImageContent(id: UUID(), filename: "a.png", fileFormat: "png", originalPixelWidth: 200, originalPixelHeight: 100,
                imageData: image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) })
        }
        for (i, kind) in [ShapeKind.rectangle, .roundedRectangle, .ellipse, .triangle, .arrow, .line, .star, .heart, .callout].enumerated() {
            put(.shape, CGRect(x: 0.06 + 0.1 * Double(i), y: 0.32, width: 0.08, height: 0.0565)) { $0.shapeContent = ShapeContent(shapeKind: kind, strokeColorHex: "", strokeWidth: 2, strokeStyle: .solid) }
        }
        let points = stride(from: 0.0, through: 1, by: 0.05).map { PKStrokePoint(location: CGPoint(x: 60 + 400 * $0, y: 420), timeOffset: $0, size: CGSize(width: 4, height: 4), opacity: 1, force: 1, azimuth: 0, altitude: 1) }
        let ink = PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: .systemRed), path: PKStrokePath(controlPoints: points, creationDate: Date()))])
        put(.stroke, CGRect(x: 0, y: 0, width: 1, height: 1)) { $0.strokeContent = StrokeContent(strokeData: ink.dataRepresentation()) }
        try storage.context.save()
        return (notebook, page)
    }

    private func positions(_ page: Page) throws -> [UUID: CGRect] {
        let id = page.id
        let all = try storage.context.fetch(FetchDescriptor<PageElement>(predicate: #Predicate { $0.pageId == id && $0.deletedAt == nil }))
        return Dictionary(uniqueKeysWithValues: all.map { ($0.id, CGRect(x: $0.normalizedX, y: $0.normalizedY, width: $0.normalizedWidth, height: $0.normalizedHeight)) })
    }

    private func open(_ notebook: Notebook, _ name: String) async throws {
        let view = MacDocModeView(
            notebook: notebook, pages: storage.fetchPages(in: notebook), selectedPageID: .constant(nil), editingBlockID: .constant(nil), selectedElementID: .constant(nil),
            editorScrollOffset: .constant(0), pendingHandoffScrollOffset: .constant(nil), editorZoom: 1
        )
        .environmentObject(storage).environmentObject(MacRichTextController()).environment(\.theme, .default).modelContainer(storage.container)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 1500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: view); host.frame = NSRect(x: 0, y: 0, width: 900, height: 1500)
        window.contentView = host
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(80)) }
        let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: picture)
        try? FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        try? picture.representation(using: .png, properties: [:])?.write(to: pictures.appendingPathComponent("\(name).png"))
        window.contentView = nil
    }

    func test_openingAPage_movesNothing() async throws {
        let (notebook, page) = try oneOfEverything()
        let before = try positions(page)
        try await open(notebook, "screen")
        XCTAssertEqual(try positions(page), before)
        XCTAssertEqual(storage.fetchPages(in: notebook).count, 1)
    }

    func test_growingText_pushesOnlyTheTextUnderIt() throws {
        let (notebook, page) = try makePage()
        func text(_ y: Double, _ height: Double) -> PageElement { add(.text, CGRect(x: 0.06, y: y, width: 0.88, height: height), to: page, in: notebook) { $0.textContent = TextContent(text: "a", source: .typed, size: .body) } }
        let first = text(0.1, 0.3), second = text(0.2, 0.05), far = text(0.7, 0.05)
        let photo = add(.image, CGRect(x: 0.1, y: 0.15, width: 0.3, height: 0.2), to: page, in: notebook) { _ in }
        try storage.context.save()
        MacPageElementReflow.makeRoom(onPage: page.id)
        XCTAssertEqual(first.normalizedY, 0.1); XCTAssertEqual(second.normalizedY, 0.42, accuracy: 0.001)
        XCTAssertEqual(far.normalizedY, 0.7); XCTAssertEqual(photo.normalizedY, 0.15)
    }

    private func texts(_ notebook: Notebook) throws -> [[PageElement]] {
        let id = notebook.id
        let all = try storage.context.fetch(FetchDescriptor<PageElement>(predicate: #Predicate { $0.notebookId == id && $0.deletedAt == nil }))
        return storage.fetchPages(in: notebook).sorted { $0.pageNumber < $1.pageNumber }.map { page in
            all.filter { $0.pageId == page.id && $0.kind == .text }.sorted { $0.normalizedY < $1.normalizedY }
        }
    }

    private func assertFits(_ pages: [[PageElement]], file: StaticString = #filePath, line: UInt = #line) {
        for element in pages.joined() {
            XCTAssertNil(MacTextElementSplitter.mayOverflow(MacRichTextCodec.decode(from: element.textContent!), element: element, page: storage.fetchPage(id: element.pageId)!) ? "runs off the page" : nil, file: file, line: line)
        }
    }

    /// Ten pages of text pasted into one block.
    func test_longText_goesOverAsManyPagesAsItTakes() throws {
        let (notebook, page) = try makePage()
        let second = try storage.createPage(in: notebook, after: 1)
        _ = add(.stroke, CGRect(x: 0, y: 0, width: 1, height: 1), to: second, in: notebook) { $0.strokeContent = StrokeContent(strokeData: Data()) }
        let long = (1...6000).map { "word\($0)" }.joined(separator: " ")
        let block = add(.text, CGRect(x: 0.06, y: 0.05, width: 0.88, height: 0.5), to: page, in: notebook) { $0.textContent = TextContent(text: long, source: .typed, size: .body) }
        try storage.context.save()
        let split = try XCTUnwrap(MacTextElementSplitter.splitIfNeeded(element: block, content: XCTUnwrap(block.textContent), pageSize: page.pageSize.pointSize, originY: MacPageElementReflow.top(of: block)))
        let pages = try texts(notebook)
        XCTAssertGreaterThan(pages.count, 5)
        XCTAssertEqual(pages.joined().flatMap { $0.textContent!.text.split(separator: " ") }, long.split(separator: " "))
        XCTAssertLessThan(try XCTUnwrap(pages[1].first).normalizedY, 0.1, "the top of a page with only handwriting")
        assertFits(pages)
        let last = try XCTUnwrap(pages.last?.last)
        XCTAssertEqual(last.id, split.continuationElementId)
        XCTAssertEqual((long as NSString).substring(from: split.overflowStartUTF16), last.textContent?.text)
    }

    /// Blocks pushed past the end of the page go on to the next one.
    func test_growingText_pushesBlocksOntoTheNextPage() throws {
        let (notebook, page) = try makePage()
        let ten = (1...150).map { "line\($0)" }.joined(separator: " ")
        func text(_ y: Double, _ height: Double, _ words: String) -> PageElement { add(.text, CGRect(x: 0.06, y: y, width: 0.88, height: height), to: page, in: notebook) { $0.textContent = TextContent(text: words, source: .typed, size: .body) } }
        let first = text(0.05, 0.85, "a"), second = text(0.3, 0.2, ten), third = text(0.5, 0.05, "end")
        try storage.context.save()
        MacPageElementReflow.makeRoom(onPage: page.id)
        let pages = try texts(notebook)
        XCTAssertEqual(pages.map { $0.map(\.id) }, [[first.id], [second.id, third.id]])
        assertFits(pages)
    }

    /// Typing at the end of a full page goes on, in order, on the next one.
    func test_typingPastTheEndOfAPage_keepsTheWordsInOrder() async throws {
        let (notebook, page) = try makePage()
        let start = (1...160).map { "word\($0)" }.joined(separator: " ")
        let block = add(.text, CGRect(x: 0.06, y: 0.86, width: 0.88, height: 0.05), to: page, in: notebook) { $0.textContent = TextContent(text: "one", source: .typed, size: .body) }
        try storage.context.save()
        func editor(_ element: PageElement, _ page: Page) -> (NSTextView, MacDocGrowingRichTextEditor.Coordinator) {
            let coordinator = MacDocGrowingRichTextEditor.Coordinator(element: element, notebook: notebook, page: page, modelContext: storage.context, pageDisplayHeight: 842, richTextController: MacRichTextController(), onWritingBegan: {}, onEndEdit: {})
            let box = MacDocTextContainer(frame: NSRect(x: 0, y: 0, width: 500, height: 60)), text = box.textView
            text.delegate = coordinator
            coordinator.attach(textView: text, in: box)
            return (text, coordinator)
        }
        var (view, coordinator) = editor(block, page)
        view.setSelectedRange(NSRange(location: 3, length: 0))
        var current = block.id
        let focus = NotificationCenter.default.addObserver(forName: .macFocusTextBlock, object: nil, queue: nil) { note in
            let id = note.userInfo?[MacTranscriptionKeys.elementId] as? UUID
            MainActor.assumeIsolated { current = id ?? current }
        }
        defer { NotificationCenter.default.removeObserver(focus) }
        for character in " " + start {
            view.insertText(String(character), replacementRange: view.selectedRange())
            if coordinator.element.id != current {
                coordinator.flushSave()
                let element = try XCTUnwrap(texts(notebook).joined().first { $0.id == current })
                (view, coordinator) = editor(element, try XCTUnwrap(storage.fetchPage(id: element.pageId)))
            }
        }
        coordinator.flushSave()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNotEqual(current, block.id, "it went on to the next page")
        XCTAssertEqual(try texts(notebook).joined().flatMap { $0.textContent!.text.split(whereSeparator: \.isWhitespace) }.joined(separator: " "), "one " + start)
    }

    /// A highlight stays on its words when the PDF fills half the page.
    func test_exportedHighlight_isOnItsPDF() throws {
        let (notebook, page) = try makePage()
        let pdf = add(.pdfPage, CGRect(x: 0, y: 0, width: 1, height: 0.5), to: page, in: notebook) { $0.pdfPageContent = PDFPageContent(pdfDocumentId: UUID(), pageIndex: 0, originalPageWidth: 600, originalPageHeight: 400) }
        let mark = add(.highlight, CGRect(x: 0, y: 0, width: 1, height: 1), to: page, in: notebook) { $0.highlightContent = HighlightContent(pdfPageContentId: pdf.pdfPageContent!.id, rectOriginX: 0.25, rectOriginY: 0.8, rectWidth: 0.5, rectHeight: 0.1, style: .highlight, colorVariant: "yellow") }
        let size = page.pageSize.pointSize
        let renderer = ImageRenderer(content: MacDocExportPageView(page: page, elements: [pdf, mark], ink: nil, pdfPages: [:]))
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        func marked(_ y: Double) throws -> Bool {
            let colour = try XCTUnwrap(bitmap.colorAt(x: Int(size.width * 0.5), y: Int(size.height * y))?.usingColorSpace(.sRGB))
            return max(colour.redComponent, colour.greenComponent, colour.blueComponent) - min(colour.redComponent, colour.greenComponent, colour.blueComponent) > 0.15
        }
        XCTAssertTrue(try marked(0.425)); XCTAssertFalse(try marked(0.85)); XCTAssertFalse(try marked(0.47))
    }

    private func order(_ page: Page) -> [UUID] { MacBlockMove.blocks(on: page.id).map(\.id) }

    func test_movingARecording_ordersUndoesAndChangesPage() throws {
        let (notebook, page) = try makePage()
        let second = try storage.createPage(in: notebook, after: 1)
        func text(_ y: Double, _ h: Double, _ p: Page) -> PageElement { add(.text, CGRect(x: 0.06, y: y, width: 0.88, height: h), to: p, in: notebook) { $0.textContent = TextContent(text: "a", source: .typed, size: .body) } }
        let a = text(0.05, 0.2, page), b = text(0.26, 0.2, page), c = text(0.47, 0.4, page), other = text(0.05, 0.1, second)
        let clip = add(.audio, CGRect(x: 0.1, y: 0.9, width: 0.8, height: 0.06), to: page, in: notebook) { _ in }
        try storage.context.save()
        let undo = UndoManager(); undo.groupsByEvent = false
        func step(_ by: Int) { undo.beginUndoGrouping(); MacBlockMove.step(clip, by: by, pages: storage.fetchPages(in: notebook), undo: undo); undo.endUndoGrouping() }
        let start = try positions(page)
        step(-1); XCTAssertEqual(order(page), [a.id, b.id, clip.id, c.id])
        XCTAssertGreaterThanOrEqual(c.normalizedY, clip.normalizedY + clip.normalizedHeight - 0.001, "the text under it makes room")
        step(-1); step(-1); XCTAssertEqual(order(page), [clip.id, a.id, b.id, c.id])
        step(-1); XCTAssertEqual(order(page).first, clip.id, "already at the very top")
        while undo.canUndo { undo.undo() }
        XCTAssertEqual(try positions(page), start, "undo puts everything back")
        while undo.canRedo { undo.redo() }
        XCTAssertEqual(order(page), [clip.id, a.id, b.id, c.id], "redo does it all again")
        while undo.canUndo { undo.undo() }
        XCTAssertEqual(try positions(page), start, "and undo again")
        undo.redo(); XCTAssertEqual(order(page), [a.id, b.id, clip.id, c.id])
        step(1); step(1)
        XCTAssertEqual(order(second), [clip.id, other.id], "past the end goes to the next page"); XCTAssertEqual(order(page), [a.id, b.id, c.id])
        step(-1); XCTAssertEqual(order(page), [a.id, b.id, c.id, clip.id])
    }

    /// The real gesture, with mouse events sent to a window.
    func test_draggingARecording_movesIt() async throws {
        let (notebook, page) = try oneOfEverything()
        let clip = add(.audio, CGRect(x: 0.1, y: 0.6, width: 0.8, height: 0.06), to: page, in: notebook) { $0.audioContent = AudioContent(filename: "none.m4a", durationSeconds: 9) }
        try storage.context.save()
        XCTAssertEqual(order(page).last, clip.id)
        let places = MacBlockPlaces()
        let view = MacDocModeView(
            notebook: notebook, pages: storage.fetchPages(in: notebook), selectedPageID: .constant(page.id), editingBlockID: .constant(nil), selectedElementID: .constant(nil),
            editorScrollOffset: .constant(0), pendingHandoffScrollOffset: .constant(nil), editorZoom: 1, places: places
        )
        .environmentObject(storage).environmentObject(MacRichTextController()).environment(\.theme, .default).modelContainer(storage.container)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 2200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view); host.frame = NSRect(x: 0, y: 0, width: 900, height: 2200); window.contentView = host
        window.alphaValue = 0; window.orderBack(nil); defer { window.orderOut(nil) }
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(80)) }
        let frame = try XCTUnwrap(places.blocks[clip.id]), paper = try XCTUnwrap(places.pages[page.id])
        // The column starts 48 under the top; the track is at the right of the row.
        for (name, x) in [("time label", 60.0), ("progress bar", 300.0)] {
            let from = try XCTUnwrap(places.blocks[clip.id]).midY
            func send(_ type: NSEvent.EventType, _ y: CGFloat) async throws {
                let point = NSPoint(x: (900 - paper.width) / 2 + frame.minX - paper.minX + x, y: 2200 - 48 - y)
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                try await Task.sleep(for: .milliseconds(30))
            }
            let up = name == "time label", end = up ? paper.minY + 20 : paper.maxY - 30
            try await send(.leftMouseDown, from)
            for i in 1...12 { try await send(.leftMouseDragged, from + (end - from) * CGFloat(i) / 12) }
            try await send(.leftMouseUp, end)
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(60)) }
            XCTAssertEqual(up ? order(page).first : order(page).last, clip.id, "dragged by its \(name)")
        }
        window.contentView = nil
    }

    /// Exported, everything is where it was placed.
    func test_export_drawsEverythingInPlace() async throws {
        let (notebook, page) = try oneOfEverything()
        let rendered = await MacExportService.renderPage(page, notebook: notebook, storage: storage, scale: 2)
        let image = try XCTUnwrap(rendered)
        XCTAssertEqual(image.size.width, page.pageSize.pointSize.width, accuracy: 1)
        let bits = try XCTUnwrap(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
        try? FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        try? bits.representation(using: .png, properties: [:])?.write(to: pictures.appendingPathComponent("export.png"))
        func colour(_ x: Double, _ y: Double) -> NSColor { bits.colorAt(x: Int(x * Double(bits.pixelsWide)), y: Int(y * Double(bits.pixelsHigh)))!.usingColorSpace(.deviceRGB)! }
        let red = colour(260 / page.pageSize.pointSize.width, 420 / page.pageSize.pointSize.height); XCTAssertGreaterThan(red.redComponent - red.blueComponent, 0.3, "handwriting is where it was written"); XCTAssertGreaterThan(colour(0.05, 420 / page.pageSize.pointSize.height).blueComponent, 0.8, "and no wider")
        let orange = colour(0.72, 0.2); XCTAssertGreaterThan(orange.redComponent - orange.blueComponent, 0.3, "the picture")
        let note = colour(0.3, 0.25); XCTAssertGreaterThan(note.blueComponent - note.redComponent, 0.1, "the blue note")
        let dark = (0..<400).contains { i in (0..<20).contains { j in colour(0.055 + Double(i) * 0.0005, 0.05 + Double(j) * 0.001).brightnessComponent < 0.4 } }
        XCTAssertTrue(dark, "the words")
    }

    func test_everyPaper_looksDifferent() throws {
        var seen: [Data: PageTemplate] = [:]
        for template in PageTemplate.allCases {
            let renderer = ImageRenderer(content: MacTemplateBackground(template: template, theme: .default).frame(width: 794, height: 1123))
            let picture = try XCTUnwrap(renderer.nsImage?.tiffRepresentation)
            if let same = seen[picture] { XCTFail("\(template) looks like \(same)") }
            seen[picture] = template
        }
    }
}
