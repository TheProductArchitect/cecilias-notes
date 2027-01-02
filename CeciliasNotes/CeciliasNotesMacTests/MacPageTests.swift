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
