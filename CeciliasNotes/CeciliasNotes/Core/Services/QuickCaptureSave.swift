import Foundation
import CoreGraphics
import SwiftData

/// JSON payload written by the share extension for text / URL shares.
/// File extension: `.cnshare` in the app-group ShareInbox folder.
struct ShareCapturePayload: Codable, Sendable {
    let title: String
    let body: String

    static let fileExtension = "cnshare"
}

/// Saves a title + body into a new notebook under Unfiled (creates
/// the subject when missing). Shared by Mac quick capture, Services
/// menu, and the iOS share-extension text path.
@MainActor
enum QuickCaptureSave {

    @discardableResult
    static func save(title: String, body: String) -> UUID? {
        let storage = StorageService.shared
        let context = storage.context
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty || !trimmedBody.isEmpty else { return nil }

        let subjectId = unfiledSubjectId(context: context)
        // Shared page titles are often longer than the 80-character
        // notebook limit; an over-long title made every later save from
        // the customise panel fail.
        let notebookTitle = trimmedTitle.isEmpty
            ? "Capture"
            : String(trimmedTitle.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)

        let notebook = Notebook(
            title: notebookTitle,
            subjectId: subjectId,
            coverColorHex: "#FAFAF8",
            pageSize: .a4
        )
        context.insert(notebook)
        notebook.sortOrder = (storage.fetchNotebooks(subjectId: subjectId).map(\.sortOrder).max() ?? -1) + 1
        // Both sides of the relationship, as `createNotebook` does —
        // CloudKit syncs the reference, not the raw `subjectId`.
        if let subjectId,
           let subject = (try? context.fetch(
               FetchDescriptor<Subject>(predicate: #Predicate { $0.id == subjectId })
           ))?.first {
            notebook.subject = subject
        }

        let page = Page(
            notebookId: notebook.id,
            pageNumber: 1,
            pageSize: .a4,
            backgroundTemplate: .blank
        )
        page.notebook = notebook
        context.insert(page)
        notebook.pages = [page]
        // Was left at 0 — the library card read "0 pages".
        notebook.totalPageCount = 1

        if !trimmedBody.isEmpty {
            _ = TextElementCommit.create(
                text: trimmedBody,
                source: .typed,
                pageId: page.id,
                notebookId: notebook.id,
                normalizedRect: CGRect(x: 0.08, y: 0.10, width: 0.84, height: 0.35),
                context: context
            )
        }

        do {
            try context.save()
        } catch {
            return nil
        }

        RecentNotebooksTracker.markOpened(notebook.id)
        // Make the capture searchable and visible to the widget now,
        // not at the next full index refresh.
        storage.scheduleSpotlightReindex(for: notebook)
        storage.scheduleWidgetSnapshot()
        return notebook.id
    }

    private static func unfiledSubjectId(context: ModelContext) -> UUID? {
        let descriptor = FetchDescriptor<Subject>(
            predicate: #Predicate { $0.isDeleted == false && $0.deletedAt == nil }
        )
        let subjects = (try? context.fetch(descriptor)) ?? []
        if let unfiled = subjects.first(where: { $0.name.lowercased() == "unfiled" }) {
            return unfiled.id
        }
        let subject = Subject(
            name: "Unfiled",
            colorHex: CeciliasNotesColorPresets.subjectColors.first ?? "#7F7F7F",
            sortOrder: subjects.count
        )
        context.insert(subject)
        return subject.id
    }
}
