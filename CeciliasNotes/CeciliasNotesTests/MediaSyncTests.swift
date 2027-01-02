import AVFoundation
import SwiftData
import XCTest
@testable import CeciliasNotes

/// A recording or PDF made on one device opens on another, which has only
/// what iCloud carries: the rows.
@MainActor
final class MediaSyncTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext { container.mainContext }
    private var files: [URL] = []

    override func setUp() async throws {
        container = try ModelContainer.ceciliasNotesTestContainer()
        MediaStorage.ensureDirectoriesExist()
    }
    override func tearDown() async throws { files.forEach { try? FileManager.default.removeItem(at: $0) } }

    private func recording(length: Double = 1) throws -> AudioContent {
        let row = AudioContent(durationSeconds: length)
        let element = PageElement(pageId: UUID(), notebookId: UUID(), kind: .audio, normalizedX: 0, normalizedY: 0, normalizedWidth: 1, normalizedHeight: 1, zIndex: 0)
        element.audioContent = row
        context.insert(element)
        try context.save()
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
        buffer.frameLength = 44_100
        try autoreleasepool {
            try AVAudioFile(forWriting: row.fileURL, settings: [AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1]).write(from: buffer)
        }
        files.append(row.fileURL)
        return row
    }

    func test_recording_reachesAnotherDevice() async throws {
        let row = try recording(), made = try Data(contentsOf: row.fileURL)
        await MediaSync.run(in: container)
        XCTAssertEqual(row.audioData, made, "the row carries the sound")
        try FileManager.default.removeItem(at: row.fileURL)
        _ = try recording()     // something new arrived
        await MediaSync.run(in: container)
        XCTAssertEqual(try Data(contentsOf: row.fileURL), made, "the other device has the file")
    }

    /// Nothing is added when a recording ends, only its length is filled in.
    func test_recordingThatEndsAfterALook_isStillSent() async throws {
        let row = try recording(length: 0)
        await MediaSync.run(in: container)
        XCTAssertNil(row.audioData)
        row.durationSeconds = 1; try context.save()
        await MediaSync.run(in: container)
        XCTAssertNotNil(row.audioData)
    }

    func test_recordingInProgressOrWithheld_waits() async throws {
        let going = try recording(length: 0), swapped = try recording()
        MediaSync.withheld.insert(swapped.id)
        await MediaSync.run(in: container)
        XCTAssertNil(going.audioData)
        XCTAssertNil(swapped.audioData)
        MediaSync.withheld.remove(swapped.id)
        going.durationSeconds = 1
        try context.save()
        await MediaSync.run(in: container)
        XCTAssertNotNil(going.audioData)
        XCTAssertNotNil(swapped.audioData)
    }

    func test_soundArrivingAfterItsRow_isPickedUp() async throws {
        let row = try recording(), made = try Data(contentsOf: row.fileURL)
        try FileManager.default.removeItem(at: row.fileURL)
        await MediaSync.run(in: container)
        XCTAssertFalse(FileManager.default.fileExists(atPath: row.fileURL.path))
        row.audioData = made
        try context.save()
        await MediaSync.run(in: container)
        XCTAssertEqual(try Data(contentsOf: row.fileURL), made)
    }

    func test_pdf_reachesAnotherDevice_once() async throws {
        let id = UUID(), file = MediaStorage.url(forPDF: id), bytes = Data("%PDF-1.4 sample".utf8)
        files.append(file)
        try bytes.write(to: file)
        for index in 0..<2 {
            let element = PageElement(pageId: UUID(), notebookId: UUID(), kind: .pdfPage, normalizedX: 0, normalizedY: 0, normalizedWidth: 1, normalizedHeight: 1, zIndex: 0)
            element.pdfPageContent = PDFPageContent(pdfDocumentId: id, pageIndex: index)
            context.insert(element)
        }
        try context.save()
        await MediaSync.run(in: container)
        try FileManager.default.removeItem(at: file)
        _ = try recording()
        await MediaSync.run(in: container)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try context.fetch(FetchDescriptor<ImageContent>()).filter { $0.id == id }.count, 1, "one copy per document")
    }

    /// A cover chosen on one device is in the synced row, old choices too.
    func test_covers_reachOtherDevices() throws {
        let container = try ModelContainer.ceciliasNotesTestContainer(), context = container.mainContext
        func notebook() -> Notebook {
            let made = Notebook(title: "a", subjectId: nil, coverColorHex: "#FAFAF8")
            context.insert(made); return made
        }
        let chosen = notebook(), old = notebook(), untouched = notebook()
        defer { CoverToneStore.forget(chosen.id); CoverToneStore.forget(old.id) }
        chosen.coverTone = .moss
        CoverToneStore.setTone(.dusk, for: old.id)
        MediaSync.shareCovers(in: context)
        // Another device has only the rows.
        CoverToneStore.forget(chosen.id); CoverToneStore.forget(old.id)
        XCTAssertEqual(chosen.coverTone, .moss); XCTAssertEqual(old.coverTone, .dusk)
        XCTAssertEqual(untouched.coverColorHex, "#FAFAF8")
        withExtendedLifetime(container) {}
    }
}
