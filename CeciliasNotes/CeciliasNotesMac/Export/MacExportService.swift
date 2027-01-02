import PDFKit
import SwiftData
import SwiftUI
import AppKit

enum MacExportFormat: String, CaseIterable, Equatable {
    case pdf
    case images
    case markdown

    var label: String {
        switch self {
        case .pdf:       return "PDF"
        case .images:    return "Images (PNG)"
        case .markdown:  return "Markdown"
        }
    }
}

@MainActor
enum MacExportService {
    static func export(
        notebook: Notebook,
        pages: [Page],
        format: MacExportFormat,
        storage: StorageService
    ) async throws -> MacExportResult {
        let url: URL
        switch format {
        case .pdf:
            url = try await exportPDF(notebook: notebook, pages: pages, storage: storage)
        case .images:
            url = try await exportImages(notebook: notebook, pages: pages, storage: storage)
        case .markdown:
            url = try exportMarkdown(notebook: notebook, pages: pages, storage: storage)
        }

        let size = Self.fileSize(at: url)
        let result = MacExportResult(
            url: url,
            format: format,
            pageCount: pages.count,
            fileSizeBytes: size,
            notebookId: notebook.id,
            notebookTitle: notebook.title,
            exportedAt: Date()
        )
        await ExportManifest.shared.append(result.exportRecord)
        return result
    }

    private static func exportPDF(
        notebook: Notebook,
        pages: [Page],
        storage: StorageService
    ) async throws -> URL {
        let pdf = PDFDocument()
        let pacer = WorkPacer()
        for page in pages {
            try Task.checkCancellation()
            await pacer.breathe()
            guard page.modelContext != nil,
                  let image = await renderPage(page, notebook: notebook, storage: storage, scale: 2),
                  let pdfPage = PDFPage(image: image) else { continue }
            pdf.insert(pdfPage, at: pdf.pageCount)
        }
        guard pdf.pageCount > 0 else { throw MacExportError.noPages }
        let url = try uniqueOutputURL(notebook: notebook, extension: "pdf", isDirectory: false)
        let finished = Handoff(pdf)
        let written = await Task.detached(priority: .userInitiated) { finished.value.write(to: url) }.value
        guard written else { throw CocoaError(.fileWriteUnknown) }
        return url
    }

    private static func exportImages(
        notebook: Notebook,
        pages: [Page],
        storage: StorageService
    ) async throws -> URL {
        let folder = try uniqueOutputURL(notebook: notebook, extension: "png", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, page) in pages.enumerated() {
            try Task.checkCancellation()
            guard page.modelContext != nil,
                  let image = await renderPage(page, notebook: notebook, storage: storage, scale: 2) else { continue }
            let rendered = Handoff(image)
            let file = folder.appendingPathComponent(String(format: "page-%03d.png", index + 1))
            try await Task.detached(priority: .userInitiated) {
                guard let tiff = rendered.value.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
                else { return }
                try png.write(to: file)
            }.value
        }
        return folder
    }

    private static func exportMarkdown(
        notebook: Notebook,
        pages: [Page],
        storage: StorageService
    ) throws -> URL {
        let url = try uniqueOutputURL(notebook: notebook, extension: "md", isDirectory: false)
        try NotebookMarkdownExport.write(
            notebook: notebook,
            pages: pages,
            storage: storage,
            to: url
        )
        return url
    }

    static func renderPage(
        _ page: Page,
        notebook: Notebook,
        storage: StorageService,
        scale: CGFloat
    ) async -> NSImage? {
        let pid = page.id
        let descriptor = FetchDescriptor<PageElement>(
            predicate: #Predicate { $0.pageId == pid && $0.deletedAt == nil },
            sortBy: [
                SortDescriptor(\.normalizedY),
                SortDescriptor(\.normalizedX),
                SortDescriptor(\.zIndex),
            ]
        )
        let elements = (try? storage.context.fetch(descriptor)) ?? []
        var pdfPages: [UUID: NSImage] = [:]
        for element in elements where element.kind == .pdfPage {
            guard let content = element.pdfPageContent else { continue }
            pdfPages[element.id] = await MacPDFRenderer.renderPage(url: content.pdfFileURL, pageIndex: content.pageIndex, scale: 2)
                ?? content.previewImageURL.flatMap { NSImage(contentsOf: $0) }
        }
        let renderer = ImageRenderer(content: MacDocExportPageView(
            page: page, elements: elements, ink: storage.strokeData(for: page), pdfPages: pdfPages
        ))
        renderer.scale = scale
        return renderer.nsImage
    }

    private static func uniqueOutputURL(
        notebook: Notebook,
        extension ext: String,
        isDirectory: Bool
    ) throws -> URL {
        let exportsDir = StorageService.globalExportsDirectory
        try FileManager.default.createDirectory(at: exportsDir, withIntermediateDirectories: true)

        let safeTitle = notebook.title
            .components(separatedBy: .init(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(60)
        let baseName = safeTitle.isEmpty ? "Notebook" : String(safeTitle)
        let dateStr = String(ISO8601DateFormatter().string(from: Date()).prefix(10))

        if isDirectory {
            var folder = exportsDir.appendingPathComponent("\(baseName)_\(dateStr)-pages", isDirectory: true)
            var suffix = 2
            while FileManager.default.fileExists(atPath: folder.path) {
                folder = exportsDir.appendingPathComponent("\(baseName)_\(dateStr)-pages-\(suffix)", isDirectory: true)
                suffix += 1
            }
            return folder
        }

        var url = exportsDir.appendingPathComponent("\(baseName)_\(dateStr).\(ext)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = exportsDir.appendingPathComponent("\(baseName)_\(dateStr)_\(suffix).\(ext)")
            suffix += 1
        }
        return url
    }

    static func fileSize(at url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        if values.isDirectory == true {
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return 0 }
            return contents.reduce(Int64(0)) { partial, item in
                let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                return partial + size
            }
        }
        return Int64(values.fileSize ?? 0)
    }
}

enum MacExportError: LocalizedError {
    case noPages
    var errorDescription: String? {
        switch self {
        case .noPages: return "This notebook has no pages to export."
        }
    }
}
