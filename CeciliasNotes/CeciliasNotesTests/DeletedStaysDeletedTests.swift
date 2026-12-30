import XCTest
import SwiftData
@testable import CeciliasNotes

/// Core Data's own `isDeleted` shadows the stored attribute of the same
/// name: once a soft delete is saved the property reads `false` again,
/// and the next write to that row puts it back in every query that
/// trusts the flag alone. `deletedAt` is the reliable marker.
@MainActor
final class DeletedStaysDeletedTests: XCTestCase {

    private var storage: StorageService { .shared }
    private var context: ModelContext { storage.context }

    func test_editAfterDelete_doesNotBringAnythingBack() throws {
        let subject = try storage.createSubject(name: "Ghost subject", colorHex: "#FF3B30")
        let folder = try storage.createFolder(name: "Ghost folder", in: subject)
        let keep = try storage.createNotebook(
            title: "Kept", subjectId: subject.id, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        let notebook = try storage.createNotebook(
            title: "Ghost notebook", subjectId: subject.id, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        let page = try storage.createPage(in: keep, after: nil)
        let (subjectId, folderId, notebookId, pageId) = (subject.id, folder.id, notebook.id, page.id)
        defer {
            context.delete(notebook); context.delete(keep)
            context.delete(folder); context.delete(subject)
            try? context.save()
        }

        try storage.deletePage(page)
        try storage.deleteNotebook(notebook)
        try storage.deleteFolder(folder)
        try context.save()

        // Anything that touches a trashed row: a sync merge, a search
        // index pass, a thumbnail refresh.
        page.updatedAt = Date()
        notebook.updatedAt = Date()
        folder.updatedAt = Date()
        for phase in ["unsaved edit", "saved edit"] {
            XCTAssertFalse(storage.fetchPages(in: keep).contains { $0.id == pageId }, "page, \(phase)")
            XCTAssertFalse(storage.fetchAllNotebooks().contains { $0.id == notebookId }, "all notebooks, \(phase)")
            XCTAssertFalse(storage.fetchNotebooks(subjectId: subjectId).contains { $0.id == notebookId }, "subject's notebooks, \(phase)")
            XCTAssertFalse(storage.fetchAllFolders().contains { $0.id == folderId }, "folder, \(phase)")
            try context.save()
        }

        try storage.deleteSubject(subject)
        try context.save()
        subject.updatedAt = Date()
        XCTAssertFalse(storage.fetchSubjects().contains { $0.id == subjectId }, "subject, unsaved edit")
        try context.save()
        XCTAssertFalse(storage.fetchSubjects().contains { $0.id == subjectId }, "subject, saved edit")
    }
}
