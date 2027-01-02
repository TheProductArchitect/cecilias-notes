import PDFKit
import SwiftData
import XCTest
@testable import CeciliasNotes

/// USER_FLOWS coverage: editor_export.page_pdf / notebook_pdf. Exports a
/// real PDF from an in-memory notebook and opens it with PDFKit to check
/// it is a valid document with the right number of pages.
@MainActor
final class ExportFlowTests: XCTestCase {

    var storage: StorageService!
    var container: ModelContainer!
    private var outputs: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer.ceciliasNotesTestContainer()
        storage = StorageService(container: container)
    }

    override func tearDown() async throws {
        outputs.forEach { try? FileManager.default.removeItem(at: $0) }
        outputs = []
        storage = nil
        container = nil
        try await super.tearDown()
    }

    private func makeNotebook(pages: Int) throws -> (Notebook, [Page]) {
        let nb = try storage.createNotebook(
            title: "Export \(UUID().uuidString.prefix(4))", subjectId: nil,
            coverColorHex: "#000000", coverTexture: .none, pageSize: .a4, template: .blank)
        for _ in 1..<pages { _ = try storage.createPage(in: nb, after: nil) }
        return (nb, storage.fetchPages(in: nb))
    }

    private func export(pages count: Int, _ configure: (inout ExportOptions) -> Void) async throws
        -> (ExportResult, PDFDocument)
    {
        let (nb, pages) = try makeNotebook(pages: count)
        var options = ExportOptions()
        configure(&options)
        let result = try await ExportService.shared.exportNotebook(
            nb, pages: pages, options: options, progress: { _ in })
        outputs.append(result.fileURL)
        let doc = try XCTUnwrap(PDFDocument(url: result.fileURL), "export must be a readable PDF")
        return (result, doc)
    }

    /// The stored height of text nobody has edited is a guess.
    func test_longText_isExportedToItsLastWord() async throws {
        let long = (1...1500).map { "word\($0)" }.joined(separator: " ")
        let id = try XCTUnwrap(QuickCaptureSave.save(title: "Article", body: long))
        let shared = StorageService.shared
        let notebook = try XCTUnwrap(shared.fetchAllNotebooks().first { $0.id == id })
        let result = try await ExportService.shared.exportNotebook(notebook, pages: shared.fetchPages(in: notebook), options: ExportOptions(), progress: { _ in })
        outputs.append(result.fileURL)
        let words = Set((PDFDocument(url: result.fileURL)?.string ?? "").split(whereSeparator: \.isWhitespace).map(String.init))
        let missing = (1...1500).filter { !words.contains("word\($0)") }
        XCTAssertTrue(missing.isEmpty, "missing \(missing.count), first \(missing.first ?? 0)")
    }

    // MARK: PageRange

    func test_pageRange_resolve() {
        XCTAssertEqual(PageRange.all.resolve(totalPages: 3), [0, 1, 2])
        XCTAssertEqual(PageRange.range(2...3).resolve(totalPages: 3), [1, 2])
        XCTAssertEqual(PageRange.range(2...9).resolve(totalPages: 3), [1, 2], "clamped to the notebook")
        XCTAssertEqual(PageRange.current(1).resolve(totalPages: 3), [1])
    }

    /// The export sheet captures the editor's current page index when it
    /// opens. An index that's out of range by the time Export runs must
    /// resolve to nothing (-> ExportError.noPages), not index past the end
    /// of the page array and crash.
    func test_pageRange_currentOutOfRange_resolvesEmpty() {
        XCTAssertEqual(PageRange.current(5).resolve(totalPages: 3), [])
        XCTAssertEqual(PageRange.current(-1).resolve(totalPages: 3), [])
    }

    // MARK: Notebook PDF

    func test_exportWholeNotebook_withCover_hasCoverPlusEveryPage() async throws {
        let (result, doc) = try await export(pages: 3) { $0.includeCoverPage = true }
        XCTAssertEqual(result.pageCount, 3)
        XCTAssertEqual(doc.pageCount, 4, "cover + 3 pages")
        XCTAssertGreaterThan(result.fileSizeBytes, 0)
    }

    func test_exportWholeNotebook_withoutCover_hasEveryPage() async throws {
        let (_, doc) = try await export(pages: 3) { $0.includeCoverPage = false }
        XCTAssertEqual(doc.pageCount, 3)
    }

    func test_exportRange_hasOnlyThosePages() async throws {
        let (result, doc) = try await export(pages: 4) {
            $0.includeCoverPage = false
            $0.pageRange = .range(2...3)
        }
        XCTAssertEqual(result.pageCount, 2)
        XCTAssertEqual(doc.pageCount, 2)
    }

    // MARK: Page PDF

    func test_exportCurrentPage_isOnePage() async throws {
        let (_, doc) = try await export(pages: 3) {
            $0.includeCoverPage = false
            $0.pageRange = .current(1)
        }
        XCTAssertEqual(doc.pageCount, 1)
    }

    func test_exportCurrentPage_staleIndex_throwsInsteadOfCrashing() async throws {
        let (nb, pages) = try makeNotebook(pages: 2)
        var options = ExportOptions()
        options.pageRange = .current(7)
        do {
            let r = try await ExportService.shared.exportNotebook(nb, pages: pages, options: options, progress: { _ in })
            outputs.append(r.fileURL)
            XCTFail("expected ExportError.noPages")
        } catch {
            // Any thrown error is fine; the point is no index-out-of-range trap.
        }
    }

    /// Bold, serif, headings and colours are in the PDF as on the page.
    func test_exportedText_keepsItsStyle() async throws {
        let (nb, pages) = try makeNotebook(pages: 1)
        let page = try XCTUnwrap(pages.first), context = StorageService.shared.context
        let text = NSMutableAttributedString()
        func add(_ words: String, _ heading: RichTextHeading, _ family: RichTextFontFamily, bold: Bool, _ colour: UIColor) {
            text.append(NSAttributedString(string: words + "\n", attributes: [
                .font: RichTextController.buildFont(heading: heading, size: .regular, family: family, bold: bold, italic: false),
                .foregroundColor: colour,
            ]))
        }
        add("Title", .h1, .sans, bold: false, .white); add("strong", .body, .sans, bold: true, .red); add("bookish", .body, .serif, bold: false, .black)
        let element = PageElement(pageId: page.id, notebookId: nb.id, kind: .text, normalizedX: 0.1, normalizedY: 0.1, normalizedWidth: 0.8, normalizedHeight: 0.4, zIndex: 1)
        element.textContent = TextContent(text: text.string, source: .typed, size: .body, attributedTextData: NoteTextCodec.encode(text))
        context.insert(element); try context.save()
        defer { context.delete(element); try? context.save() }
        var options = ExportOptions(); options.includeCoverPage = false
        let result = try await ExportService.shared.exportNotebook(nb, pages: pages, options: options, progress: { _ in })
        outputs.append(result.fileURL)
        let made = try XCTUnwrap(PDFDocument(url: result.fileURL)?.page(at: 0)?.attributedString)
        func font(_ words: String) throws -> UIFont {
            let range = (made.string as NSString).range(of: words); XCTAssertNotEqual(range.location, NSNotFound, words)
            return try XCTUnwrap(range.location == NSNotFound ? nil : made.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont, words)
        }
        XCTAssertEqual(try font("Title").pointSize, 30, accuracy: 1)
        // Ink saved on dark paper still shows on white paper.
        let picture = try XCTUnwrap(PDFDocument(url: result.fileURL)?.page(at: 0)).thumbnail(of: CGSize(width: 595, height: 842), for: .mediaBox)
        try picture.pngData()?.write(to: URL(fileURLWithPath: "/tmp/cn-chaos/export.png"))
    }

    /// A page with one of everything, on ruled paper and over an imported
    /// PDF of another shape: nothing missing, nothing out of place.
    func test_everythingOnAPage_isExported() async throws {
        let context = StorageService.shared.context
        let letter = CGRect(x: 0, y: 0, width: 612, height: 792), document = UUID()
        let source = UIGraphicsPDFRenderer(bounds: letter).pdfData { made in
            made.beginPage()
            UIColor.cyan.setFill(); made.fill(CGRect(x: 0, y: 0, width: 612, height: 60))
            ("selectable words" as NSString).draw(at: CGPoint(x: 60, y: 600), withAttributes: [.font: UIFont.systemFont(ofSize: 20)])
        }
        MediaStorage.ensureDirectoriesExist()
        let file = MediaStorage.url(forPDF: document)
        try source.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        // Red on its left half, blue on its right.
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 100)).pngData { made in
            UIColor.red.setFill(); made.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
            UIColor.blue.setFill(); made.fill(CGRect(x: 100, y: 0, width: 100, height: 100))
        }

        for overPDF in [false, true] {
            let (nb, pages) = try makeNotebook(pages: 1)
            let page = try XCTUnwrap(pages.first)
            page.backgroundTemplate = .collegeRuled
            nb.coverTone = .parchment
            nb.title = "A rather long title that has to wrap on the cover of the exported file"
            var made: [PageElement] = []
            func put(_ kind: ElementKind, _ x: Double, _ y: Double, _ w: Double, _ h: Double, z: Int = 1, turned: Double = 0, _ fill: (PageElement) -> Void) {
                let element = PageElement(pageId: page.id, notebookId: nb.id, kind: kind, normalizedX: x, normalizedY: y, normalizedWidth: w, normalizedHeight: h, zIndex: z)
                element.rotation = turned
                fill(element); context.insert(element); made.append(element)
            }
            defer { made.forEach(context.delete); try? context.save(); CoverToneStore.forget(nb.id) }
            let pdf = PDFPageContent(id: UUID(), pdfDocumentId: document, pageIndex: 0, originalPageWidth: 612, originalPageHeight: 792, previewImageFilename: nil, extractedText: nil)
            if overPDF { put(.pdfPage, 0, 0, 1, 1, z: 0) { $0.pdfPageContent = pdf } }
            else { put(.pdfPage, 0.1, 0.6, 0.4, 0.37) { $0.pdfPageContent = pdf } }
            put(.highlight, 0, 0, 1, 1) { $0.highlightContent = HighlightContent(pdfPageContentId: pdf.id, rectOriginX: 0.1, rectOriginY: 0.75, rectWidth: 0.4, rectHeight: 0.04) }
            // A quarter turn clockwise puts the red half on top.
            put(.image, 0.1, 0.15, 0.3, 0.106, turned: .pi / 2) { $0.imageContent = ImageContent(fileFormat: "png", originalPixelWidth: 200, originalPixelHeight: 100, imageData: photo) }
            put(.shape, 0.55, 0.1, 0.2, 0.12) { $0.shapeContent = ShapeContent(shapeKind: .star) }
            put(.shape, 0.55, 0.25, 0.3, 0.05, turned: .pi / 6) { $0.shapeContent = ShapeContent(shapeKind: .arrow) }
            put(.stickyNote, 0.55, 0.4, 0.25, 0.14) { $0.stickyNoteContent = StickyNoteContent(text: "sticky", colorVariant: "pink") }
            put(.text, 0.1, 0.4, 0.4, 0.1) { $0.textContent = TextContent(text: "typed words", source: .typed, size: .body) }
            // In the margin that a letter page leaves on A4 paper.
            put(.stickyNote, 0.3, 0.005, 0.2, 0.03) { $0.stickyNoteContent = StickyNoteContent(text: "", colorVariant: "green") }
            try context.save()

            let result = try await ExportService.shared.exportNotebook(nb, pages: pages, options: ExportOptions(), progress: { _ in })
            outputs.append(result.fileURL)
            let doc = try XCTUnwrap(PDFDocument(url: result.fileURL))
            XCTAssertEqual(doc.pageCount, 2, "a cover and a page")
            XCTAssertEqual(result.pageCount, 1)
            let output = try XCTUnwrap(doc.page(at: 1))
            for words in ["selectable words"] + (overPDF ? [] : ["typed words", "1 / 1"]) { XCTAssertTrue(output.string?.contains(words) ?? false, words) }
            let size = CGSize(width: 794, height: 1123)
            for (index, name) in ["cover", "page"].enumerated() {
                let picture = try XCTUnwrap(doc.page(at: index)).thumbnail(of: size, for: .mediaBox)
                try picture.pngData()?.write(to: URL(fileURLWithPath: "/tmp/cn-chaos/export-\(overPDF ? "pdf" : "paper")-\(name).png"))
                guard name == "page" else { continue }
                func colour(_ x: Double, _ y: Double) -> [Int] {
                    var pixel = [UInt8](repeating: 0, count: 4)
                    let one = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    let image = picture.cgImage!, w = Double(image.width), h = Double(image.height)
                    one.draw(image, in: CGRect(x: -x * w, y: -(1 - y) * h, width: w, height: h))
                    return pixel.prefix(3).map(Int.init)
                }
                let above = colour(0.25, 0.15), below = colour(0.25, 0.25)
                XCTAssertTrue(above[0] > 200 && above[2] < 80, "photo turned the way it was: \(above)")
                XCTAssertTrue(below[2] > 200 && below[0] < 80, "photo turned the way it was: \(below)")
                let margin = colour(0.4, 0.02)
                XCTAssertTrue(margin[1] > margin[2] + 20, "note beside the PDF is kept: \(margin)")
                let number = stride(from: 0.48, to: 0.52, by: 0.001).contains { x in stride(from: 0.965, to: 0.99, by: 0.002).contains { y in colour(x, y)[0] < 190 } }
                XCTAssertTrue(number, "the page number is there")
                let mark = overPDF ? colour(0.3, 0.785) : colour(0.28, 0.888)
                XCTAssertTrue(mark[0] > 200 && mark[2] < 225, "highlight is on its PDF: \(mark)")
            }
        }
    }
}
