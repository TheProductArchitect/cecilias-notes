import SwiftData
import XCTest
@testable import CeciliasNotes

/// USER_FLOWS coverage: library_notebooks.move_to_subject / reorder, and
/// the two subject-delete modes (notebooks to Unfiled, or into Trash).
/// Duplicate is covered by DuplicationFidelityTests. In-memory, hermetic.
@MainActor
final class NotebookFlowTests: XCTestCase {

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

    private func notebook(_ title: String, in subjectId: UUID? = nil) throws -> Notebook {
        let nb = try storage.createNotebook(
            title: title, subjectId: nil, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        if let subjectId { try storage.moveNotebook(nb, to: subjectId) }
        return nb
    }

    /// createSubject only accepts the preset palette.
    private static var color: String { CeciliasNotesColorPresets.subjectColors[0] }

    private func live(_ id: UUID) -> Notebook? { storage.fetchAllNotebooks().first { $0.id == id } }

    // MARK: move_to_subject

    func test_moveNotebook_betweenSubjects_updatesBothSides() throws {
        let a = try storage.createSubject(name: "A", colorHex: Self.color)
        let b = try storage.createSubject(name: "B", colorHex: Self.color)
        let nb = try notebook("Mover", in: a.id)
        nb.folderId = UUID()
        try storage.moveNotebook(nb, to: b.id)
        XCTAssertEqual(nb.subjectId, b.id)
        XCTAssertEqual(nb.subject?.id, b.id)
        XCTAssertFalse((a.notebooks ?? []).contains { $0.id == nb.id }, "removed from the old subject")
        XCTAssertTrue((b.notebooks ?? []).contains { $0.id == nb.id }, "listed under the new subject")
        XCTAssertNil(nb.folderId, "folders are per-subject; a stale folder id must be cleared")
    }

    func test_moveNotebook_toNoSubject_detaches() throws {
        let a = try storage.createSubject(name: "A", colorHex: Self.color)
        let nb = try notebook("Loose", in: a.id)
        try storage.moveNotebook(nb, to: nil)
        XCTAssertNil(nb.subjectId)
        XCTAssertNil(nb.subject)
        XCTAssertFalse((a.notebooks ?? []).contains { $0.id == nb.id })
        XCTAssertNotNil(live(nb.id), "still a live notebook")
    }

    // MARK: reorder

    func test_reorderNotebooks_assignsSortOrderInGivenOrder() throws {
        let n1 = try notebook("1"), n2 = try notebook("2"), n3 = try notebook("3")
        try storage.reorderNotebooks([n3, n1, n2], in: nil)
        XCTAssertEqual([n3, n1, n2].map(\.sortOrder), [0, 1, 2])
    }

    // MARK: subject delete

    func test_deleteSubject_movingToUnfiled_keepsNotebooksLive() throws {
        let s = try storage.createSubject(name: "Course", colorHex: Self.color)
        let n1 = try notebook("Lecture 1", in: s.id)
        let n2 = try notebook("Lecture 2", in: s.id)
        try storage.deleteSubject(s, moveNotebooksToUnfiled: true)
        let unfiled = try storage.unfiledSubjectId()
        for nb in [n1, n2] {
            XCTAssertNotNil(live(nb.id), "\(nb.title) must survive")
            XCTAssertEqual(nb.subjectId, unfiled)
        }
    }

    func test_deleteSubject_withoutMove_sendsNotebooksToTrash() throws {
        let s = try storage.createSubject(name: "Old", colorHex: Self.color)
        let nb = try notebook("Archived", in: s.id)
        try storage.deleteSubject(s)
        XCTAssertNil(live(nb.id), "gone from the library")
        let trash = TrashService(storage: storage).fetchAll().map(\.id)
        XCTAssertTrue(trash.contains(nb.id), "but recoverable from Trash")
        XCTAssertTrue(trash.contains(s.id))
    }

    func test_unfiledSubject_isReusedNotDuplicated() throws {
        let first = try storage.unfiledSubjectId()
        let second = try storage.unfiledSubjectId()
        XCTAssertEqual(first, second)
    }
}
