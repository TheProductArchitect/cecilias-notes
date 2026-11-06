import SwiftData
import XCTest
@testable import CeciliasNotes

/// USER_FLOWS coverage: deleting page elements (images, text) and getting
/// them back from Trash, or purging them for good. The smoke tests cover
/// insert/fetch and soft-delete hiding; this covers the Trash half:
/// restore, restore-with-its-page, permanent delete (media file removed
/// from disk), and empty trash sparing live siblings.
@MainActor
final class ElementTrashFlowTests: XCTestCase {

    var storage: StorageService!
    var container: ModelContainer!
    var trash: TrashService!
    private var files: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer.ceciliasNotesTestContainer()
        storage = StorageService(container: container)
        trash = TrashService(storage: storage)
    }

    override func tearDown() async throws {
        files.forEach { try? FileManager.default.removeItem(at: $0) }
        files = []
        trash = nil
        storage = nil
        container = nil
        try await super.tearDown()
    }

    private func notebook(pages: Int) throws -> (Notebook, [Page]) {
        let nb = try storage.createNotebook(
            title: "Elements", subjectId: nil, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        for _ in 1..<pages { _ = try storage.createPage(in: nb, after: nil) }
        return (nb, storage.fetchPages(in: nb))
    }

    /// Image element with a real file on disk at its canonical URL.
    private func image(on page: Page) throws -> PageElement {
        let id = UUID()
        let el = PageElement(pageId: page.id, notebookId: page.notebookId, kind: .image,
                             normalizedX: 0.1, normalizedY: 0.1,
                             normalizedWidth: 0.5, normalizedHeight: 0.3)
        let content = ImageContent(id: id, filename: "\(id.uuidString).png", fileFormat: "png")
        el.imageContent = content
        storage.context.insert(el)
        try storage.context.save()
        try FileManager.default.createDirectory(
            at: content.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: content.fileURL)
        files.append(content.fileURL)
        return el
    }

    private func liveElements(on page: Page) -> [PageElement] {
        let pid = page.id
        return (try? storage.context.fetch(FetchDescriptor<PageElement>(
            predicate: #Predicate { $0.pageId == pid && $0.deletedAt == nil }))) ?? []
    }

    private func softDelete(_ el: PageElement) throws {
        el.deletedAt = Date()
        try storage.context.save()
    }

    private func trashItem(_ id: UUID) -> TrashItem? { trash.fetchAll().first { $0.id == id } }

    func test_deletedImage_isInTrash_andRestoreBringsItBack() throws {
        let (_, pages) = try notebook(pages: 1)
        let el = try image(on: pages[0])
        try softDelete(el)
        XCTAssertTrue(liveElements(on: pages[0]).isEmpty)
        try trash.restore(try XCTUnwrap(trashItem(el.id), "deleted element should be in Trash"))
        XCTAssertEqual(liveElements(on: pages[0]).map(\.id), [el.id])
        XCTAssertNil(trashItem(el.id))
    }

    /// Restoring an element whose page was deleted too brings the page
    /// back, at its old slot, with numbering intact.
    func test_restoreElement_onDeletedPage_restoresPageInPlace() throws {
        let (nb, pages) = try notebook(pages: 3)
        let el = try image(on: pages[1])
        try softDelete(el)
        try storage.deletePage(pages[1])
        try trash.restore(try XCTUnwrap(trashItem(el.id)))
        let after = storage.fetchPages(in: nb)
        XCTAssertEqual(after.map(\.id), pages.map(\.id), "page back in its original slot")
        XCTAssertEqual(after.map(\.pageNumber), [1, 2, 3])
        XCTAssertEqual(liveElements(on: pages[1]).map(\.id), [el.id])
    }

    func test_permanentlyDeleteImage_removesFileFromDisk() throws {
        let (_, pages) = try notebook(pages: 1)
        let el = try image(on: pages[0])
        let url = try XCTUnwrap(el.imageContent?.fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        try softDelete(el)
        try trash.permanentlyDelete(try XCTUnwrap(trashItem(el.id)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "image file must be purged")
        let eid = el.id
        let rows = try storage.context.fetch(FetchDescriptor<PageElement>(predicate: #Predicate { $0.id == eid }))
        XCTAssertTrue(rows.isEmpty, "row gone for good")
    }

    func test_emptyTrash_purgesDeletedElement_keepsLiveSibling() throws {
        let (_, pages) = try notebook(pages: 1)
        let keep = try image(on: pages[0])
        let gone = try image(on: pages[0])
        let goneURL = try XCTUnwrap(gone.imageContent?.fileURL)
        let keepURL = try XCTUnwrap(keep.imageContent?.fileURL)
        try softDelete(gone)
        try trash.emptyTrash()
        XCTAssertEqual(liveElements(on: pages[0]).map(\.id), [keep.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: goneURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepURL.path), "live image's file untouched")
    }
}
