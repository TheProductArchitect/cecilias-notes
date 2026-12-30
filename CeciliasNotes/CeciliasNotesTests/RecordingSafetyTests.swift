import Speech
import SwiftData
import XCTest
@testable import CeciliasNotes

/// Recordings must survive a failed transcription, and a speech service
/// that calls back twice must not crash the app.
@MainActor
final class RecordingSafetyTests: XCTestCase {

    private var storage: StorageService { .shared }
    private var context: ModelContext { storage.context }

    private func makeRecording() throws -> (Notebook, Page, UUID, UUID, URL) {
        let subject = try storage.createSubject(name: "Recording safety", colorHex: "#FF3B30")
        let notebook = try storage.createNotebook(
            title: "Recording safety", subjectId: subject.id, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        let page = try storage.createPage(in: notebook, after: nil)
        let contentId = UUID()
        MediaStorage.ensureDirectoriesExist()
        let url = MediaStorage.url(for: .audio, id: contentId)
        try Data([1, 2, 3]).write(to: url)
        let elementId = AudioElementCommit.createRecordingPlaceholder(
            contentId: contentId, pageId: page.id, notebookId: notebook.id,
            pageSize: page.pageSize.pointSize)
        addTeardownBlock { @MainActor in
            try? FileManager.default.removeItem(at: url)
            self.context.delete(notebook); self.context.delete(subject)
            try? self.context.save()
        }
        return (notebook, page, elementId, contentId, url)
    }

    private func isLive(_ id: UUID) throws -> Bool {
        try context.fetch(FetchDescriptor<PageElement>(predicate: #Predicate { $0.id == id }))
            .contains { $0.deletedAt == nil }
    }

    func test_failedTranscription_keepsTheAudio() async throws {
        let (_, page, elementId, contentId, url) = try makeRecording()
        await AudioElementCommit.replaceWithTranscriptNow(
            elementId: elementId, contentId: contentId, pageId: page.id,
            durationSeconds: 5, transcribe: { _ in nil })
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(try isLive(elementId), "the recording stays on the page")
    }

    func test_successfulTranscription_replacesTheAudio() async throws {
        let (_, page, elementId, contentId, url) = try makeRecording()
        await AudioElementCommit.replaceWithTranscriptNow(
            elementId: elementId, contentId: contentId, pageId: page.id,
            durationSeconds: 5, transcribe: { _ in "spoken words" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(try isLive(elementId))
        let pageId = page.id
        let blocks = try context.fetch(FetchDescriptor<TextBlock>())
            .filter { $0.page?.id == pageId && $0.content == "spoken words" }
        XCTAssertEqual(blocks.count, 1)
    }

    func test_speechCallingBackTwice_resumesOnce() async {
        let value = await withCheckedContinuation { continuation in
            let once = SpeechResultOnce<String?>(continuation)
            once.resume(returning: "final")
            once.resume(returning: nil)
        }
        XCTAssertEqual(value, "final")
    }

    /// Real recognition of a spoken sample. Opt-in: needs
    /// /tmp/cn-speech/sample.m4a, the speech permission and an on-device
    /// model, which most simulators lack.
    func test_realSpeech_isTranscribed() async throws {
        let url = URL(fileURLWithPath: "/tmp/cn-speech/sample.m4a")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no sample") }
        let recogniser = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        print("[Speech] onDevice=\(recogniser?.supportsOnDeviceRecognition ?? false) auth=\(SFSpeechRecognizer.authorizationStatus().rawValue)")
        guard recogniser?.supportsOnDeviceRecognition == true else { throw XCTSkip("no on-device model here") }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { throw XCTSkip("no speech permission") }
        let result = await SpeechTranscriber.shared.transcribeFile(url: url)
        print("[Speech] text=\(result?.text ?? "nil")")
        #if targetEnvironment(simulator)
        // Simulators can report a model that then fails to load; the real
        // check is RealSpeechMacTests.
        if result == nil { throw XCTSkip("this simulator's speech model doesn't load") }
        #endif
        XCTAssertTrue(result?.text.lowercased().contains("friday") == true)
    }
}
