import XCTest
import SwiftData
@testable import CeciliasNotes

/// The app half of `Scripts/mcp-e2e.sh`: the real `cecilias-notes-mcp`
/// server writes into a shared folder, this test plays the running app
/// (real importer, real exporter output). Opt-in: skipped unless the
/// script created the folder.
@MainActor
final class MCPServerRoundTripTests: XCTestCase {

    private let root = URL(fileURLWithPath: "/tmp/cn-mcp-e2e")
    private var context: ModelContext { StorageService.shared.context }

    private func notebook(_ id: UUID) throws -> Notebook {
        try XCTUnwrap(context.fetch(FetchDescriptor<Notebook>(predicate: #Predicate { $0.id == id })).first)
    }

    private func wait(for name: String) async throws -> Data {
        let url = root.appendingPathComponent(name)
        for _ in 0..<150 {
            if let data = try? Data(contentsOf: url) { return data }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("server side never wrote \(name)")
        throw CancellationError()
    }

    private func signal(_ name: String, _ data: Data = Data("ok".utf8)) throws {
        try data.write(to: root.appendingPathComponent(name), options: .atomic)
    }

    private func inboxFile(_ id: UUID) throws -> URL {
        let inbox = root.appendingPathComponent("container/Inbox")
        let files = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
        // New notebooks are named after their title, appends after the id.
        return try XCTUnwrap(files.first { url in
            guard url.pathExtension == "inkbook", let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            return (json["id"] as? String)?.lowercased() == id.uuidString.lowercased()
        }, "server should have queued a file")
    }

    private func mirror(_ id: UUID) throws {
        let dir = root.appendingPathComponent("container/MCP/notebooks")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = CeciliasNotesExporter.shared.testOnlyBuildFile(for: try notebook(id))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(file).write(to: dir.appendingPathComponent("\(id.uuidString).inkbook"), options: .atomic)
    }

    func test_serverAndAppRoundTrip() async throws {
        guard FileManager.default.fileExists(atPath: root.path) else {
            throw XCTSkip("run Scripts/mcp-e2e.sh")
        }
        // 1. The server created a notebook with every block type.
        let created = try await wait(for: "1-created")
        let id = try XCTUnwrap(UUID(uuidString: String(decoding: created, as: UTF8.self)))
        let first = try inboxFile(id)
        await CeciliasNotesImporter.shared.importFile(at: first).value
        let nb = try notebook(id)
        defer { context.delete(nb); try? context.save() }
        XCTAssertEqual(nb.title, "Server notebook")
        let imported = StorageService.shared.fetchPages(in: nb)
        XCTAssertEqual(imported.count, 2)
        try FileManager.default.removeItem(at: first)

        // 2. The person renames it and draws on page 1.
        nb.title = "Renamed by hand"
        nb.updatedAt = Date()
        let ink = PageElement(
            pageId: imported[0].id, notebookId: id, kind: .stroke,
            normalizedX: 0, normalizedY: 0, normalizedWidth: 1, normalizedHeight: 1, zIndex: 0)
        ink.strokeContent = StrokeContent(
            strokeData: Data([1, 2, 3]), toolKind: "pen", colorHex: "#000000", widthBase: 2, opacity: 1)
        context.insert(ink)
        try context.save()
        let inkId = ink.id
        try mirror(id)
        try signal("2-mirrored")

        // 3. The server read that back and appended a page.
        _ = try await wait(for: "3-appended")
        let second = try inboxFile(id)
        await CeciliasNotesImporter.shared.importFile(at: second).value
        XCTAssertEqual(StorageService.shared.fetchPages(in: nb).count, 3, "appended page arrives")
        XCTAssertEqual(nb.title, "Renamed by hand", "append must not undo a rename")
        let inkLeft = try context.fetchCount(FetchDescriptor<PageElement>(predicate: #Predicate { $0.id == inkId }))
        XCTAssertEqual(inkLeft, 1, "append must not erase drawings")
        try FileManager.default.removeItem(at: second)
        try mirror(id)
        try signal("4-mirrored")
        _ = try await wait(for: "5-done")
    }
}
