import Speech
import XCTest
@testable import CeciliasNotesMac

/// Real transcription of a spoken sample, through the app's own code.
/// Opt-in: needs /tmp/cn-speech/sample.m4a and the speech permission.
@MainActor
final class RealSpeechMacTests: XCTestCase {
    func test_recordedSpeech_isTranscribed() async throws {
        let url = URL(fileURLWithPath: "/tmp/cn-speech/sample.m4a")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("no sample") }
        let status = await Task.detached {
            await withCheckedContinuation { done in
                SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0) }
            }
        }.value
        guard status == .authorized else { throw XCTSkip("speech permission: \(status.rawValue)") }
        let result = await SpeechTranscriber.shared.transcribeFile(url: url)
        print("[Speech] mac text=\(result?.text ?? "nil")")
        let text = try XCTUnwrap(result?.text).lowercased()
        for word in ["meeting", "friday", "notebook"] { XCTAssertTrue(text.contains(word), "\(word) missing in: \(text)") }
    }
}
