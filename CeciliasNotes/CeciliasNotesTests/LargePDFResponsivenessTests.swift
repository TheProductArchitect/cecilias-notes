import PDFKit
import PencilKit
import SwiftData
import UIKit
import XCTest
@testable import CeciliasNotes

/// Importing or exporting a long PDF must not block the screen: the main
/// thread may never be busy for more than a quarter of a second at once.
@MainActor
final class LargePDFResponsivenessTests: XCTestCase {

    private static let pageCount = 120
    private static let longestAllowedPause = 0.25

    private var storage: StorageService { .shared }
    private var files: [URL] = []

    override func tearDown() async throws {
        files.forEach { try? FileManager.default.removeItem(at: $0) }
        files = []
        for nb in storage.fetchAllNotebooks() where nb.title.hasPrefix("large-pdf") {
            try? storage.deleteNotebook(nb)
        }
        try await super.tearDown()
    }

    // MARK: Tests

    func test_libraryImport_keepsTheScreenResponsive() async throws {
        let pdf = try makePDF()
        let library = LibraryViewModel()
        library.createSubject()
        try await assertResponsive("library import") { await library.importPDFs(at: [pdf]) }
        try checkImported(pdf)
    }

    func test_pageImport_keepsTheScreenResponsive() async throws {
        let pdf = try makePDF()
        try await assertResponsive("page import") {
            _ = await PDFReferenceImporter.importPagesFromLibrary(
                from: pdf, pageIndices: Array(0..<Self.pageCount), destination: .newNotebook(subjectId: nil))
        }
        try checkImported(pdf)
    }

    func test_export_keepsTheScreenResponsive() async throws {
        let nb = try storage.createNotebook(
            title: "large-pdf-export", subjectId: nil, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .dotGrid5)
        for _ in 1..<Self.pageCount { _ = try storage.createPage(in: nb, after: nil) }
        let pages = storage.fetchPages(in: nb)
        let ink = makeDrawing()
        for page in pages { try storage.updatePageStrokes(page, drawing: ink) }
        try await exportAndCheck(nb, "export")
    }

    func test_exportOfImportedPDF_keepsTheScreenResponsive() async throws {
        let pdf = try makePDF()
        let id = await PDFReferenceImporter.importPagesFromLibrary(
            from: pdf, pageIndices: Array(0..<Self.pageCount), destination: .newNotebook(subjectId: nil))
        let nb = try XCTUnwrap(storage.fetchAllNotebooks().first { $0.id == id })
        let ink = makeDrawing()
        for page in storage.fetchPages(in: nb) { try storage.updatePageStrokes(page, drawing: ink) }
        try await exportAndCheck(nb, "export of imported PDF")
    }

    /// Black ink must stay black, and the page upright, when the device
    /// is in dark mode.
    func test_exportInDarkMode_keepsInkDarkAndUpright() async throws {
        let nb = try storage.createNotebook(
            title: "large-pdf-dark", subjectId: nil, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        let page = try XCTUnwrap(storage.fetchPages(in: nb).first)
        // Ink near the top only.
        try storage.updatePageStrokes(page, drawing: PKDrawing(strokes: Array(makeDrawing().strokes.prefix(4))))
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first
        window?.overrideUserInterfaceStyle = .dark
        defer { window?.overrideUserInterfaceStyle = .unspecified }
        UITraitCollection.current = UITraitCollection(userInterfaceStyle: .dark)

        var options = ExportOptions()
        options.includeCoverPage = false
        options.includePageNumbers = false
        let result = try await ExportService.shared.exportNotebook(
            nb, pages: [page], options: options, progress: { _ in })
        files.append(result.fileURL)
        let pdfPage = try XCTUnwrap(PDFDocument(url: result.fileURL)?.page(at: 0))
        let image = pdfPage.thumbnail(of: CGSize(width: 420, height: 594), for: .mediaBox)
        XCTAssertGreaterThan(darkPixels(image, top: true), 200, "ink is dark, at the top")
        XCTAssertEqual(darkPixels(image, top: false), 0, "nothing in the bottom half")
    }

    private func darkPixels(_ image: UIImage, top: Bool) -> Int {
        guard let cg = image.cgImage else { return -1 }
        let w = cg.width, h = cg.height
        var bytes = [UInt8](repeating: 255, count: w * h)
        let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
        ctx?.setFillColor(gray: 1, alpha: 1)
        ctx?.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let half = w * (h / 2)
        return (top ? bytes[..<half] : bytes[half...]).filter { $0 < 90 }.count
    }

    // MARK: Helpers

    private func exportAndCheck(_ nb: Notebook, _ what: String) async throws {
        var options = ExportOptions()
        options.includeCoverPage = false
        let pages = storage.fetchPages(in: nb)
        var result: ExportResult?
        try await assertResponsive(what) {
            result = try await ExportService.shared.exportNotebook(nb, pages: pages, options: options, progress: { _ in })
        }
        let url = try XCTUnwrap(result).fileURL
        files.append(url)
        XCTAssertEqual(PDFDocument(url: url)?.pageCount, Self.pageCount)
    }

    private func checkImported(_ pdf: URL) throws {
        let title = pdf.deletingPathExtension().lastPathComponent
        // The library importer turns dashes into spaces.
        let nb = try XCTUnwrap(storage.fetchAllNotebooks().first {
            $0.title.replacingOccurrences(of: " ", with: "-") == title
        })
        let pages = storage.fetchPages(in: nb)
        XCTAssertEqual(pages.map(\.pageNumber), Array(1...Self.pageCount))
        XCTAssertEqual(nb.totalPageCount, Self.pageCount)
        XCTAssertEqual(pages.compactMap { PDFDerivedExport.fullBleedPDF(forPageId: $0.id)?.pageIndex },
                       Array(0..<Self.pageCount), "PDF pages in order")
        try? storage.deleteNotebook(nb)
    }

    private func assertResponsive(_ what: String, _ work: () async throws -> Void) async throws {
        // Let earlier work settle so only `work` is measured.
        try await Task.sleep(for: .seconds(1))
        let meter = PauseMeter()
        let started = Date()
        meter.start()
        try await work()
        let longest = await meter.stop()
        print("CN-PAUSE \(what): longest \(Int(longest * 1000)) ms, total \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        XCTAssertLessThanOrEqual(longest, Self.longestAllowedPause, "\(what) blocked the screen")
    }

    /// Text on every page, plus a few pages with a noisy photo so the
    /// file is large.
    private func makePDF() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("large-pdf-\(UUID().uuidString.prefix(8)).pdf")
        files.append(url)
        let text = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 60)
        try UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).writePDF(to: url) { ctx in
            for i in 0..<Self.pageCount {
                ctx.beginPage()
                (text as NSString).draw(in: CGRect(x: 40, y: 40, width: 530, height: 700),
                                        withAttributes: [.font: UIFont.systemFont(ofSize: 11)])
                if i % 20 == 0 { Self.noise(side: 1400).draw(in: CGRect(x: 100, y: 400, width: 300, height: 300)) }
            }
        }
        return url
    }

    private static func noise(side: Int) -> UIImage {
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for i in bytes.indices where i % 4 != 3 { bytes[i] = UInt8.random(in: 0...255) }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return UIImage(cgImage: CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!)
    }

    private func makeDrawing() -> PKDrawing {
        PKDrawing(strokes: (0..<25).map { (row: Int) -> PKStroke in
            let points = (0..<60).map { (i: Int) -> PKStrokePoint in
                let x: CGFloat = 60 + CGFloat(i) * 9
                let y: CGFloat = 60 + CGFloat(row * 32) + CGFloat((i % 5) * 3)
                return PKStrokePoint(location: CGPoint(x: x, y: y),
                              timeOffset: Double(i) * 0.01, size: CGSize(width: 3, height: 3),
                              opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.pen, color: .black),
                            path: PKStrokePath(controlPoints: points, creationDate: Date()))
        })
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
