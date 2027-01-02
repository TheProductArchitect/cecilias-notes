import Foundation
import PDFKit
import SwiftData
import UIKit

/// Exports a notebook made from a PDF. Each page is the original PDF page,
/// so its text, fonts and links survive, with the notes laid on top the
/// way `ExportService` draws them. Pages without a PDF are drawn whole.
@MainActor
enum PDFDerivedExport {

    /// The document a notebook was made from: the one filling its first page.
    static func derivationSource(
        for notebook: Notebook,
        context: ModelContext? = nil
    ) -> UUID? {
        let pages = (notebook.pages ?? [])
            .filter { $0.deletedAt == nil }
            .sorted { $0.pageNumber < $1.pageNumber }
        guard let first = pages.first else { return nil }
        return fullBleedPDF(forPageId: first.id, context: context)?.pdfDocumentId
    }

    /// The PDF that fills a page, as the importer places it. A PDF put on
    /// a page among other notes, or moved, doesn't count.
    static func fullBleedPDF(
        forPageId pageId: UUID,
        context: ModelContext? = nil
    ) -> PDFPageContent? {
        let context = context ?? StorageService.shared.context
        let pid = pageId
        let descriptor = FetchDescriptor<PageElement>(
            predicate: #Predicate<PageElement> {
                $0.pageId == pid && $0.deletedAt == nil
            }
        )
        return ((try? context.fetch(descriptor)) ?? []).first {
            $0.kind == .pdfPage && $0.zIndex == 0 && $0.rotation == 0
            && $0.normalizedX == 0 && $0.normalizedY == 0
            && $0.normalizedWidth == 1 && $0.normalizedHeight == 1
        }?.pdfPageContent
    }

    static func export(
        notebook: Notebook,
        pages: [Page],
        options: ExportOptions,
        outputURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Int {
        let outDoc = PDFDocument()
        let pacer = WorkPacer()
        let service = ExportService.shared
        func add(_ page: PDFPage) { outDoc.insert(page, at: outDoc.pageCount) }
        func add(_ data: Data?) {
            if let data, let page = PDFDocument(data: data)?.page(at: 0) { add(page) }
        }

        if options.includeCoverPage, let first = pages.first {
            add(await service.coverPDF(notebook, bounds: CGRect(origin: .zero, size: first.pageSize.pointSize)))
        }
        for (i, page) in pages.enumerated() {
            try Task.checkCancellation()
            await pacer.breathe()
            // Skip a page that sync removed while we paused.
            guard page.modelContext != nil else { continue }
            let label = options.includePageNumbers ? "\(i + 1) / \(pages.count)" : nil
            var copy: PDFPage?
            if let backing = fullBleedPDF(forPageId: page.id) {
                copy = await copiedPage(backing.pageIndex, of: backing.pdfFileURL)?.value.page(at: 0)
                guard page.modelContext != nil else { continue }
            }
            if let copy {
                let size = page.pageSize.pointSize
                if let notes = await service.pdf(of: page, options: options, label: label, onPaper: false) {
                    lay(notes, pageSize: size, on: copy)
                }
                add(copy)
            } else {
                add(await service.pdf(of: page, options: options, label: label))
            }
            progress(Double(i + 1) / Double(pages.count))
        }
        sources = [:]

        // Writing draws every annotation, the slowest part of all.
        let finished = Handoff(outDoc)
        let written = await Task.detached(priority: .userInitiated) {
            finished.value.write(to: outputURL)
        }.value
        guard written else { throw ExportError.pdfWriteFailed }
        return outDoc.pageCount - (options.includeCoverPage ? 1 : 0)
    }

    // MARK: - Source pages

    private static var sources: [URL: Handoff<PDFDocument>] = [:]

    /// A copy of one page, as a document of its own.
    static func copiedPage(_ index: Int, of url: URL) async -> Handoff<PDFDocument>? {
        if sources[url] == nil { sources[url] = await open(url) }
        guard let source = sources[url] else { return nil }
        return await Task.detached(priority: .userInitiated) {
            guard (0..<source.value.pageCount).contains(index),
                  let data = source.value.page(at: index)?.dataRepresentation,
                  let copy = PDFDocument(data: data)
            else { return nil }
            return Handoff(copy)
        }.value
    }

    private nonisolated static func open(_ url: URL) async -> Handoff<PDFDocument>? {
        await Task.detached(priority: .userInitiated) {
            PDFDocument(url: url).map { Handoff($0) }
        }.value
    }

    // MARK: - Notes on top

    /// A page's size the way it is shown, turned if the PDF says so.
    static func shownSize(_ page: PDFPage) -> CGSize {
        let size = page.bounds(for: .mediaBox).size
        return page.rotation % 180 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    /// Lays a page of notes over the PDF page it was written on. The
    /// editor fits the PDF inside the notebook page, so the two can have
    /// different shapes; the exported page grows to keep notes written
    /// beside the PDF.
    private static func lay(_ notes: Data, pageSize: CGSize, on page: PDFPage) {
        guard let provider = CGDataProvider(data: notes as CFData),
              let notes = CGPDFDocument(provider)?.page(at: 1) else { return }
        let media = page.bounds(for: .mediaBox), shown = shownSize(page)
        guard shown.width > 0, shown.height > 0 else { return }
        let scale = min(pageSize.width / shown.width, pageSize.height / shown.height)
        var toPDF = CGAffineTransform(
            translationX: -(pageSize.width - shown.width * scale) / 2,
            y: -(pageSize.height - shown.height * scale) / 2
        ).concatenating(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        // From the page as shown to the page as stored.
        switch ((page.rotation % 360) + 360) % 360 {
        case 90:  toPDF = toPDF.concatenating(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: media.width, ty: 0))
        case 180: toPDF = toPDF.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: media.width, ty: media.height))
        case 270: toPDF = toPDF.concatenating(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: media.height))
        default:  break
        }
        toPDF = toPDF.concatenating(CGAffineTransform(translationX: media.minX, y: media.minY))
        let whole = CGRect(origin: .zero, size: pageSize).applying(toPDF)
        if whole.width > media.width * 1.01 || whole.height > media.height * 1.01 {
            page.setBounds(whole, for: .mediaBox)
            page.setBounds(whole, for: .cropBox)
        }
        // Saving moves the page so that its corner is at zero. It moves an
        // annotation's bounds along, but not what is drawn in them.
        let corner = CGAffineTransform(translationX: -whole.minX, y: -whole.minY)
        page.addAnnotation(NotesAnnotation(bounds: whole, notes: notes, transform: toPDF.concatenating(corner)))
    }
}

/// Draws a page of notes as it is, so lines and letters stay sharp.
private final class NotesAnnotation: PDFAnnotation {
    private nonisolated let notes: Handoff<CGPDFPage>
    private nonisolated let transform: CGAffineTransform

    nonisolated init(bounds: CGRect, notes: CGPDFPage, transform: CGAffineTransform) {
        self.notes = Handoff(notes)
        self.transform = transform
        super.init(bounds: bounds, forType: .stamp, withProperties: nil)
    }

    nonisolated override init(bounds: CGRect, forType annotationType: PDFAnnotationSubtype, withProperties properties: [AnyHashable: Any]?) {
        fatalError("NotesAnnotation requires init(bounds:notes:transform:)")
    }

    @available(*, unavailable)
    nonisolated required init?(coder: NSCoder) {
        fatalError("NotesAnnotation does not support coder")
    }

    nonisolated override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        context.concatenate(transform)
        context.drawPDFPage(notes.value)
        context.restoreGState()
    }
}
