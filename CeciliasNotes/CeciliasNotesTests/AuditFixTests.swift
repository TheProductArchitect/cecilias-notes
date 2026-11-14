import XCTest
import SwiftData
@testable import CeciliasNotes

/// Regression tests for the 2026-11-14 source audit. Each test names the
/// user-visible failure it pins down. In-memory container, hermetic.
@MainActor
final class AuditFixTests: XCTestCase {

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

    private func makeSubject(_ name: String = "Audit") throws -> Subject {
        try storage.createSubject(
            name: name,
            colorHex: CeciliasNotesColorPresets.subjectColors.first ?? "#7F7F7F"
        )
    }

    private func makeNotebook(_ title: String, in subject: Subject, folder: Folder? = nil) throws -> Notebook {
        let nb = try storage.createNotebook(
            title: title, subjectId: subject.id, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        if let folder { try storage.moveNotebook(nb, toFolder: folder.id) }
        return nb
    }

    private func trashItem(_ id: UUID) throws -> TrashItem {
        try XCTUnwrap(trash.fetchAll().first { $0.id == id }, "item should be in Trash")
    }

    // MARK: Duplicate notebook

    func test_duplicateNotebook_insideFolder_staysInThatFolder() async throws {
        let subject = try makeSubject()
        let folder = try storage.createFolder(name: "Term 1", in: subject)
        let original = try makeNotebook("Lecture notes", in: subject, folder: folder)

        let copy = try await storage.duplicateNotebook(original)

        XCTAssertEqual(copy.folderId, folder.id, "copy must appear next to its original")
        XCTAssertEqual(storage.fetchNotebooks(inFolder: folder.id).count, 2)
    }

    func test_duplicateNotebook_longTitle_staysWithinTitleLimit() async throws {
        let subject = try makeSubject()
        let original = try makeNotebook(String(repeating: "a", count: 80), in: subject)

        let copy = try await storage.duplicateNotebook(original)

        XCTAssertLessThanOrEqual(copy.title.count, 80)
        XCTAssertTrue(copy.title.hasSuffix(" Copy"))
        // The customise panel re-saves the title as-is; it must not throw.
        XCTAssertNoThrow(try storage.updateNotebook(
            copy, title: copy.title, coverColorHex: nil, isPinned: nil, tags: nil))
    }

    func test_duplicateNotebook_sortsAfterExistingNotebooks() async throws {
        let subject = try makeSubject()
        let first = try makeNotebook("One", in: subject)
        let second = try makeNotebook("Two", in: subject)

        let copy = try await storage.duplicateNotebook(first)

        XCTAssertGreaterThan(copy.sortOrder, second.sortOrder)
    }

    func test_duplicateNotebook_dictatedTextPointsAtTheCopiedRecording() async throws {
        let subject = try makeSubject()
        let original = try makeNotebook("Dictation", in: subject)
        let secondPage = try storage.createPage(in: original, after: nil)
        let firstPage = try XCTUnwrap(storage.fetchPages(in: original).first)

        // Recording on page 1, transcript continuation on page 2.
        let audioId = UUID()
        let audioElement = PageElement(
            pageId: firstPage.id, notebookId: original.id, kind: .audio,
            normalizedX: 0.1, normalizedY: 0.1, normalizedWidth: 0.5, normalizedHeight: 0.1,
            rotation: 0, zIndex: 1, opacity: 1, isLocked: false)
        let audio = AudioContent(id: audioId, filename: "\(audioId.uuidString).m4a",
                                 durationSeconds: 3, transcript: "hello")
        audio.element = audioElement
        audioElement.audioContent = audio
        storage.context.insert(audioElement)

        let textElement = PageElement(
            pageId: secondPage.id, notebookId: original.id, kind: .text,
            normalizedX: 0.1, normalizedY: 0.1, normalizedWidth: 0.5, normalizedHeight: 0.1,
            rotation: 0, zIndex: 1, opacity: 1, isLocked: false)
        let text = TextContent(text: "world", source: .typed, size: .body, anchorAudioId: audioId)
        text.element = textElement
        textElement.textContent = text
        storage.context.insert(textElement)
        try storage.context.save()

        let copy = try await storage.duplicateNotebook(original)

        let copyId = copy.id
        let copied = try storage.context.fetch(FetchDescriptor<PageElement>(
            predicate: #Predicate { $0.notebookId == copyId }))
        let copiedAudioId = try XCTUnwrap(copied.first { $0.kind == .audio }?.audioContent?.id)
        let copiedAnchor = try XCTUnwrap(
            copied.first { $0.kind == .text }?.textContent?.anchorAudioId)

        XCTAssertNotEqual(copiedAudioId, audioId, "copy gets its own recording")
        XCTAssertEqual(copiedAnchor, copiedAudioId,
                       "copied transcript must play the copy's recording, not the original's")
    }

    // MARK: Trash restore

    func test_restoreNotebook_fromNestedDeletedFolders_restoresTheWholeFolderChain() throws {
        let subject = try makeSubject()
        let outer = try storage.createFolder(name: "Outer", in: subject)
        let inner = try storage.createFolder(name: "Inner", in: subject, parentFolderId: outer.id)
        let nb = try makeNotebook("Deep", in: subject, folder: inner)

        try storage.deleteFolderAndContents(outer)
        try trash.restore(try trashItem(nb.id))

        XCTAssertNil(nb.deletedAt)
        XCTAssertNil(inner.deletedAt, "the notebook's folder comes back")
        XCTAssertNil(outer.deletedAt, "and so does every folder above it, or the notebook is unreachable")
        XCTAssertEqual(storage.fetchSubfolders(of: outer.id).map(\.id), [inner.id])
    }

    func test_restoreFolder_withDeletedParent_restoresTheParent() throws {
        let subject = try makeSubject()
        let outer = try storage.createFolder(name: "Outer", in: subject)
        let inner = try storage.createFolder(name: "Inner", in: subject, parentFolderId: outer.id)

        try storage.deleteFolderAndContents(outer)
        try trash.restore(try trashItem(inner.id))

        XCTAssertNil(inner.deletedAt)
        XCTAssertNil(outer.deletedAt)
    }

    func test_restoreNotebook_whoseFolderWasPermanentlyDeleted_landsAtSubjectRoot() throws {
        let subject = try makeSubject()
        let folder = try storage.createFolder(name: "Gone", in: subject)
        let nb = try makeNotebook("Orphan", in: subject, folder: folder)

        try storage.deleteFolderAndContents(folder)
        try trash.permanentlyDelete(try trashItem(folder.id))
        try trash.restore(try trashItem(nb.id))

        XCTAssertNil(nb.folderId, "a dangling folderId hides the notebook from every library level")
        XCTAssertEqual(storage.fetchNotebooksWithoutFolder(subjectId: subject.id).map(\.id), [nb.id])
    }

    func test_restoreElement_onDeletedPage_updatesNotebookPageCount() throws {
        let subject = try makeSubject()
        let nb = try makeNotebook("Count", in: subject)
        let page2 = try storage.createPage(in: nb, after: nil)

        let element = PageElement(
            pageId: page2.id, notebookId: nb.id, kind: .stickyNote,
            normalizedX: 0.1, normalizedY: 0.1, normalizedWidth: 0.2, normalizedHeight: 0.2,
            rotation: 0, zIndex: 1, opacity: 1, isLocked: false)
        let sticky = StickyNoteContent(text: "note", colorVariant: "yellow")
        sticky.element = element
        element.stickyNoteContent = sticky
        storage.context.insert(element)
        element.deletedAt = Date()
        try storage.context.save()

        try storage.deletePage(page2)
        XCTAssertEqual(nb.totalPageCount, 1)

        try trash.restore(try trashItem(element.id))

        XCTAssertEqual(storage.fetchPages(in: nb).count, 2, "the element's page comes back with it")
        XCTAssertEqual(nb.totalPageCount, 2, "and the notebook's page count follows")
    }

    // MARK: Counts after a soft delete

    func test_addPage_afterDeletingAPage_countsOnlyLivePages() throws {
        let subject = try makeSubject()
        let nb = try makeNotebook("Pages", in: subject)
        let page2 = try storage.createPage(in: nb, after: nil)
        _ = try storage.createPage(in: nb, after: nil)

        try storage.deletePage(page2)
        _ = try storage.createPage(in: nb, after: nil)

        XCTAssertEqual(storage.fetchPages(in: nb).count, 3)
        XCTAssertEqual(nb.totalPageCount, 3, "a trashed page must not be counted")
    }

    func test_duplicatePage_afterDeletingAPage_countsOnlyLivePages() throws {
        let subject = try makeSubject()
        let nb = try makeNotebook("Pages", in: subject)
        let page2 = try storage.createPage(in: nb, after: nil)
        let first = try XCTUnwrap(storage.fetchPages(in: nb).first)

        try storage.deletePage(page2)
        _ = try storage.duplicatePage(first)

        XCTAssertEqual(nb.totalPageCount, 2, "a trashed page must not be counted")
    }

    func test_liveNotebookCount_afterDeletingANotebook_excludesIt() throws {
        let subject = try makeSubject()
        let a = try makeNotebook("A", in: subject)
        _ = try makeNotebook("B", in: subject)

        try storage.deleteNotebook(a)

        XCTAssertEqual(storage.liveNotebookCount(in: subject), 1,
                       "the delete-subject alert must not count trashed notebooks")
    }

    // MARK: Cascade deletes

    func test_deleteFolderAndContents_softDeletesNestedNotebooks() throws {
        let subject = try makeSubject()
        let outer = try storage.createFolder(name: "Outer", in: subject)
        let inner = try storage.createFolder(name: "Inner", in: subject, parentFolderId: outer.id)
        let a = try makeNotebook("A", in: subject, folder: outer)
        let b = try makeNotebook("B", in: subject, folder: inner)

        try storage.deleteFolderAndContents(outer)

        // `deletedAt`, not `isDeleted`: the bool reads false on an
        // in-memory row between a save and the next fetch.
        XCTAssertNotNil(a.deletedAt)
        XCTAssertNotNil(b.deletedAt)
        XCTAssertTrue(storage.fetchAllNotebooks().isEmpty)
    }

    // MARK: Archive import hardening

    func test_archiveImageExtension_cannotEscapeTheMediaFolder() {
        XCTAssertEqual(NotebookArchiveIO.safeFileExtension("png"), "png")
        XCTAssertEqual(NotebookArchiveIO.safeFileExtension("JPEG"), "jpeg")
        XCTAssertEqual(NotebookArchiveIO.safeFileExtension(""), "jpg")
        XCTAssertEqual(NotebookArchiveIO.safeFileExtension("../.."), "jpg")

        let hostile = NotebookArchiveIO.safeFileExtension("x/../../../Library/evil")
        XCTAssertFalse(hostile.contains("/"))
        XCTAssertFalse(hostile.contains("."))
        XCTAssertLessThanOrEqual(hostile.count, 8)

        let url = MediaStorage.url(for: .images, id: UUID(), fileExtension: hostile)
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL.path,
                       MediaStorage.directory(for: .images).standardizedFileURL.path)
    }

    // MARK: Export page range

    func test_exportRange_nonContiguousList_exportsOnlyTheListedPages() throws {
        let range = try PageRange.parse("1-3, 8", total: 10)
        XCTAssertEqual(range.resolve(totalPages: 10), [0, 1, 2, 7],
                       "pages 4-7 were never asked for")
    }

    func test_exportRange_contiguousAndOverlapping_collapseToARange() throws {
        XCTAssertEqual(try PageRange.parse("2-4", total: 10), .range(2...4))
        XCTAssertEqual(try PageRange.parse("1-3, 2-5", total: 10), .range(1...5))
        XCTAssertEqual(try PageRange.parse("3, 1, 2, 2", total: 10), .range(1...3))
        XCTAssertEqual(try PageRange.parse(" 7 ", total: 10), .range(7...7))
    }

    func test_exportRange_invalidInput_isRejected() {
        XCTAssertThrowsError(try PageRange.parse("", total: 10))
        XCTAssertThrowsError(try PageRange.parse(",", total: 10))
        XCTAssertThrowsError(try PageRange.parse("0", total: 10))
        XCTAssertThrowsError(try PageRange.parse("11", total: 10))
        XCTAssertThrowsError(try PageRange.parse("5-2", total: 10))
        XCTAssertThrowsError(try PageRange.parse("1-", total: 10))
        XCTAssertThrowsError(try PageRange.parse("abc", total: 10))
    }

    func test_exportRange_pagesList_isClampedToTheNotebook() {
        XCTAssertEqual(PageRange.pages([1, 3, 9]).resolve(totalPages: 3), [0, 2])
    }

    // MARK: Trash expiry (30-day reaper)

    private var longAgo: Date { Date().addingTimeInterval(-31 * 24 * 3600) }

    private func allNotebooks() throws -> [Notebook] {
        try storage.context.fetch(FetchDescriptor<Notebook>())
    }

    func test_trashExpiry_touchesOnlyExpiredTrash() throws {
        let subject = try makeSubject()
        let live = try makeNotebook("Live", in: subject)
        let fresh = try makeNotebook("Fresh trash", in: subject)
        let stale = try makeNotebook("Stale trash", in: subject)
        let livePage = try XCTUnwrap(storage.fetchPages(in: live).first)
        try storage.deleteNotebook(fresh)
        try storage.deleteNotebook(stale)
        stale.deletedAt = longAgo
        try storage.context.save()

        try storage.purgeExpiredDeletedRecords()

        let titles = Set(try allNotebooks().map(\.title))
        XCTAssertEqual(titles, ["Live", "Fresh trash"])
        XCTAssertNil(live.deletedAt)
        XCTAssertNotNil(storage.fetchPage(id: livePage.id), "live pages must survive")
        XCTAssertEqual(storage.fetchSubjects().map(\.id), [subject.id])
    }

    func test_trashExpiry_keepsExpiredSubjectThatStillHoldsALiveNotebook() throws {
        let subject = try makeSubject()
        let nb = try makeNotebook("Survivor", in: subject)
        try storage.deleteSubject(subject)
        subject.deletedAt = longAgo
        // Notebook came back (restore / sync) while the subject row stayed trashed.
        nb.isDeleted = false
        nb.deletedAt = nil
        try storage.context.save()

        try storage.purgeExpiredDeletedRecords()

        XCTAssertTrue(try allNotebooks().contains { $0.title == "Survivor" })
    }

    func test_trashExpiry_movesLiveNotebookOutOfExpiredFolder() throws {
        let subject = try makeSubject()
        let folder = try storage.createFolder(name: "Old", in: subject)
        let nb = try makeNotebook("Inside", in: subject, folder: folder)
        try storage.deleteFolderAndContents(folder)
        folder.deletedAt = longAgo
        nb.isDeleted = false
        nb.deletedAt = nil
        nb.folderId = folder.id
        try storage.context.save()

        try storage.purgeExpiredDeletedRecords()

        let survivor = try XCTUnwrap(try allNotebooks().first { $0.title == "Inside" })
        XCTAssertNil(survivor.folderId, "must not point at a folder that no longer exists")
        XCTAssertTrue(try storage.context.fetch(FetchDescriptor<Folder>()).isEmpty)
    }

    func test_trashedNotebookEditedAfterwards_staysInTrash() throws {
        let subject = try makeSubject()
        let nb = try makeNotebook("Edited later", in: subject)
        try storage.deleteNotebook(nb)
        // Sync or a re-import can touch a trashed row; it must not
        // drop out of the Trash list when that happens.
        nb.title = "Edited later 2"
        try storage.context.save()

        XCTAssertTrue(trash.fetchAll().contains { $0.id == nb.id })
        XCTAssertFalse(storage.fetchAllNotebooks().contains { $0.id == nb.id })
    }
}
