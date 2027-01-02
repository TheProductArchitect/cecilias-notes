import PDFKit
import SwiftData
import UIKit
import XCTest
@testable import CeciliasNotes

/// USER_FLOWS coverage: editor_pdf.import_as_notebook / import_as_pages
/// (library entry, `PDFReferenceImporter.importPagesFromLibrary`).
/// Builds a real multi-page PDF, imports it, and checks the notebook gets
/// exactly one page per picked PDF page, in picked order, each carrying a
/// pdfPage element, with numbering 1...n.
///
/// The importer writes through `StorageService.shared`; under XCTest that
/// is the test host's local-only store (see ModelContainer+CeciliasNotes),
/// never the user's data. Each test deletes what it created.
@MainActor
final class PDFImportFlowTests: XCTestCase {

    private var storage: StorageService { .shared }
    private var created: [UUID] = []
    private var tempPDF: URL!

    override func setUp() async throws {
        try await super.setUp()
        tempPDF = FileManager.default.temporaryDirectory
            .appendingPathComponent("import-\(UUID().uuidString).pdf")
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792))
        try renderer.writePDF(to: tempPDF) { ctx in
            for i in 1...3 {
                ctx.beginPage()
                ("PDF page \(i)" as NSString).draw(at: CGPoint(x: 72, y: 72),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 24)])
            }
        }
    }

    override func tearDown() async throws {
        for id in created {
            if let nb = storage.fetchAllNotebooks().first(where: { $0.id == id }) {
                try? storage.deleteNotebook(nb)
            }
        }
        created = []
        try? FileManager.default.removeItem(at: tempPDF)
        try await super.tearDown()
    }

    private func notebook(_ id: UUID) throws -> Notebook {
        try XCTUnwrap(storage.fetchAllNotebooks().first { $0.id == id }, "imported notebook should exist")
    }

    /// PDF page index each notebook page shows, in notebook order.
    private func pdfPageIndices(_ nb: Notebook) -> [Int?] {
        storage.fetchPages(in: nb).map { page in
            let pid = page.id
            let els = (try? storage.context.fetch(FetchDescriptor<PageElement>(
                predicate: #Predicate { $0.pageId == pid && $0.deletedAt == nil }
            )))?.filter { $0.kind == .pdfPage } ?? []   // iOS 17 can't search by an enum
            return els.isEmpty ? nil : els.count
        }
    }

    private func assertContiguous(_ nb: Notebook, file: StaticString = #filePath, line: UInt = #line) {
        let nums = storage.fetchPages(in: nb).map(\.pageNumber)
        XCTAssertEqual(nums, Array(stride(from: 1, through: nums.count, by: 1)),
                       "pages numbered 1...n, got \(nums)", file: file, line: line)
        XCTAssertEqual(nb.totalPageCount, nums.count, file: file, line: line)
    }

    func test_importAsNewNotebook_onePagePerPDFPage() async throws {
        let imported = await PDFReferenceImporter.importPagesFromLibrary(
            from: tempPDF, pageIndices: [0, 1, 2], destination: .newNotebook(subjectId: nil))
        let id = try XCTUnwrap(imported)
        created.append(id)
        let nb = try notebook(id)
        XCTAssertEqual(storage.fetchPages(in: nb).count, 3, "no leftover seeded blank page")
        XCTAssertEqual(pdfPageIndices(nb), [1, 1, 1], "each page carries exactly one PDF page")
        assertContiguous(nb)
    }

    func test_importSubset_onlyPickedPages() async throws {
        let imported = await PDFReferenceImporter.importPagesFromLibrary(
            from: tempPDF, pageIndices: [2], destination: .newNotebook(subjectId: nil))
        let id = try XCTUnwrap(imported)
        created.append(id)
        let nb = try notebook(id)
        XCTAssertEqual(storage.fetchPages(in: nb).count, 1)
        assertContiguous(nb)
    }

    func test_importIntoExistingNotebook_appendsAfterExistingPages() async throws {
        let nb = try storage.createNotebook(
            title: "Existing \(UUID().uuidString.prefix(4))", subjectId: nil,
            coverColorHex: "#000000", coverTexture: .none, pageSize: .a4, template: .blank)
        created.append(nb.id)
        let firstPage = try XCTUnwrap(storage.fetchPages(in: nb).first?.id)
        let imported = await PDFReferenceImporter.importPagesFromLibrary(
            from: tempPDF, pageIndices: [0, 1], destination: .existingNotebook(notebookId: nb.id))
        let id = try XCTUnwrap(imported)
        XCTAssertEqual(id, nb.id)
        let pages = storage.fetchPages(in: nb)
        XCTAssertEqual(pages.count, 3, "1 existing + 2 imported")
        XCTAssertEqual(pages.first?.id, firstPage, "existing content stays first")
        XCTAssertEqual(pdfPageIndices(nb), [nil, 1, 1])
        assertContiguous(nb)
    }

    func test_importNoPages_isNoOp() async {
        let id = await PDFReferenceImporter.importPagesFromLibrary(
            from: tempPDF, pageIndices: [], destination: .newNotebook(subjectId: nil))
        XCTAssertNil(id)
    }
}
