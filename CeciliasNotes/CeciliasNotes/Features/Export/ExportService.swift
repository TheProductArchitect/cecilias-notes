import SwiftUI
import PDFKit
import PencilKit
import SwiftData
import UIKit

// MARK: - Export types

enum PageRange: Equatable {
    case all
    case current(Int)
    case range(ClosedRange<Int>)   // 1-based page numbers
    /// An explicit, possibly non-contiguous list of 1-based page
    /// numbers ("1-3, 8"). Kept sorted and unique by `parse`.
    case pages([Int])

    func resolve(totalPages: Int) -> [Int] {
        switch self {
        case .all:
            return Array(0..<totalPages)
        case .current(let idx):
            // Same bounds rule as `.range`: the export sheet captures
            // the editor's page index when it opens, and an index that
            // is stale by Export time must yield no pages (-> noPages),
            // not index past the end of `allPages` and trap.
            return (0..<totalPages).contains(idx) ? [idx] : []
        case .range(let r):
            return r.map { $0 - 1 }.filter { $0 >= 0 && $0 < totalPages }
        case .pages(let list):
            return list.map { $0 - 1 }.filter { $0 >= 0 && $0 < totalPages }
        }
    }

    struct ParseError: Error, Equatable {
        let message: String
    }

    /// Parses "1-5, 8, 12" into the pages the user actually asked for.
    /// The old parser collapsed the list to its min…max span, so
    /// "1-3, 8" silently exported pages 4-7 as well.
    static func parse(_ input: String, total: Int) throws -> PageRange {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ParseError(message: "Enter a page range.") }

        var picked = Set<Int>()
        for part in trimmed.components(separatedBy: ",") {
            let p = part.trimmingCharacters(in: .whitespaces)
            if p.isEmpty { continue }   // tolerate "1, 2," while typing
            if p.contains("-") {
                let bounds = p.components(separatedBy: "-")
                guard bounds.count == 2,
                      let lo = Int(bounds[0].trimmingCharacters(in: .whitespaces)),
                      let hi = Int(bounds[1].trimmingCharacters(in: .whitespaces)),
                      lo >= 1, hi <= total, lo <= hi
                else { throw ParseError(message: "Invalid range \"\(p)\". Pages are 1–\(total).") }
                picked.formUnion(lo...hi)
            } else {
                guard let n = Int(p), n >= 1, n <= total
                else { throw ParseError(message: "Page \(p) is out of range (1–\(total)).") }
                picked.insert(n)
            }
        }
        let sorted = picked.sorted()
        guard let lo = sorted.first, let hi = sorted.last else {
            throw ParseError(message: "Enter a page range.")
        }
        return sorted.count == hi - lo + 1 ? .range(lo...hi) : .pages(sorted)
    }
}

enum ExportQuality {
    case standard   // 150 dpi
    case high       // 300 dpi

    var dpi: CGFloat { self == .standard ? 150 : 300 }
    var scale: CGFloat { dpi / 72 }
    var label: String { self == .standard ? "Standard" : "High" }

    func estimatedSizeBytes(pageBounds: CGRect, pageCount: Int) -> Int64 {
        let px = pageBounds.width * scale * pageBounds.height * scale
        return Int64(px * 0.1) * Int64(pageCount)
    }
}

struct ExportOptions {
    var deliveryFormat:        ExportDeliveryFormat = .pdf
    var pageRange:             PageRange       = .all
    var quality:               ExportQuality   = .standard
    var includeTranscriptions: Bool            = false
    var includePageNumbers:    Bool            = true
    var includeCoverPage:      Bool            = true
}

enum ExportDeliveryFormat: String, CaseIterable, Identifiable {
    case pdf
    case markdown

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pdf:       return "PDF"
        case .markdown:  return "Markdown"
        }
    }
}

struct ExportResult {
    var fileURL:       URL
    var fileSizeBytes: Int64
    var pageCount:     Int
    var duration:      TimeInterval
}

// MARK: - ExportService

@MainActor
final class ExportService {

    static let shared = ExportService()

    // MARK: - Main entry point

    func exportNotebook(
        _ notebook: Notebook,
        pages allPages: [Page],
        options: ExportOptions,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ExportResult {
        let start      = Date()
        let indices    = options.pageRange.resolve(totalPages: allPages.count)
        let exportPages = indices.map { allPages[$0] }
        let total      = exportPages.count

        guard total > 0 else { throw ExportError.noPages }

        let outputURL  = try makeOutputURL(for: notebook)

        // Step 10: PDF export quality recovery. If this notebook
        // was derived from an imported PDF (first page carries a
        // full-bleed `PageElement(.pdfPage)`), route through the
        // PDFKit-based path that copies source PDF pages directly
        // and composites annotations on top. Preserves text
        // selectability, embedded fonts, and hyperlinks — the
        // regression from Step 5.5 that this step recovers.
        // Non-PDF-derived notebooks fall through to the
        // rasterise pipeline below, unchanged.
        if PDFDerivedExport.derivationSource(for: notebook) != nil {
            let count = try await PDFDerivedExport.export(
                notebook:  notebook,
                pages:     exportPages,
                options:   options,
                outputURL: outputURL,
                progress:  progress
            )
            let attrs    = try FileManager.default.attributesOfItem(atPath: outputURL.path)
            let fileSize = (attrs[.size] as? Int64) ?? 0
            let duration = Date().timeIntervalSince(start)
            let record = ExportRecord(
                notebookId:    notebook.id,
                notebookTitle: notebook.title,
                fileURL:       outputURL,
                fileSizeBytes: fileSize,
                pageCount:     count,
                exportedAt:    Date()
            )
            await ExportManifest.shared.append(record)
            return ExportResult(
                fileURL:       outputURL,
                fileSizeBytes: fileSize,
                pageCount:     count,
                duration:      duration
            )
        }

        // Drawn step by step, pausing between steps, so a long notebook
        // doesn't freeze the app. (`UIGraphicsPDFRenderer` can only draw
        // the whole document in one go.)
        let coverBounds = exportPages[0].pageSize.pointSize.asCGRect
        guard let consumer = CGDataConsumer(url: outputURL as CFURL),
              let pdf = PDFCanvas(consumer, bounds: coverBounds, info: makePDFInfo(notebook: notebook).documentInfo as CFDictionary)
        else { throw ExportError.pdfWriteFailed }

        do {
            if options.includeCoverPage {
                await pdf.page(coverBounds) { [{ self.drawCoverPage(ctx: $0, notebook: notebook, bounds: coverBounds) }] }
            }
            for (localIdx, page) in exportPages.enumerated() {
                try Task.checkCancellation()
                let label = options.includePageNumbers ? "\(localIdx + 1) / \(total)" : nil
                // Skip a page that sync removed while we paused.
                if page.modelContext != nil {
                    let bounds = page.pageSize.pointSize.asCGRect
                    await pdf.page(bounds, while: { page.modelContext != nil }) {
                        await self.steps(for: page, bounds: bounds, options: options, label: label)
                    }
                }
                progress(Double(localIdx + 1) / Double(total))
            }
        } catch {
            pdf.close()
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
        pdf.close()

        let attrs    = try FileManager.default.attributesOfItem(atPath: outputURL.path)
        let fileSize = (attrs[.size] as? Int64) ?? 0
        let duration = Date().timeIntervalSince(start)

        // Record in manifest
        let record = ExportRecord(
            notebookId:    notebook.id,
            notebookTitle: notebook.title,
            fileURL:       outputURL,
            fileSizeBytes: fileSize,
            pageCount:     total,
            exportedAt:    Date()
        )
        await ExportManifest.shared.append(record)

        return ExportResult(
            fileURL:       outputURL,
            fileSizeBytes: fileSize,
            pageCount:     total,
            duration:      duration
        )
    }

    func exportNotebookMarkdown(
        _ notebook: Notebook,
        pages allPages: [Page],
        options: ExportOptions,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ExportResult {
        let start = Date()
        let indices = options.pageRange.resolve(totalPages: allPages.count)
        let exportPages = indices.map { allPages[$0] }
        guard !exportPages.isEmpty else { throw ExportError.noPages }

        progress(0.5)
        let outputURL = try makeMarkdownOutputURL(for: notebook)
        try NotebookMarkdownExport.write(
            notebook: notebook,
            pages: exportPages,
            storage: StorageService.shared,
            to: outputURL
        )
        progress(1)

        let attrs = try FileManager.default.attributesOfItem(atPath: outputURL.path)
        let fileSize = (attrs[.size] as? Int64) ?? 0
        let duration = Date().timeIntervalSince(start)
        let record = ExportRecord(
            notebookId: notebook.id,
            notebookTitle: notebook.title,
            fileURL: outputURL,
            fileSizeBytes: fileSize,
            pageCount: exportPages.count,
            exportedAt: Date()
        )
        await ExportManifest.shared.append(record)
        return ExportResult(
            fileURL: outputURL,
            fileSizeBytes: fileSize,
            pageCount: exportPages.count,
            duration: duration
        )
    }

    // MARK: - Drawing a page

    typealias Step = (CGContext) -> Void

    /// Everything on a page, back to front. `onPaper` is false for notes
    /// that go over a page of an imported PDF, which is its own paper.
    func steps(
        for page: Page, bounds: CGRect, options: ExportOptions, label: String? = nil, onPaper: Bool = true
    ) async -> [Step] {
        let backing = onPaper ? nil : PDFDerivedExport.fullBleedPDF(forPageId: page.id)?.id
        let ink = await Self.inkImage(for: page, in: bounds, scale: options.quality.scale)
        guard page.modelContext != nil else { return [] }
        var steps: [Step] = onPaper ? [{ self.drawTemplate(page.backgroundTemplate, ctx: $0, bounds: bounds) }] : []
        for element in fetchPageElements(forPageId: page.id, kind: .pdfPage) where element.pdfPageContent?.id != backing {
            guard let content = element.pdfPageContent else { continue }
            let url = content.pdfFileURL, index = content.pageIndex
            guard let source = await PDFDerivedExport.copiedPage(index, of: url) else { continue }
            guard page.modelContext != nil else { return [] }
            steps.append { self.drawPDF(source.value, in: element, ctx: $0, bounds: bounds) }
        }
        steps += fetchPageElements(forPageId: page.id, kind: .image).map { image in
            { self.drawImageElement(image, ctx: $0, bounds: bounds) }
        }
        func add(_ kind: ElementKind, _ draw: @escaping Step) {
            if !fetchPageElements(forPageId: page.id, kind: kind).isEmpty { steps.append(draw) }
        }
        add(.highlight) { self.drawV6Highlights(page, ctx: $0, bounds: bounds) }
        if let ink { steps.append { _ in ink.draw(in: bounds) } }
        add(.shape) { self.drawV6Shapes(page, ctx: $0, bounds: bounds) }
        if !(page.textBlocks ?? []).isEmpty { steps.append { self.drawTextBlocks(page, ctx: $0, bounds: bounds) } }
        add(.text) { self.drawV6TextElements(page, ctx: $0, bounds: bounds) }
        add(.stickyNote) { self.drawV6StickyNotes(page, ctx: $0, bounds: bounds) }
        if options.includeTranscriptions { add(.audio) { self.drawAudioMarkers(page, ctx: $0, bounds: bounds) } }
        if let label { steps.append { self.drawPageNumber(label, ctx: $0, bounds: bounds) } }
        return steps
    }

    /// The page as a picture, for the clipboard.
    func picture(of page: Page) async -> UIImage? {
        let bounds = page.pageSize.pointSize.asCGRect
        let steps = await steps(for: page, bounds: bounds, options: ExportOptions())
        guard page.modelContext != nil else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        return UIGraphicsImageRenderer(size: bounds.size, format: format).image { context in
            steps.forEach { $0(context.cgContext) }
        }
    }

    /// One page as a PDF of its own; nil when there is nothing to draw.
    func pdf(of page: Page, options: ExportOptions, label: String? = nil, onPaper: Bool = true) async -> Data? {
        let bounds = page.pageSize.pointSize.asCGRect
        return await pdf(bounds) { await self.steps(for: page, bounds: bounds, options: options, label: label, onPaper: onPaper) }
    }

    func coverPDF(_ notebook: Notebook, bounds: CGRect) async -> Data? {
        await pdf(bounds) { [{ self.drawCoverPage(ctx: $0, notebook: notebook, bounds: bounds) }] }
    }

    private func pdf(_ bounds: CGRect, _ steps: () async -> [Step]) async -> Data? {
        let steps = await steps(), data = NSMutableData()
        guard !steps.isEmpty, let consumer = CGDataConsumer(data: data), let canvas = PDFCanvas(consumer, bounds: bounds) else { return nil }
        await canvas.page(bounds) { steps }
        canvas.close()
        return data as Data
    }

    /// Turns the page so that `element` is drawn upright in the rectangle
    /// that `draw` is given.
    private func place(_ element: PageElement, _ ctx: CGContext, _ bounds: CGRect, _ draw: (CGRect) -> Void) {
        let size = CGSize(width: element.normalizedWidth * bounds.width, height: element.normalizedHeight * bounds.height)
        ctx.saveGState()
        ctx.translateBy(x: element.normalizedX * bounds.width + size.width / 2, y: element.normalizedY * bounds.height + size.height / 2)
        ctx.rotate(by: element.rotation)
        ctx.translateBy(x: -size.width / 2, y: -size.height / 2)
        draw(CGRect(origin: .zero, size: size))
        ctx.restoreGState()
    }

    private func drawPDF(_ document: PDFDocument, in element: PageElement, ctx: CGContext, bounds: CGRect) {
        guard element.modelContext != nil, let source = document.page(at: 0) else { return }
        place(element, ctx, bounds) { rect in
            let size = PDFDerivedExport.shownSize(source)
            guard size.width > 0, size.height > 0 else { return }
            let scale = min(rect.width / size.width, rect.height / size.height)
            ctx.translateBy(x: rect.midX - size.width * scale / 2, y: rect.midY + size.height * scale / 2)
            ctx.scaleBy(x: scale, y: -scale)
            ctx.setFillColor(UIColor.white.cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))
            source.draw(with: .mediaBox, to: ctx)
        }
    }

    // MARK: - Thumbnail for live preview

    func renderPreviewThumbnail(
        page: Page,
        notebook: Notebook,
        options: ExportOptions,
        size: CGSize
    ) async -> UIImage? {
        guard let data = await pdf(of: page, options: options),
              let pdfPage = PDFDocument(data: data)?.page(at: 0)
        else { return nil }

        let thumb = pdfPage.thumbnail(of: size, for: .trimBox)
        return thumb
    }

    // MARK: - Output URL

    private func makeOutputURL(for notebook: Notebook) throws -> URL {
        let exportsDir = Self.globalExportsDirectory
        try FileManager.default.createDirectory(at: exportsDir, withIntermediateDirectories: true)

        let safeTitle = notebook.title
            .components(separatedBy: .init(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(60)

        let dateStr = ISO8601DateFormatter().string(from: Date()).prefix(10)
        let base    = "\(safeTitle)_\(dateStr)"
        var url     = exportsDir.appendingPathComponent(base + ".pdf")
        var suffix  = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = exportsDir.appendingPathComponent("\(base)_\(suffix).pdf")
            suffix += 1
        }
        return url
    }

    private func makeMarkdownOutputURL(for notebook: Notebook) throws -> URL {
        let exportsDir = Self.globalExportsDirectory
        try FileManager.default.createDirectory(at: exportsDir, withIntermediateDirectories: true)

        let safeTitle = notebook.title
            .components(separatedBy: .init(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(60)

        let dateStr = ISO8601DateFormatter().string(from: Date()).prefix(10)
        let base = "\(safeTitle)_\(dateStr)"
        var url = exportsDir.appendingPathComponent(base + ".md")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = exportsDir.appendingPathComponent("\(base)_\(suffix).md")
            suffix += 1
        }
        return url
    }

    // nonisolated: `ExportRecord.resolvedURL` rebases stale manifest
    // paths against this directory from nonisolated contexts.
    nonisolated static var globalExportsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CeciliasNotes")
            .appendingPathComponent("Exports")
    }

    // MARK: - PDF info

    private func makePDFInfo(notebook: Notebook) -> UIGraphicsPDFRendererFormat {
        let info = UIGraphicsPDFRendererFormat()
        var docInfo: [String: Any] = [
            kCGPDFContextTitle  as String: notebook.title,
            kCGPDFContextAuthor as String: "Cecilia's Notes",
        ]
        if !notebook.tags.isEmpty {
            docInfo[kCGPDFContextKeywords as String] = notebook.tags.joined(separator: ", ")
        }
        info.documentInfo = docInfo
        return info
    }

    // MARK: - Template background (vector)

    private func drawTemplate(_ template: PageTemplate, ctx: CGContext, bounds: CGRect) {
        ctx.setFillColor(UIColor(hex: "#FAFAF8").cgColor)
        ctx.fill(bounds)
        TemplatePatternView(template: template).draw(CGContextPen(context: ctx), size: bounds.size)
    }

    // MARK: - Media attachments

    /// Image bytes for export: in-row `imageData` first (canonical,
    /// CloudKit-synced — a notebook received via `.ceciliabook` or
    /// CloudKit may have no local file cache yet), disk fallback,
    /// crop applied to match the editor. Mirrors the 2026-07-16
    /// `PDFDerivedExport.attachImages` fix — the main export path
    /// had the identical disk-only + uncropped gaps.
    private func exportImage(for content: ImageContent) -> UIImage? {
        let bytes = content.imageData ?? (try? Data(contentsOf: content.fileURL))
        guard let bytes, let raw = SizedImage.load(bytes, maxPixels: SizedImage.stored) else { return nil }
        return ImageDataView.applyCrop(
            to: raw,
            x: content.cropOriginX, y: content.cropOriginY,
            w: content.cropWidth, h: content.cropHeight
        )
    }

    private func drawImageElement(_ element: PageElement, ctx: CGContext, bounds: CGRect) {
        guard element.modelContext != nil,
              let content = element.imageContent,
              let image = exportImage(for: content) else { return }
        place(element, ctx, bounds) { image.draw(in: $0) }
    }

    // MARK: - PencilKit strokes (rasterised)

    /// Render saved ink. Always in light mode, like the page in the
    /// editor: in dark mode PencilKit turns black ink white, which
    /// would vanish on the exported paper.
    nonisolated static func inkImage(_ data: Data, in rect: CGRect, scale: CGFloat) -> UIImage? {
        guard let drawing = try? PKDrawing(data: data) else { return nil }
        var image: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = drawing.image(from: rect, scale: scale)
        }
        return image
    }

    /// Ink for a page, rendered off the main thread.
    static func inkImage(for page: Page, in rect: CGRect, scale: CGFloat) async -> UIImage? {
        guard let data = StorageService.shared.strokeData(for: page) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            inkImage(data, in: rect, scale: scale)
        }.value
    }

    // MARK: - Text blocks (searchable PDF text)

    private func drawTextBlocks(_ page: Page, ctx: CGContext, bounds: CGRect) {
        let blocks = (page.textBlocks ?? [])
            .filter { $0.deletedAt == nil }
            .sorted { $0.zIndex < $1.zIndex }

        for block in blocks {
            guard let data = block.richTextData,
                  let attrStr = try? NSAttributedString(
                      data: data,
                      options: [.documentType: NSAttributedString.DocumentType.rtfd],
                      documentAttributes: nil
                  )
            else { continue }

            let blockW = CGFloat(block.width)  * bounds.width
            let blockH = CGFloat(block.height) * bounds.height
            // PDF Y-axis is bottom-left origin; flip: pdfY = pageH - normY*pageH - blockH
            let pdfX   = CGFloat(block.x) * bounds.width
            let pdfY   = bounds.height - CGFloat(block.y) * bounds.height - blockH
            let rect   = CGRect(x: pdfX, y: pdfY, width: blockW, height: blockH)

            ctx.saveGState()
            // Rotate around block centre
            if block.rotation != 0 {
                let cx = rect.midX, cy = rect.midY
                ctx.translateBy(x: cx, y: cy)
                ctx.rotate(by: CGFloat(block.rotation))
                ctx.translateBy(x: -blockW/2, y: -blockH/2)
                attrStr.draw(with: CGRect(origin: .zero, size: rect.size),
                             options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                             context: nil)
            } else {
                attrStr.draw(with: rect,
                             options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                             context: nil)
            }
            ctx.restoreGState()
        }
    }

    // MARK: - V6 PageElement renderers
    //
    // The original `drawTextBlocks` / `drawMediaAttachments` only
    // covered the legacy V5 surfaces. V6 added typed text via
    // `PageElement(.text)` + `TextContent`, sticky notes via
    // `PageElement(.stickyNote)` + `StickyNoteContent`, shapes
    // via `PageElement(.shape)` + `ShapeContent`, and highlights
    // via `PageElement(.highlight)`. The pre-fix export only saw
    // strokes + images + V5 text blocks; everything the user
    // added through the V6 surfaces silently dropped out of the
    // exported PDF. These helpers walk the missing kinds.

    private func fetchPageElements(forPageId pageId: UUID, kind: ElementKind) -> [PageElement] {
        let descriptor = FetchDescriptor<PageElement>(
            predicate: #Predicate<PageElement> {
                $0.pageId == pageId && $0.deletedAt == nil
            },
            sortBy: [SortDescriptor(\.zIndex), SortDescriptor(\.createdAt)]
        )
        let all = (try? StorageService.shared.context.fetch(descriptor)) ?? []
        return all.filter { $0.kind == kind }
    }

    private func drawV6TextElements(_ page: Page, ctx: CGContext, bounds: CGRect) {
        let elements = fetchPageElements(forPageId: page.id, kind: .text)
        for element in elements {
            guard let content = element.textContent else { continue }
            let attrStr: NSAttributedString
            if let decoded = NoteTextCodec.decode(content.attributedTextData, ink: .black), decoded.string == content.text {
                attrStr = decoded
            } else {
                let font: UIFont
                switch content.size {
                case .heading: font = .systemFont(ofSize: 22, weight: .semibold)
                case .small:   font = .systemFont(ofSize: 12, weight: .regular)
                case .body:    font = .systemFont(ofSize: 16, weight: .regular)
                }
                attrStr = NSAttributedString(
                    string: content.text,
                    attributes: [
                        .font: font,
                        .foregroundColor: UIColor.black
                    ]
                )
            }
            // As wide as the editor shows it, and as tall as it is: the
            // stored height is only a guess until the text has been edited.
            attrStr.draw(
                with: CGRect(x: TextElementView.pageMargin, y: element.normalizedY * bounds.height,
                             width: max(40, bounds.width - 2 * TextElementView.pageMargin), height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
            )
        }
    }

    private func drawV6StickyNotes(_ page: Page, ctx: CGContext, bounds: CGRect) {
        for element in fetchPageElements(forPageId: page.id, kind: .stickyNote) {
            guard let content = element.stickyNoteContent else { continue }
            let palette = Theme.default.stickyNotePalette
            place(element, ctx, bounds) { rect in
                ctx.setFillColor(UIColor(palette[content.colorVariant] ?? palette["yellow"] ?? .yellow).cgColor)
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: min(8, rect.width / 2), cornerHeight: min(8, rect.height / 2), transform: nil))
                ctx.fillPath()
                (content.text as NSString).draw(
                    with: rect.insetBy(dx: 12, dy: 12),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: [.font: UIFont.systemFont(ofSize: 15), .foregroundColor: UIColor(white: 0.15, alpha: 1)],
                    context: nil
                )
            }
        }
    }

    private func drawV6Shapes(_ page: Page, ctx: CGContext, bounds: CGRect) {
        for element in fetchPageElements(forPageId: page.id, kind: .shape) {
            guard let content = element.shapeContent else { continue }
            place(element, ctx, bounds) { rect in
                let path = ShapeKindPath.path(for: content.shapeKind, in: rect).cgPath
                if let hex = content.fillColorHex, !hex.isEmpty {
                    ctx.setFillColor(UIColor(hex: hex).withAlphaComponent(content.fillOpacity).cgColor)
                    ctx.addPath(path)
                    ctx.fillPath()
                }
                // No colour means the page's ink, and the paper here is light.
                ctx.setStrokeColor((content.strokeColorHex.isEmpty ? .black : UIColor(hex: content.strokeColorHex)).cgColor)
                ctx.setLineWidth(max(1, content.strokeWidth > 0 ? content.strokeWidth : 2))
                ctx.addPath(path)
                ctx.strokePath()
            }
        }
    }

    private func drawV6Highlights(_ page: Page, ctx: CGContext, bounds: CGRect) {
        // A highlight is placed on its PDF, wherever that is on the page.
        let sources = fetchPageElements(forPageId: page.id, kind: .pdfPage)
        let palette = Theme.default.highlightPalette
        for element in fetchPageElements(forPageId: page.id, kind: .highlight) {
            guard let content = element.highlightContent,
                  let source = sources.first(where: { $0.pdfPageContent?.id == content.pdfPageContentId }) else { continue }
            let rect = CGRect(
                x:      (source.normalizedX + content.rectOriginX * source.normalizedWidth)  * bounds.width,
                y:      (source.normalizedY + content.rectOriginY * source.normalizedHeight) * bounds.height,
                width:  content.rectWidth  * source.normalizedWidth  * bounds.width,
                height: content.rectHeight * source.normalizedHeight * bounds.height
            )
            let colour = UIColor(palette[content.colorVariant] ?? palette["yellow"] ?? .yellow)
            let line = CGRect(x: rect.minX, y: rect.maxY - 1.5, width: rect.width, height: 1.5)
            switch content.style {
            case .highlight:     ctx.setFillColor(colour.withAlphaComponent(0.4).cgColor); ctx.fill(rect)
            case .underline:     ctx.setFillColor(colour.cgColor); ctx.fill(line)
            case .strikethrough: ctx.setFillColor(colour.cgColor); ctx.fill(line.offsetBy(dx: 0, dy: 0.75 - rect.height / 2))
            }
        }
    }

    // MARK: - Audio markers

    private func drawAudioMarkers(_ page: Page, ctx: CGContext, bounds: CGRect) {
        // Step 5: read V6 `PageElement(.audio)` rows. Geometry is
        // the strip's normalised rect (audio elements are 50pt
        // tall strips, not pins). Renders a small waveform icon at
        // the top-left of each strip rect + transcript footnote.
        let elements = StorageService.shared.fetchAudioElements(forPageId: page.id)
        guard !elements.isEmpty else { return }

        for element in elements {
            let stripX = CGFloat(element.normalizedX) * bounds.width
            let stripY = CGFloat(element.normalizedY) * bounds.height
            let pinSize: CGFloat = 16

            let config = UIImage.SymbolConfiguration(pointSize: pinSize, weight: .medium)
            if let mic = UIImage(systemName: "waveform", withConfiguration: config)?
                .withTintColor(UIColor(Theme.default.accent), renderingMode: .alwaysOriginal) {
                mic.draw(at: CGPoint(x: stripX, y: stripY))
            }

            let transcript = element.audioContent?.transcript ?? ""
            guard !transcript.isEmpty else { continue }

            let footnoteY = stripY + pinSize + 4
            let ruleRect  = CGRect(x: 0, y: footnoteY, width: bounds.width, height: 0.5)
            ctx.setFillColor(UIColor(Theme.default.foregroundSubtle).withAlphaComponent(0.3).cgColor)
            ctx.fill(ruleRect)

            let attrs: [NSAttributedString.Key: Any] = [
                .font:            UIFont.ceciliasNotesCaption,
                .foregroundColor: UIColor(Theme.default.foregroundMuted),
            ]
            let textRect = CGRect(x: 8, y: footnoteY + 4, width: bounds.width - 16, height: 60)
            (transcript as NSString).draw(in: textRect, withAttributes: attrs)
        }
    }

    // MARK: - Page number

    private func drawPageNumber(_ label: String, ctx: CGContext, bounds: CGRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font:            UIFont.ceciliasNotesCaption,
            .foregroundColor: UIColor(Theme.default.foregroundMuted),
        ]
        let size   = (label as NSString).size(withAttributes: attrs)
        let x      = (bounds.width - size.width) / 2
        let y      = bounds.height - 16 - size.height
        (label as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
    }

    // MARK: - Cover page

    private func drawCoverPage(ctx: CGContext, notebook: Notebook, bounds: CGRect) {
        let tone = notebook.coverTone, ink = UIColor(tone.textColor)
        ctx.setFillColor(UIColor(tone.background).cgColor)
        ctx.fill(bounds)
        drawCoverTexture(ctx: ctx, bounds: bounds, ink: ink)

        func text(_ words: String, _ font: UIFont, _ opacity: CGFloat) -> NSAttributedString {
            let centred = NSMutableParagraphStyle()
            centred.alignment = .center
            return NSAttributedString(string: words, attributes: [
                .font: font, .foregroundColor: ink.withAlphaComponent(opacity), .paragraphStyle: centred,
            ])
        }
        let column = bounds.insetBy(dx: bounds.width * 0.1, dy: bounds.height * 0.2)
        let wrapped: NSStringDrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        let title = text(notebook.title, .ceciliasNotesDisplay, 1)
        let height = min(ceil(title.boundingRect(with: column.size, options: wrapped, context: nil).height), column.height)
        let titleRect = CGRect(x: column.minX, y: bounds.midY - 20 - height / 2, width: column.width, height: height)
        title.draw(with: titleRect, options: wrapped, context: nil)

        let date = text(Self.coverDateString(), .ceciliasNotesFootnote, 0.55)
        date.draw(at: CGPoint(x: bounds.midX - date.size().width / 2, y: titleRect.maxY + 14))

        let mark = text("Cecilia's Notes", .ceciliasNotesCaption, 0.4)
        mark.draw(at: CGPoint(x: bounds.maxX - mark.size().width - 16, y: bounds.maxY - mark.size().height - 16))
    }

    private func drawCoverTexture(ctx: CGContext, bounds: CGRect, ink: UIColor) {
        ctx.setStrokeColor(ink.withAlphaComponent(0.08).cgColor)
        ctx.setLineWidth(1)
        // Diagonal hatching matching CoverTextureCanvas
        let step: CGFloat = 24
        var x: CGFloat = -bounds.height
        while x < bounds.width + bounds.height {
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x + bounds.height, y: bounds.height))
            x += step
        }
        ctx.strokePath()
    }

    private static func coverDateString() -> String {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .none
        return f.string(from: Date())
    }
}

// MARK: - Helpers

/// A PDF being written, drawn from the top left like the screen.
@MainActor
private final class PDFCanvas {
    private let pdf: CGContext
    private let pacer = WorkPacer()

    init?(_ consumer: CGDataConsumer, bounds: CGRect, info: CFDictionary? = nil) {
        var box = bounds
        guard let pdf = CGContext(consumer: consumer, mediaBox: &box, info) else { return nil }
        self.pdf = pdf
    }

    func page(_ bounds: CGRect, while alive: () -> Bool = { true }, _ steps: () async -> [ExportService.Step]) async {
        let steps = await steps()
        var box = bounds
        let media = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
        pdf.beginPDFPage([kCGPDFContextMediaBox: media] as CFDictionary)
        pdf.translateBy(x: 0, y: bounds.height)
        pdf.scaleBy(x: 1, y: -1)
        for step in steps where alive() {
            autoreleasepool {
                UIGraphicsPushContext(pdf)
                step(pdf)
                UIGraphicsPopContext()
            }
            await pacer.breathe()
        }
        pdf.endPDFPage()
    }

    func close() { pdf.closePDF() }
}

private extension CGSize {
    var asCGRect: CGRect { CGRect(origin: .zero, size: self) }
}

// MARK: - ExportError

enum ExportError: Error, LocalizedError {
    case noPages
    case writeFailed(Error)
    case pdfNotFound
    case pdfWriteFailed

    var errorDescription: String? {
        switch self {
        case .noPages:            return "No pages to export."
        case .writeFailed(let e): return "Export failed: \(e.localizedDescription)"
        case .pdfNotFound:        return "Couldn't find the source PDF for this notebook."
        case .pdfWriteFailed:     return "Couldn't write the annotated PDF."
        }
    }
}

