import AppKit
import SwiftData
import UniformTypeIdentifiers

@MainActor
enum MacImportService {
    private static let targetWidth: Double = 0.6

    static func importImageURL(
        _ sourceURL: URL,
        pageId: UUID,
        notebookId: UUID,
        context: ModelContext
    ) async -> Bool {
        // The file may still be in iCloud; reading it downloads it.
        let bytes = await Task.detached(priority: .userInitiated) { try? Data(contentsOf: sourceURL) }.value
        guard let data = bytes,
              let image = PlatformImageFactory.from(data: data) else { return false }

        let pageDescriptor = FetchDescriptor<Page>(
            predicate: #Predicate { $0.id == pageId }
        )
        let notebookDescriptor = FetchDescriptor<Notebook>(
            predicate: #Predicate { $0.id == notebookId }
        )
        guard let page = (try? context.fetch(pageDescriptor))?.first,
              let notebook = (try? context.fetch(notebookDescriptor))?.first else { return false }

        let contentId = UUID()
        let ext = sourceURL.pathExtension.lowercased()
        let format: MediaStorage.ImageFormat = ext == "png" ? .png : .jpeg(quality: 0.88)
        guard let written = await MediaStorage.writeImageReturningBytes(image, id: contentId, format: format)
        else { return false }

        let aspect = Double(image.size.height) / max(1, Double(image.size.width))
        let normalisedHeight = min(0.85, targetWidth * aspect)
        let normalisedX = max(0, (1 - targetWidth) / 2)
        let normalisedY = MacElementEditing.freeY(on: page, height: normalisedHeight, otherwise: max(0, (1 - normalisedHeight) / 2))

        let pid = page.id
        let descriptor = FetchDescriptor<PageElement>(
            predicate: #Predicate { $0.pageId == pid && $0.deletedAt == nil }
        )
        let maxZ = ((try? context.fetch(descriptor)) ?? []).map(\.zIndex).max() ?? 0

        let element = PageElement(
            pageId: page.id,
            notebookId: notebook.id,
            kind: .image,
            normalizedX: normalisedX,
            normalizedY: normalisedY,
            normalizedWidth: targetWidth,
            normalizedHeight: max(0.05, normalisedHeight),
            zIndex: maxZ + 1
        )
        let content = ImageContent(
            id: contentId,
            filename: "\(contentId).\(format.fileExtension)",
            fileFormat: format.fileExtension,
            originalPixelWidth: Int(image.size.width),
            originalPixelHeight: Int(image.size.height),
            imageData: written.data
        )
        element.imageContent = content
        context.insert(element)
        page.updatedAt = Date()
        notebook.markModified()
        try? context.save()
        return true
    }

    static func importPDFAsNotebook(
        from sourceURL: URL,
        subjectId: UUID?,
        storage: StorageService
    ) async -> UUID? {
        await MacPDFImport.importAsNotebook(from: sourceURL, subjectId: subjectId, storage: storage)
    }

    static func importPDFIntoNotebook(
        from sourceURL: URL,
        notebook: Notebook,
        after page: Page?,
        storage: StorageService
    ) async -> Int {
        await MacPDFImport.importIntoNotebook(from: sourceURL, notebook: notebook, after: page, storage: storage)
    }
}
