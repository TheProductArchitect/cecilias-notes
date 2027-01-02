import XCTest
import SwiftData
@testable import CeciliasNotes

/// USER_FLOWS coverage for the data-loss-risk flows that had no test:
/// editor_open.add_page / delete_page / duplicate_page / reorder_pages
/// and library_trash.restore / empty. In-memory container, hermetic.
///
/// The invariant every page op must keep: live pages are numbered
/// exactly 1...n with no gaps or duplicates (every order-dependent path
/// — insert-after, move, delete-renumber, the editor's page list —
/// assumes it), and `totalPageCount` equals n.
@MainActor
final class PageAndTrashFlowTests: XCTestCase {

    var storage: StorageService!
    var container: ModelContainer!
    var trash: TrashService!

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer.ceciliasNotesTestContainer()
        storage = StorageService(container: container)
        trash = TrashService(storage: storage)
    }

    override func tearDown() async throws {
        trash = nil
        storage = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: Helpers

    private func makeNotebook(pages: Int, title: String = "Flow") throws -> Notebook {
        let nb = try storage.createNotebook(
            title: title, subjectId: nil, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        for _ in 1..<pages { _ = try storage.createPage(in: nb, after: nil) }
        return nb
    }

    private func pageIds(_ nb: Notebook) -> [UUID] { storage.fetchPages(in: nb).map(\.id) }

    private func assertContiguous(_ nb: Notebook, file: StaticString = #filePath, line: UInt = #line) {
        let nums = storage.fetchPages(in: nb).map(\.pageNumber)
        XCTAssertEqual(nums, Array(stride(from: 1, through: nums.count, by: 1)),
                       "live pages must be numbered 1...n, got \(nums)", file: file, line: line)
        XCTAssertEqual(nb.totalPageCount, nums.count,
                       "totalPageCount must equal live page count", file: file, line: line)
    }

    private func trashItem(_ id: UUID) -> TrashItem? { trash.fetchAll().first { $0.id == id } }

    // MARK: editor_open.add_page

    func test_addPage_atEnd_appends() throws {
        let nb = try makeNotebook(pages: 2)
        let before = pageIds(nb)
        let added = try storage.createPage(in: nb, after: nil)
        XCTAssertEqual(pageIds(nb), before + [added.id])
        assertContiguous(nb)
    }

    func test_addPage_inMiddle_insertsAndShifts() throws {
        let nb = try makeNotebook(pages: 3)
        let before = pageIds(nb)
        let added = try storage.createPage(in: nb, after: 1)
        XCTAssertEqual(pageIds(nb), [before[0], added.id, before[1], before[2]])
        assertContiguous(nb)
    }

    // MARK: editor_open.delete_page

    func test_deletePage_removesAndRenumbers() throws {
        let nb = try makeNotebook(pages: 3)
        let ids = pageIds(nb)
        try storage.deletePage(try XCTUnwrap(storage.fetchPage(id: ids[1])))
        XCTAssertEqual(pageIds(nb), [ids[0], ids[2]])
        assertContiguous(nb)
    }

    // MARK: editor_open.duplicate_page

    func test_duplicatePage_insertsCopyRightAfterSource() throws {
        let nb = try makeNotebook(pages: 3)
        let ids = pageIds(nb)
        let copy = try storage.duplicatePage(try XCTUnwrap(storage.fetchPage(id: ids[0])))
        XCTAssertEqual(pageIds(nb), [ids[0], copy.id, ids[1], ids[2]])
        assertContiguous(nb)
    }

    // MARK: editor_open.reorder_pages

    func test_movePage_forward_keepsOrderAndNumbers() throws {
        let nb = try makeNotebook(pages: 4)
        let ids = pageIds(nb)
        try storage.movePage(try XCTUnwrap(storage.fetchPage(id: ids[0])), to: 3)
        XCTAssertEqual(pageIds(nb), [ids[1], ids[2], ids[0], ids[3]])
        assertContiguous(nb)
    }

    func test_movePage_backward_keepsOrderAndNumbers() throws {
        let nb = try makeNotebook(pages: 4)
        let ids = pageIds(nb)
        try storage.movePage(try XCTUnwrap(storage.fetchPage(id: ids[3])), to: 1)
        XCTAssertEqual(pageIds(nb), [ids[3], ids[0], ids[1], ids[2]])
        assertContiguous(nb)
    }

    func test_movePage_outOfRange_throwsAndChangesNothing() throws {
        let nb = try makeNotebook(pages: 2)
        let ids = pageIds(nb)
        XCTAssertThrowsError(try storage.movePage(try XCTUnwrap(storage.fetchPage(id: ids[0])), to: 5))
        XCTAssertEqual(pageIds(nb), ids)
    }

    // MARK: library_trash.restore — pages

    /// Deleting page 2 of 3 renumbers page 3 down to 2 while the trashed
    /// row keeps number 2. Restoring must put it back without leaving two
    /// "page 2"s behind.
    func test_restoreDeletedPage_returnsToItsPlace_numbersStayContiguous() throws {
        let nb = try makeNotebook(pages: 3)
        let ids = pageIds(nb)
        try storage.deletePage(try XCTUnwrap(storage.fetchPage(id: ids[1])))
        try trash.restore(try XCTUnwrap(trashItem(ids[1]), "deleted page should be in Trash"))
        XCTAssertEqual(pageIds(nb), ids, "restored page goes back to its original position")
        assertContiguous(nb)
    }

    func test_restoreDeletedPage_thenAddPage_noCollision() throws {
        let nb = try makeNotebook(pages: 3)
        let ids = pageIds(nb)
        try storage.deletePage(try XCTUnwrap(storage.fetchPage(id: ids[1])))
        try trash.restore(try XCTUnwrap(trashItem(ids[1])))
        _ = try storage.createPage(in: nb, after: nil)
        assertContiguous(nb)
    }

    // MARK: library_trash.restore — notebooks

    func test_restoreDeletedNotebook_isLiveAgain_andLeavesTrash() throws {
        let nb = try makeNotebook(pages: 2, title: "Restore me")
        try storage.deleteNotebook(nb)
        XCTAssertFalse(storage.fetchAllNotebooks().contains { $0.id == nb.id })
        try trash.restore(try XCTUnwrap(trashItem(nb.id)))
        XCTAssertTrue(storage.fetchAllNotebooks().contains { $0.id == nb.id })
        XCTAssertNil(trashItem(nb.id))
        XCTAssertEqual(storage.fetchPages(in: nb).count, 2, "pages come back with the notebook")
    }

    // MARK: library_trash.empty / permanent delete

    func test_emptyTrash_removesOnlyTrashedItems() throws {
        let keep = try makeNotebook(pages: 2, title: "Keep")
        let gone = try makeNotebook(pages: 1, title: "Gone")
        let keepIds = pageIds(keep)
        try storage.deletePage(try XCTUnwrap(storage.fetchPage(id: keepIds[1])))
        try storage.deleteNotebook(gone)
        try trash.emptyTrash()
        XCTAssertEqual(trash.itemCount(), 0)
        XCTAssertTrue(storage.fetchAllNotebooks().contains { $0.id == keep.id })
        XCTAssertEqual(pageIds(keep), [keepIds[0]])
        let goneId = gone.id
        let rows = try container.mainContext.fetch(
            FetchDescriptor<Notebook>(predicate: #Predicate { $0.id == goneId }))
        XCTAssertTrue(rows.isEmpty, "emptied notebook is permanently gone")
    }

    /// A notebook that is live inside a trashed subject (restored on another
    /// device, say) survives every way of emptying Trash.
    func test_emptyingTrash_keepsLiveNotebookOfTrashedSubject() throws {
        let empties: [(Subject) throws -> Void] = [
            { _ in try self.trash.emptyTrash() },
            { _ in try self.storage.emptyTrash() },
            { try self.trash.permanentlyDelete(try XCTUnwrap(self.trashItem($0.id))) },
        ]
        for (i, empty) in empties.enumerated() {
            let subject = Subject(name: "S\(i)", colorHex: "#000000")
            let live = Notebook(title: "live \(i)", subjectId: subject.id, coverColorHex: "#000000")
            let gone = Notebook(title: "gone \(i)", subjectId: subject.id, coverColorHex: "#000000")
            let context = container.mainContext
            [live, gone].forEach { context.insert($0) }
            context.insert(subject)
            live.subject = subject; gone.subject = subject
            for thing in [subject] { thing.isDeleted = true; thing.deletedAt = Date() }
            gone.isDeleted = true; gone.deletedAt = Date()
            try context.save()
            let liveId = live.id, goneId = gone.id
            try empty(subject)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<Notebook>(predicate: #Predicate { $0.id == liveId })), 1, "way \(i)")
            if i < 2 { XCTAssertEqual(try context.fetchCount(FetchDescriptor<Notebook>(predicate: #Predicate { $0.id == goneId })), 0, "way \(i)") }
            XCTAssertNil(subject.deletedAt, "the subject is back, so the notebook can be found")
        }
    }

    func test_permanentlyDeletePage_leavesSiblingsIntact() throws {
        let nb = try makeNotebook(pages: 3)
        let ids = pageIds(nb)
        try storage.deletePage(try XCTUnwrap(storage.fetchPage(id: ids[2])))
        try trash.permanentlyDelete(try XCTUnwrap(trashItem(ids[2])))
        XCTAssertEqual(pageIds(nb), [ids[0], ids[1]])
        XCTAssertNil(storage.fetchPage(id: ids[2]))
        assertContiguous(nb)
    }
}
