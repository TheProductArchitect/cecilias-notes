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
