import AppKit
import PDFKit
import SwiftData
import XCTest
@testable import CeciliasNotesMac

/// Importing or exporting a long PDF must not make the Mac app hang.
@MainActor
final class LargePDFMacTests: XCTestCase {
    private static let pageCount = 80

    func test_importAndExport_keepTheAppResponsive() async throws {
        let container = try ModelContainer.ceciliasNotesTestContainer()
        let storage = StorageService(container: container)
        let pdf = FileManager.default.temporaryDirectory.appendingPathComponent("mac-large-\(UUID().uuidString).pdf")
        try makePDF(at: pdf)
        var exported: URL?
        defer { for url in [pdf, exported].compactMap({ $0 }) { try? FileManager.default.removeItem(at: url) } }

        var id: UUID?
        let importPause = await longestPause {
            id = await MacImportService.importPDFAsNotebook(from: pdf, subjectId: nil, storage: storage)
        }
        let nb = try XCTUnwrap(storage.fetchAllNotebooks().first { $0.id == id })
        let pages = storage.fetchPages(in: nb)
        XCTAssertEqual(pages.map(\.pageNumber), Array(1...Self.pageCount))

        let exportPause = try await longestPause {
            exported = try await MacExportService.export(notebook: nb, pages: pages, format: .pdf, storage: storage).url
        }
        XCTAssertEqual(exported.flatMap { PDFDocument(url: $0) }?.pageCount, Self.pageCount)

        print("CN-PAUSE mac import \(Int(importPause * 1000)) ms, mac export \(Int(exportPause * 1000)) ms")
        XCTAssertLessThanOrEqual(importPause, 0.25, "import blocked the app")
        XCTAssertLessThanOrEqual(exportPause, 0.25, "export blocked the app")
    }

    private func longestPause(during work: () async throws -> Void) async rethrows -> Double {
        let meter = PauseMeter()
        meter.start()
        try await work()
        return await meter.stop()
    }

    private func makePDF(at url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        let text = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 40)
        for _ in 0..<Self.pageCount {
            ctx.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            (text as NSString).draw(in: CGRect(x: 40, y: 40, width: 530, height: 700),
                                    withAttributes: [.font: NSFont.systemFont(ofSize: 11)])
            NSGraphicsContext.restoreGraphicsState()
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }
}

/// Measures how long the main thread goes without answering.
private final class PauseMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private var longest = 0.0

    func start() {
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                let sent = Date()
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let pause = Date().timeIntervalSince(sent)
                lock.withLock { longest = max(longest, pause) }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    func stop() async -> Double {
        // Let a ping that is still waiting be counted.
        try? await Task.sleep(for: .milliseconds(100))
        return lock.withLock { running = false; return longest }
    }
}
