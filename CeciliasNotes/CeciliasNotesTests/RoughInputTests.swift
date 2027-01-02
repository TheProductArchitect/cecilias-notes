import PDFKit
import SwiftData
import XCTest
@testable import CeciliasNotes

/// Files and text from outside that the app used to trip over.
@MainActor
final class RoughInputTests: XCTestCase {

    func test_clockTime_takesAnyNumber() {
        XCTAssertEqual(clockTime(187), "3:07")
        XCTAssertEqual(clockTime(-5), "0:00")
        XCTAssertEqual(clockTime(.nan), "0:00")
        XCTAssertEqual(clockTime(.infinity), "0:00")
        XCTAssertFalse(clockTime(1e300).isEmpty)
    }

    func test_longSharedText_isSplitWithoutLosingAnything() {
        let body = (0..<200).map { "Paragraph \($0). " + String(repeating: "word ", count: 40) }.joined(separator: "\n\n")
        let pages = QuickCaptureSave.pages(of: body)
        XCTAssertGreaterThan(pages.count, 10)
        XCTAssertEqual(pages.joined(separator: " ").split(whereSeparator: \.isWhitespace),
                       body.split(whereSeparator: \.isWhitespace))
        XCTAssertEqual(QuickCaptureSave.pages(of: "short"), ["short"])
        XCTAssertEqual(QuickCaptureSave.pages(of: ""), [])
        let solid = String(repeating: "x", count: 10_000)   // nowhere to break
        XCTAssertEqual(QuickCaptureSave.pages(of: solid).joined(), solid)
    }

    /// A sideways scan is stored upright, its text still selectable.
    func test_sidewaysPDF_isStoredUpright() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("sideways-\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: source) }
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 600, height: 800)).pdfData { context in
            context.beginPage()
            ("Find me \(UUID())" as NSString).draw(at: CGPoint(x: 50, y: 700), withAttributes: [.font: UIFont.systemFont(ofSize: 20)])
        }
        let document = try XCTUnwrap(PDFDocument(data: data))
        document.page(at: 0)?.rotation = 90
        XCTAssertTrue(document.write(to: source))

        let storedFile = await MediaStorage.storePDF(from: source)
        let stored = try XCTUnwrap(storedFile)
        defer { try? FileManager.default.removeItem(at: MediaStorage.url(forPDF: stored.id)) }
        let page = try XCTUnwrap(stored.document.page(at: 0))
        XCTAssertEqual(page.rotation, 0)
        XCTAssertEqual(page.bounds(for: .mediaBox).size, CGSize(width: 800, height: 600))
        XCTAssertTrue(page.string?.contains("Find me") == true)
        let picture = try XCTUnwrap(PDFPageImage.render(page))
        XCTAssertEqual(picture.size.width / picture.size.height, 800.0 / 600, accuracy: 0.01)
    }

    /// Three pages, the second sideways, with a link on each and contents.
    private func linkedPDF() -> Data {
        let link = { (goal: String) in "<</Type/Annot/Subtype/Link/Rect[40 700 240 750]/Border[0 0 0]\(goal)>>" }
        let page = { (n: Int, extra: String, note: Int) in "<</Type/Page/Parent 2 0 R/MediaBox[0 0 600 800]\(extra)/Resources<</Font<</F 12 0 R>>>>/Contents \(n + 5) 0 R/Annots[\(note) 0 R]>>" }
        let words = { (n: Int) -> String in let s = "BT /F 20 Tf 50 60 Td (Page \(n)) Tj ET"; return "<</Length \(s.utf8.count)>>stream\n\(s)\nendstream" }
        let objects = [
            "<</Type/Catalog/Pages 2 0 R/Outlines 13 0 R>>", "<</Type/Pages/Kids[3 0 R 4 0 R 5 0 R]/Count 3>>",
            page(1, "", 9), page(2, "/Rotate 90", 10), page(3, "", 11), words(1), words(2), words(3),
            link("/Dest[4 0 R/XYZ 0 800 0]"), link("/A<</S/URI/URI(https://example.com/a)>>"), link("/A<</S/URI/URI(https://example.com/a)>>"),
            "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>", "<</Type/Outlines/First 14 0 R/Last 15 0 R/Count 2>>",
            "<</Title(Two)/Parent 13 0 R/Next 15 0 R/Dest[4 0 R/XYZ 0 800 0]>>", "<</Title(Three)/Parent 13 0 R/Prev 14 0 R/Dest[5 0 R/XYZ 0 800 0]>>",
        ]
        var pdf = "%PDF-1.4\n", places: [Int] = []
        for (index, object) in objects.enumerated() { places.append(pdf.utf8.count); pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n" }
        let table = pdf.utf8.count
        pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n" + places.map { String(repeating: "0", count: 10 - String($0).count) + "\($0) 00000 n \n" }.joined()
        return Data((pdf + "trailer<</Size \(objects.count + 1)/Root 1 0 R>>\nstartxref\n\(table)\n%%EOF").utf8)
    }

    /// One sideways page must not cost the whole document its links and contents.
    func test_sidewaysPage_keepsLinksAndContents() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("links-\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: source) }
        try linkedPDF().write(to: source)
        let web = URL(string: "https://example.com/a")

        let file = await MediaStorage.storePDF(from: source)
        let stored = try XCTUnwrap(file)
        defer { try? FileManager.default.removeItem(at: MediaStorage.url(forPDF: stored.id)) }
        let result = try XCTUnwrap(PDFDocument(url: MediaStorage.url(forPDF: stored.id)))
        XCTAssertEqual(result.pageCount, 3)
        let sizes = (0..<3).compactMap { result.page(at: $0)?.bounds(for: .mediaBox).size }
        XCTAssertEqual(sizes, [CGSize(width: 600, height: 800), CGSize(width: 800, height: 600), CGSize(width: 600, height: 800)])
        for index in 0..<3 { XCTAssertTrue(result.page(at: index)?.string?.contains("Page \(index + 1)") == true) }
        func links(_ index: Int) -> [PDFAnnotation] { result.page(at: index)?.annotations.filter { $0.type == "Link" } ?? [] }
        let jump = try XCTUnwrap(links(0).first)
        let goal = try XCTUnwrap(jump.destination ?? (jump.action as? PDFActionGoTo)?.destination)
        XCTAssertEqual(goal.page.map(result.index(for:)), 1, "the link still goes to page 2")
        for index in [1, 2] {
            let link = try XCTUnwrap(links(index).first, "page \(index + 1)")
            XCTAssertEqual(link.url ?? (link.action as? PDFActionURL)?.url, web)
        }
        // Top left of the page before turning it clockwise is top right after.
        XCTAssertEqual(try XCTUnwrap(links(1).first).bounds, CGRect(x: 700, y: 360, width: 50, height: 200))
        XCTAssertEqual(result.outlineRoot?.child(at: 0)?.label, "Two")
        XCTAssertEqual(result.outlineRoot?.child(at: 0)?.destination?.page.map(result.index(for:)), 1)
    }

    func test_posterPDF_staysSmallInMemory() throws {
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 14_400, height: 14_400)).pdfData { $0.beginPage() }
        let page = try XCTUnwrap(PDFDocument(data: data)?.page(at: 0))
        let picture = try XCTUnwrap(PDFPageImage.render(page))
        XCTAssertLessThanOrEqual(picture.size.width * picture.scale, 4096)
    }

    /// Photos are stored at the size meant, not times the screen's scale.
    func test_largePhoto_isStoredAtTheLimit() async throws {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 6000, height: 3000), format: format).image { $0.fill(CGRect(x: 0, y: 0, width: 10, height: 10)) }
        let folder = FileManager.default.temporaryDirectory
        let result = try await ImageProcessingService.shared.processImage(.uiImage(photo), mediaDir: folder)
        defer { try? FileManager.default.removeItem(at: result.fileURL); try? FileManager.default.removeItem(at: result.thumbnailURL) }
        XCTAssertEqual(UIImage(data: result.fullData)?.cgImage?.width, 4096)
    }

    func test_archiveWithAbsurdNumbers_importsSafely() async throws {
        let json = """
        {"format":"ceciliabook","formatVersion":1,"exportedAt":"","notebook":{"title":"Absurd","coverColorHex":"","coverTexture":"","pageSize":"","defaultTemplate":""},
        "pages":[{"index":0,"pageSize":"","backgroundTemplate":"","elements":[
        {"kind":"audio","x":1e300,"y":-1e300,"w":-1,"h":1e300,"rotation":1e300,"zIndex":9223372036854775807,"opacity":-4,"isLocked":false,
        "audio":{"contentId":"m","durationSeconds":1e300,"transcript":""}}]}]}
        """
        let imported = await NotebookArchiveIO.importArchive(data: Data(json.utf8))
        let notebook = try XCTUnwrap(imported)
        defer { try? StorageService.shared.deleteNotebook(notebook) }
        let id = notebook.id
        let element = try XCTUnwrap(StorageService.shared.context.fetch(
            FetchDescriptor<PageElement>(predicate: #Predicate { $0.notebookId == id })).first)
        XCTAssertEqual(element.normalizedX, 2); XCTAssertEqual(element.normalizedWidth, 0)
        XCTAssertEqual(element.rotation, 0); XCTAssertLessThan(element.zIndex, 2_000_000)
        XCTAssertLessThan(element.audioContent?.durationSeconds ?? .infinity, 1_000_001)
    }
}
