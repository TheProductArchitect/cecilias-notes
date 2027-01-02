import SwiftData
import XCTest
@testable import CeciliasNotes

/// USER_FLOWS coverage: editor_text.edit / editor_audio.delete_recording.
/// Edits are read back through a FRESH ModelContext, so the test proves
/// the change reached the store, not just the in-memory object.
@MainActor
final class ElementEditFlowTests: XCTestCase {

    var storage: StorageService!
    var container: ModelContainer!
    private var files: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer.ceciliasNotesTestContainer()
        storage = StorageService(container: container)
    }

    override func tearDown() async throws {
        files.forEach { try? FileManager.default.removeItem(at: $0) }
        files = []
        storage = nil
        container = nil
        try await super.tearDown()
    }

    private func page() throws -> Page {
        let nb = try storage.createNotebook(
            title: "Edits", subjectId: nil, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        return try XCTUnwrap(storage.fetchPages(in: nb).first)
    }

    private func element(_ kind: ElementKind, on page: Page) -> PageElement {
        PageElement(pageId: page.id, notebookId: page.notebookId, kind: kind,
                    normalizedX: 0.1, normalizedY: 0.1, normalizedWidth: 0.5, normalizedHeight: 0.2)
    }

    private func reread(_ id: UUID) throws -> PageElement {
        let fresh = ModelContext(container)
        return try XCTUnwrap(try fresh.fetch(FetchDescriptor<PageElement>(
            predicate: #Predicate { $0.id == id })).first, "element should be in the store")
    }

    func test_textEdit_isSaved() throws {
        let p = try page()
        let el = element(.text, on: p)
        el.textContent = TextContent(text: "first draft", source: .typed, size: .body)
        storage.context.insert(el)
        try storage.context.save()

        el.textContent?.text = "final wording"
        el.normalizedX = 0.4
        try storage.context.save()

        let stored = try reread(el.id)
        XCTAssertEqual(stored.textContent?.text, "final wording")
        XCTAssertEqual(stored.normalizedX, 0.4, accuracy: 1e-9, "move is saved too")
    }

    func test_permanentlyDeleteAudio_removesRecordingFromDisk() throws {
        let p = try page()
        let id = UUID()
        let el = element(.audio, on: p)
        let content = AudioContent(id: id, filename: "\(id.uuidString).m4a", durationSeconds: 3)
        el.audioContent = content
        storage.context.insert(el)
        try storage.context.save()
        try FileManager.default.createDirectory(
            at: content.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64).write(to: content.fileURL)
        files.append(content.fileURL)

        let file = content.fileURL

        el.deletedAt = Date()
        try storage.context.save()
        let trash = TrashService(storage: storage)
        try trash.permanentlyDelete(try XCTUnwrap(trash.fetchAll().first { $0.id == el.id }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path),
                       "recording must not be left behind on disk")
    }
}
