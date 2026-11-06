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
}
