import AVFoundation
import CoreData
import Foundation
import SwiftData

/// Recordings and PDFs are files on the device they were made on, while
/// iCloud carries only the library's rows. This copies a file's bytes into
/// its row, and on the other devices makes the file from the row.
///
/// A PDF's bytes travel in an `ImageContent` row of its own: no page
/// element, format "pdf", and the document's id.
@MainActor
enum MediaSync {
    /// Posted when files from another device are in place.
    static let arrived = Notification.Name("mediaSyncArrived")
    /// Recordings about to be swapped for their transcript; their sound
    /// stays off iCloud.
    static var withheld: Set<UUID> = []
    /// The bytes pass through memory, so larger PDFs stay on one device.
    nonisolated private static let largestPDF = 50 * 1024 * 1024

    private static var observer: NSObjectProtocol?
    private static var waiting: Task<Void, Never>?
    private static var running = false
    private static var settled: [Int]?

    /// Runs now and after every change to the library, local or from iCloud.
    static func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .NSPersistentStoreRemoteChange, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { schedule() } }
        shareCovers(in: StorageService.shared.context)
        schedule()
    }

    /// Covers chosen before they were synced.
    static func shareCovers(in context: ModelContext) {
        let chosen = CoverToneStore.allTones()
        guard !chosen.isEmpty, let notebooks = try? context.fetch(FetchDescriptor<Notebook>()) else { return }
        for notebook in notebooks where NotebookCoverTone(hex: notebook.coverColorHex) == nil {
            if let tone = chosen[notebook.id] { notebook.coverColorHex = tone.hex }
        }
        if context.hasChanges { try? context.save() }
    }

    private static func schedule() {
        guard waiting == nil else { return }
        waiting = Task {
            try? await Task.sleep(for: .seconds(2))
            waiting = nil
            guard !running else { return schedule() }
            running = true
            await run(in: StorageService.shared.container)
            running = false
        }
    }

    static func run(in container: ModelContainer) async {
        let withheld = withheld, settledBefore = settled
        let found = await Task.detached(priority: .utility) { look(in: container, unless: settledBefore) }.value
        guard let found else { return }
        // Rows a page may be showing are changed where that page reads them.
        let context = container.mainContext
        for (ids, kind) in [(found.silent.filter { !withheld.contains($0) }, MediaStorage.Category.audio), (found.blank, .images)] {
            for id in ids {
                guard let bytes = await Task.detached(priority: .utility, operation: { read(kind, id) }).value else { continue }
                if kind == .audio {
                    guard let row = try? context.fetch(FetchDescriptor<AudioContent>(predicate: #Predicate { $0.id == id })).first else { continue }
                    row.audioData = bytes
                    row.updatedAt = Date()
                } else {
                    guard let row = try? context.fetch(FetchDescriptor<ImageContent>(predicate: #Predicate { $0.id == id })).first else { continue }
                    row.imageData = bytes
                    row.updatedAt = Date()
                }
                try? context.save()
            }
        }
        settled = found.silent.isEmpty && found.blank.isEmpty && found.complete ? found.counts : nil
        if found.made > 0 {
            NotificationCenter.default.post(name: arrived, object: nil)
            NotificationCenter.default.post(name: Notification.Name("pdfPageElementsChanged"), object: nil)
        }
    }

    private nonisolated struct Found: Sendable {
        /// Recordings and photos whose rows have no bytes yet.
        var silent: [UUID] = [], blank: [UUID] = []
        var counts: [Int] = []
        var made = 0
        var complete = true
    }

    /// Nil when nothing has been added since the last look that left
    /// nothing to do.
    nonisolated private static func look(in container: ModelContainer, unless settled: [Int]?) -> Found? {
        let context = ModelContext(container)
        var found = Found()
        func count() -> [Int] {
            [(try? context.fetchCount(FetchDescriptor<AudioContent>())) ?? -1,
             (try? context.fetchCount(FetchDescriptor<PDFPageContent>())) ?? -1,
             (try? context.fetchCount(FetchDescriptor<ImageContent>())) ?? -1]
        }
        guard count() != settled else { return nil }
        MediaStorage.ensureDirectoriesExist()
        let fm = FileManager.default

        // Recordings. One still being made has no length yet.
        let soundless = (try? context.fetch(FetchDescriptor<AudioContent>(predicate: #Predicate { $0.audioData == nil }))) ?? []
        let silent = Set(soundless.filter { $0.durationSeconds > 0 }.map(\.id))
        if silent.count < soundless.count { found.complete = false }
        for id in audioIDs(context) where !hasSound(id) {
            guard !silent.contains(id),
                  let bytes = try? context.fetch(FetchDescriptor<AudioContent>(predicate: #Predicate { $0.id == id })).first?.audioData
            else { found.complete = false; continue }
            if (try? bytes.write(to: MediaStorage.url(for: .audio, id: id), options: .atomic)) != nil { found.made += 1 }
            else { found.complete = false }
        }
        found.silent = silent.filter(hasSound)
        found.blank = ((try? context.fetch(FetchDescriptor<ImageContent>(predicate: #Predicate { $0.imageData == nil }))) ?? [])
            .filter { fm.fileExists(atPath: MediaStorage.url(for: .images, id: $0.id, fileExtension: $0.fileFormat).path) }.map(\.id)

        // PDFs.
        var pages = FetchDescriptor<PDFPageContent>()
        pages.propertiesToFetch = [\.pdfDocumentId]
        for id in Set(((try? context.fetch(pages)) ?? []).map(\.pdfDocumentId)) {
            let file = MediaStorage.url(forPDF: id)
            let row = FetchDescriptor<ImageContent>(predicate: #Predicate { $0.id == id })
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if size > 0 {
                guard size <= largestPDF, (try? context.fetchCount(row)) == 0,
                      let bytes = try? Data(contentsOf: file) else { continue }
                context.insert(ImageContent(id: id, filename: file.lastPathComponent, fileFormat: "pdf", imageData: bytes))
                do { try context.save() } catch { context.rollback(); found.complete = false }
            } else if let bytes = try? context.fetch(row).first?.imageData, !bytes.isEmpty,
                      (try? bytes.write(to: file, options: .atomic)) != nil {
                found.made += 1
            } else {
                found.complete = false
            }
        }
        found.counts = count()
        return found
    }

    nonisolated private static func audioIDs(_ context: ModelContext) -> [UUID] {
        var all = FetchDescriptor<AudioContent>()
        all.propertiesToFetch = [\.id]
        return ((try? context.fetch(all)) ?? []).map(\.id)
    }

    nonisolated private static func hasSound(_ id: UUID) -> Bool {
        [.audio, .lectures].contains { (category: MediaStorage.Category) in
            FileManager.default.fileExists(atPath: MediaStorage.url(for: category, id: id).path)
        }
    }

    /// Nil while the file is unfinished.
    nonisolated private static func read(_ kind: MediaStorage.Category, _ id: UUID) -> Data? {
        if kind == .audio {
            let file = MediaStorage.url(for: .audio, id: id)
            let url = FileManager.default.fileExists(atPath: file.path) ? file : MediaStorage.url(for: .lectures, id: id)
            guard let sound = try? AVAudioFile(forReading: url), sound.length > 0 else { return nil }
            return try? Data(contentsOf: url)
        }
        let folder = MediaStorage.directory(for: kind)
        let name = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.first { $0.hasPrefix(id.uuidString) }
        return name.flatMap { try? Data(contentsOf: folder.appendingPathComponent($0)) }
    }
}
