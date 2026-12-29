import XCTest
import SwiftData
@testable import CeciliasNotes

/// Importing an agent's `.inkbook` must never destroy work done in the
/// app. Drives the real import pipeline (`importFile`) with files shaped
/// exactly like the ones `cecilias-notes-mcp` writes.
@MainActor
final class InkbookImportSafetyTests: XCTestCase {

    private var context: ModelContext { StorageService.shared.context }
    private var dir: URL!
    private var notebookIds: [UUID] = []

    override func setUp() async throws {
        try await super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("inkbook-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for id in notebookIds {
            for page in pages(of: id, includeTrashed: true) { context.delete(page) }
            for element in elements(of: id) { context.delete(element) }
            if let nb = notebook(id) { context.delete(nb) }
        }
        try? context.save()
        notebookIds = []
        try? FileManager.default.removeItem(at: dir)
        try await super.tearDown()
    }

    // MARK: Helpers

    private func notebook(_ id: UUID) -> Notebook? {
        try? context.fetch(FetchDescriptor<Notebook>(predicate: #Predicate { $0.id == id })).first
    }

    private func pages(of id: UUID, includeTrashed: Bool = false) -> [Page] {
        let all = (try? context.fetch(FetchDescriptor<Page>(
            predicate: #Predicate { $0.notebookId == id },
            sortBy: [SortDescriptor(\.pageNumber)]))) ?? []
        return includeTrashed ? all : all.filter { $0.deletedAt == nil }
    }

    private func elements(of id: UUID) -> [PageElement] {
        (try? context.fetch(FetchDescriptor<PageElement>(predicate: #Predicate { $0.notebookId == id }))) ?? []
    }

    /// Same JSON shape and timestamp format (milliseconds) as the MCP server.
    private func write(
        id: UUID, action: String, pageIds: [UUID], title: String = "Agent notes",
        subject: String = "Import safety", updatedAt: String = "2026-06-10T10:00:00.123Z",
        base: String? = nil, name: String? = nil
    ) throws -> URL {
        var json: [String: Any] = [
            "version": "1", "id": id.uuidString, "title": title, "subject": subject,
            "created_at": "2026-06-10T09:00:00.456Z", "updated_at": updatedAt,
            "page_size": "a4", "mcp_action": action,
            "agent": ["written_by": "Claude", "tool": "cecilias-notes-mcp", "tool_version": "2.3.0"],
            "pages": pageIds.enumerated().map { i, pid in
                ["id": pid.uuidString, "index": i, "created_at": "2026-06-10T09:00:00.456Z",
                 "blocks": [["type": "paragraph", "content": "page \(i)", "id": UUID().uuidString]]] as [String: Any]
            },
        ]
        if let base { json["base_updated_at"] = base }
        let url = dir.appendingPathComponent(name ?? "\(UUID().uuidString).inkbook")
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        return url
    }

    private func importNew(pageIds: [UUID]) async throws -> (UUID, URL) {
        let id = UUID()
        notebookIds.append(id)
        let url = try write(id: id, action: "create", pageIds: pageIds)
        await CeciliasNotesImporter.shared.importFile(at: url).value
        XCTAssertEqual(pages(of: id).count, pageIds.count, "precondition: notebook imported")
        return (id, url)
    }

    private func draw(on pageId: UUID, notebook id: UUID) throws {
        let element = PageElement(
            pageId: pageId, notebookId: id, kind: .stroke,
            normalizedX: 0, normalizedY: 0, normalizedWidth: 1, normalizedHeight: 1, zIndex: 0)
        element.strokeContent = StrokeContent(
            strokeData: Data([1, 2, 3]), toolKind: "pen", colorHex: "#000000", widthBase: 2, opacity: 1)
        context.insert(element)
        try context.save()
    }

    private func inkCount(_ id: UUID) -> Int { elements(of: id).filter { $0.kind == .stroke }.count }

    // MARK: Tests

    func test_append_keepsInk_whenAgentReadTheLatestVersion() async throws {
        let p1 = UUID(), p2 = UUID()
        let (id, _) = try await importNew(pageIds: [p1])
        try draw(on: p1, notebook: id)
        let base = ISO8601DateFormatter().string(from: try XCTUnwrap(notebook(id)).updatedAt)
        let url = try write(id: id, action: "append", pageIds: [p1, p2],
                            updatedAt: "2026-06-10T11:00:00.000Z", base: base)
        await CeciliasNotesImporter.shared.importFile(at: url).value
        XCTAssertEqual(pages(of: id).map(\.id), [p1, p2])
        XCTAssertEqual(inkCount(id), 1, "appending a page must not erase drawings on existing pages")
    }

    func test_sameCreateDeliveredTwice_keepsInkAndUserPages() async throws {
        let p1 = UUID()
        let (id, url) = try await importNew(pageIds: [p1])
        try draw(on: p1, notebook: id)
        let nb = try XCTUnwrap(notebook(id))
        _ = try StorageService.shared.createPage(in: nb, after: nil)
        // Second copy: the iCloud file landing after the direct one.
        let copy = dir.appendingPathComponent("copy.inkbook")
        try JSONSerialization.data(withJSONObject: [
            "version": "1", "id": id.uuidString, "title": "Agent notes", "subject": "Import safety",
            "created_at": "2026-06-10T09:00:00.456Z", "updated_at": "2026-06-10T10:00:01.000Z",
            "mcp_action": "create",
            "pages": [["id": p1.uuidString, "index": 0, "created_at": "2026-06-10T09:00:00.456Z",
                       "blocks": [["type": "paragraph", "content": "page 0"]]] as [String: Any]],
        ] as [String: Any]).write(to: copy)
        await CeciliasNotesImporter.shared.importFile(at: copy).value
        _ = url
        XCTAssertEqual(inkCount(id), 1, "a repeat delivery must not erase drawings")
        XCTAssertEqual(pages(of: id).count, 2, "a repeat delivery must not remove pages added in the app")
    }

    func test_append_keepsRename() async throws {
        let p1 = UUID(), p2 = UUID()
        let (id, _) = try await importNew(pageIds: [p1])
        try XCTUnwrap(notebook(id)).title = "My own title"
        try context.save()
        let url = try write(id: id, action: "append", pageIds: [p1, p2], updatedAt: "2026-06-10T11:00:00.000Z")
        await CeciliasNotesImporter.shared.importFile(at: url).value
        XCTAssertEqual(notebook(id)?.title, "My own title")
        XCTAssertEqual(pages(of: id).count, 2)
    }

    func test_reimportingAnAlreadyHandledFile_doesNotResurrectDeletedNotebook() async throws {
        let (id, _) = try await importNew(pageIds: [UUID()])
        let original = try write(id: id, action: "create", pageIds: [UUID()], updatedAt: "2026-06-10T10:00:00.123Z")
        for page in pages(of: id, includeTrashed: true) { context.delete(page) }
        context.delete(try XCTUnwrap(notebook(id)))
        try context.save()
        await CeciliasNotesImporter.shared.importFile(at: original).value
        XCTAssertNil(notebook(id), "a permanently deleted notebook must not come back from an old Inbox file")
    }

    func test_agentTimestampsWithMilliseconds_areApplied() async throws {
        let (id, _) = try await importNew(pageIds: [UUID()])
        let created = try XCTUnwrap(notebook(id)).createdAt
        XCTAssertEqual(created.timeIntervalSince1970,
                       ISO8601DateFormatter().date(from: "2026-06-10T09:00:00Z")!.timeIntervalSince1970,
                       accuracy: 1)
    }
}
