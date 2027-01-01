import SwiftData
import XCTest
@testable import CeciliasNotes

/// Work done on the main thread at launch, on a library far bigger than most:
/// 300 notebooks, 6,000 pages, 18,000 items. iOS kills an app that takes too
/// long to open, so none of it may grow into seconds.
final class LargeLibraryTests: XCTestCase {

    @MainActor
    func test_launchWorkStaysShort() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LargeLibrary-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let schema = Schema(versionedSchema: CeciliasNotesSchemaV6.self)
        let config = ModelConfiguration(schema: schema, url: dir.appendingPathComponent("t.sqlite"), cloudKitDatabase: .none)

        try autoreleasepool {
            let ctx = ModelContext(try ModelContainer(for: schema, configurations: config))
            ctx.autosaveEnabled = false
            let ink = Data(count: 4_000)
            for s in 0..<10 {
                let subject = Subject(name: "S\(s)", colorHex: "#000000")
                ctx.insert(subject)
                for n in 0..<30 {
                    let notebook = Notebook(title: "N\(s)-\(n)", subjectId: subject.id, coverColorHex: "#000000")
                    notebook.subject = subject
                    ctx.insert(notebook)
                    for p in 1...20 {
                        let page = Page(notebookId: notebook.id, pageNumber: p, pageSize: .a4, backgroundTemplate: .blank)
                        page.notebook = notebook
                        ctx.insert(page)
                        for z in 0..<3 {
                            let element = PageElement(pageId: page.id, notebookId: notebook.id, kind: .stroke,
                                                      normalizedX: 0, normalizedY: 0, normalizedWidth: 1,
                                                      normalizedHeight: 1, zIndex: z)
                            ctx.insert(element)
                            let stroke = StrokeContent(strokeData: ink)
                            ctx.insert(stroke)
                            element.strokeContent = stroke
                        }
                    }
                    notebook.totalPageCount = 20
                }
                try ctx.save()
            }
        }

        func timed(_ what: String, limit: Double, _ work: () throws -> Void) rethrows {
            let start = Date()
            try work()
            let took = Date().timeIntervalSince(start)
            print("CN-LAUNCH \(what): \(Int(took * 1000)) ms")
            XCTAssertLessThan(took, limit, what)
        }

        let container = try ModelContainer(for: schema, configurations: config)
        let storage = StorageService(container: container)
        timed("duplicate purge", limit: 1) { storage.purgeDuplicateRows() }
        timed("reconcile", limit: 0.5) { storage.reconcileSoftDeleteFlags() }
        timed("all notebooks", limit: 0.5) { XCTAssertEqual(storage.fetchAllNotebooks().count, 300) }
        timed("page count backfill", limit: 1.5) {
            UserDefaults.standard.removeObject(forKey: "cache.pageCount.backfillCompleted.v1")
            storage.runOneTimePageCountBackfillIfNeeded()
        }
        timed("orphan sweep", limit: 0.5) { MediaStorage.purgeAllOrphans(context: storage.context) }
    }
}
