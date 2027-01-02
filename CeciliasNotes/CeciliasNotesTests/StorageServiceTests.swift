import PencilKit
import XCTest
import SwiftData
@testable import CeciliasNotes

/// Storage CRUD + soft-delete + reaper, all against an in-memory
/// SwiftData container. Never touches the on-disk store, so tests are
/// hermetic and parallel-safe.
@MainActor
final class StorageServiceTests: XCTestCase {

    var storage: StorageService!
    var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer.ceciliasNotesTestContainer()
        storage = StorageService(container: container)
    }

    override func tearDown() async throws {
        storage = nil
        container = nil
        try await super.tearDown()
    }

    /// Fetch every soft-deleted notebook (non-soft-deleted ones excluded
    /// by the production fetch). Used to verify the reaper's behaviour.
    private func fetchTrashedNotebooks() -> [Notebook] {
        let descriptor = FetchDescriptor<Notebook>(
            predicate: #Predicate { $0.isDeleted == true }
        )
        return (try? container.mainContext.fetch(descriptor)) ?? []
    }

    /// Paper chosen for a new notebook shows on its first page, which has
    /// an empty ink row from the moment it is opened.
    func test_untouchedPage_takesTheChosenPaper() throws {
        let nb = try storage.createNotebook(title: "Paper", subjectId: nil, coverColorHex: "", coverTexture: .none, pageSize: .a4, template: .blank)
        let page = try XCTUnwrap(storage.fetchPages(in: nb).first), context = container.mainContext
        let ink = try XCTUnwrap(StrokeCommit.ensureStrokeElement(forPageId: page.id, notebookId: nb.id, context: context))
        XCTAssertEqual(storage.retemplateEmptyPages(in: nb, to: .music), 1)
        ink.content.strokeData = PKDrawing().dataRepresentation()
        XCTAssertEqual(storage.retemplateEmptyPages(in: nb, to: .cornell), 1, "drawn on, then undone")
        let line = PKStrokePath(controlPoints: [0, 50].map { PKStrokePoint(location: CGPoint(x: $0, y: 10), timeOffset: 0, size: CGSize(width: 3, height: 3), opacity: 1, force: 1, azimuth: 0, altitude: 0) }, creationDate: Date())
        ink.content.strokeData = PKDrawing(strokes: [PKStroke(ink: PKInk(.pen), path: line)]).dataRepresentation()
        XCTAssertEqual(storage.retemplateEmptyPages(in: nb, to: .blank), 0, "a page with notes keeps its paper")
        XCTAssertEqual(page.backgroundTemplate, .cornell)
    }

    // MARK: Notebook CRUD

    func test_createNotebook_thenFetchById_matches() throws {
        let nb = try storage.createNotebook(
            title: "Test",
            subjectId: nil,
            coverColorHex: "#007AFF",
            coverTexture: .none,
            pageSize: .a4,
            template: .blank
        )
        let fetched = storage.fetchAllNotebooks().first { $0.id == nb.id }
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched?.title, "Test")
        XCTAssertEqual(fetched?.coverColorHex, nb.coverTone.hex, "the cover that shows is the one that syncs")
        // First page is auto-created on notebook creation.
        XCTAssertEqual(fetched?.totalPageCount, 1)
    }

    func test_softDeleteNotebook_disappearsFromActiveFetch_butStaysInTrash() throws {
        let nb = try storage.createNotebook(
            title: "ToDelete",
            subjectId: nil,
            coverColorHex: "#000000",
            coverTexture: .none,
            pageSize: .a4,
            template: .blank
        )
        let id = nb.id
        try storage.deleteNotebook(nb)

        // Active fetch (production predicate excludes soft-deleted rows).
        let visible = storage.fetchAllNotebooks().contains { $0.id == id }
        XCTAssertFalse(visible, "Soft-deleted notebook should not appear in fetchAllNotebooks")

        // Trash fetch picks it up.
        let trashed = fetchTrashedNotebooks().contains { $0.id == id }
        XCTAssertTrue(trashed, "Soft-deleted notebook should still exist in storage as trash")
    }

    // MARK: Reaper

    func test_purgeExpiredDeletedRecords_removesRowsOlderThan30Days() throws {
        // Create two soft-deleted notebooks: one 31 days old, one fresh.
        let stale = try storage.createNotebook(
            title: "Stale",
            subjectId: nil,
            coverColorHex: "#111111",
            coverTexture: .none,
            pageSize: .a4,
            template: .blank
        )
        let recent = try storage.createNotebook(
            title: "Recent",
            subjectId: nil,
            coverColorHex: "#222222",
            coverTexture: .none,
            pageSize: .a4,
            template: .blank
        )
        try storage.deleteNotebook(stale)
        try storage.deleteNotebook(recent)
        // Backdate stale's deletedAt to 31 days ago.
        stale.deletedAt = Calendar.current.date(byAdding: .day, value: -31, to: Date())

        try storage.purgeExpiredDeletedRecords()

        // Direct fetch over the in-memory container — bypasses the
        // production isDeleted-false predicate so we can see what the
        // reaper left behind.
        let trash = fetchTrashedNotebooks()
        XCTAssertFalse(
            trash.contains(where: { $0.title == "Stale" }),
            "Stale (>30d) soft-deleted notebook should have been purged"
        )
        XCTAssertTrue(
            trash.contains(where: { $0.title == "Recent" }),
            "Recent soft-deleted notebook should remain"
        )
    }

    // MARK: Folders

    func test_moveNotebookIntoFolder_updatesFolderId() throws {
        let subject = try storage.createSubject(name: "Maths", colorHex: "#FF3B30")
        let nb = try storage.createNotebook(
            title: "Quadratics",
            subjectId: subject.id,
            coverColorHex: "#0A84FF",
            coverTexture: .none,
            pageSize: .a4,
            template: .blank
        )
        let folder = try storage.createFolder(name: "Term 1", in: subject)

        XCTAssertNil(nb.folderId, "Notebook should start with no folder")
        try storage.moveNotebook(nb, toFolder: folder.id)
        XCTAssertEqual(nb.folderId, folder.id, "folderId should be updated to target folder")
    }

    func test_moveNotebookOutOfFolder_setsFolderIdNil() throws {
        let subject = try storage.createSubject(name: "Maths", colorHex: "#FF3B30")
        let nb = try storage.createNotebook(
            title: "X",
            subjectId: subject.id,
            coverColorHex: "#0A84FF",
            coverTexture: .none,
            pageSize: .a4,
            template: .blank
        )
        let folder = try storage.createFolder(name: "F", in: subject)
        try storage.moveNotebook(nb, toFolder: folder.id)
        XCTAssertEqual(nb.folderId, folder.id)
        try storage.moveNotebook(nb, toFolder: nil)
        XCTAssertNil(nb.folderId, "folderId should clear when moved out")
    }

    // MARK: - Duplicate purge (off-main sweep)

    /// The mid-session dedup sweep now runs on a background
    /// `ModelContext` (device trace 2026-07-24: on the main thread it
    /// froze scrolling ~289 ms). These pin the pure sweep logic that
    /// both the launch (main) and background paths share, so the move
    /// off-main can't silently change WHICH row survives.

    private func makeDupNotebook(id: UUID, title: String) -> Notebook {
        let nb = Notebook(
            title: title,
            subjectId: nil,
            coverColorHex: "",
            coverTexture: .none,
            pageSize: .a4,
            defaultTemplate: .blank
        )
        nb.id = id
        return nb
    }

    func test_runDuplicatePurge_removesDuplicates_keepingNewest() throws {
        let ctx = container.mainContext
        let sharedId = UUID()
        let older = makeDupNotebook(id: sharedId, title: "older")
        older.updatedAt = Date(timeIntervalSince1970: 1_000)
        let newer = makeDupNotebook(id: sharedId, title: "newer")
        newer.updatedAt = Date(timeIntervalSince1970: 2_000)
        ctx.insert(older)
        ctx.insert(newer)

        let purged = StorageService.runDuplicatePurge(in: ctx)
        XCTAssertEqual(purged, 1, "exactly one of the two same-id rows is removed")

        let survivors = (try ctx.fetch(FetchDescriptor<Notebook>()))
            .filter { $0.id == sharedId }
        XCTAssertEqual(survivors.count, 1)
        XCTAssertEqual(survivors.first?.title, "newer",
                       "newest updatedAt wins among non-tombstoned copies")
    }

    func test_runDuplicatePurge_prefersTombstone_overFresherShadow() throws {
        // CloudKit's per-property merge can echo a fresher, un-deleted
        // shadow of a row the user already deleted. Newest-wins alone
        // would resurrect the delete; the sweep must keep the tombstone.
        let ctx = container.mainContext
        let sharedId = UUID()
        let deleted = makeDupNotebook(id: sharedId, title: "deleted")
        deleted.deletedAt = Date(timeIntervalSince1970: 1_000)
        deleted.isDeleted = true
        deleted.updatedAt = Date(timeIntervalSince1970: 1_000)
        let freshShadow = makeDupNotebook(id: sharedId, title: "shadow")
        freshShadow.updatedAt = Date(timeIntervalSince1970: 5_000)  // newer!
        ctx.insert(deleted)
        ctx.insert(freshShadow)

        let purged = StorageService.runDuplicatePurge(in: ctx)
        XCTAssertEqual(purged, 1)

        let survivors = (try ctx.fetch(FetchDescriptor<Notebook>()))
            .filter { $0.id == sharedId }
        XCTAssertEqual(survivors.count, 1)
        XCTAssertEqual(survivors.first?.title, "deleted",
                       "the tombstone is kept even though the shadow is newer")
    }

    func test_runDuplicatePurge_noDuplicates_removesNothing() throws {
        let ctx = container.mainContext
        ctx.insert(makeDupNotebook(id: UUID(), title: "a"))
        ctx.insert(makeDupNotebook(id: UUID(), title: "b"))
        XCTAssertEqual(StorageService.runDuplicatePurge(in: ctx), 0)
    }

    /// The saved library is checked with a direct database query first, so
    /// the query has to notice a duplicate in every kind of row.
    func test_runDuplicatePurge_findsDuplicatesInASavedLibrary() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dup-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let schema = Schema(versionedSchema: CeciliasNotesSchemaV6.self)
        let saved = try ModelContainer(for: schema, configurations: ModelConfiguration(
            schema: schema, url: dir.appendingPathComponent("t.sqlite"), cloudKitDatabase: .none))
        func check(_ kind: String, _ make: (UUID) -> any PersistentModel) throws {
            let id = UUID()
            for expected in [0, 1] {
                let ctx = ModelContext(saved)
                ctx.insert(make(id))
                try ctx.save()
                XCTAssertEqual(StorageService.runDuplicatePurge(in: ctx), expected, kind)
                try ctx.save()
            }
        }
        try check("notebook") { makeDupNotebook(id: $0, title: "n") }
        try check("page") { let p = Page(notebookId: UUID(), pageNumber: 1, pageSize: .a4, backgroundTemplate: .blank); p.id = $0; return p }
        try check("element") {
            let e = PageElement(pageId: UUID(), notebookId: UUID(), kind: .text, normalizedX: 0, normalizedY: 0,
                                normalizedWidth: 1, normalizedHeight: 1, zIndex: 0)
            e.id = $0; return e
        }
        try check("subject") { let s = Subject(name: "s", colorHex: "#000000"); s.id = $0; return s }
    }
}
