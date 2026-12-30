import XCTest
@testable import CeciliasNotes

final class LiveTranscriptMergerTests: XCTestCase {
    private func transcript(_ guesses: [(String, TimeInterval)]) -> String {
        var merger = LiveTranscriptMerger()
        for (text, silence) in guesses { merger.add(text, silence: silence) }
        return merger.text
    }

    /// The bug from manual testing: the engine corrects the start of a
    /// sentence and the old, wrong version stayed in front of it.
    func test_correctedOpening_isNotRepeated() {
        XCTAssertEqual(transcript([
            ("I'm trying to record.", 0.2),
            ("I am trying to record a", 0.2),
            ("I am trying to record a voice note.", 0.2),
        ]), "I am trying to record a voice note.")
        XCTAssertEqual(transcript([
            ("Their going to the store.", 0.2), ("They're going to the store.", 1.6),
        ]), "They're going to the store.")
        XCTAssertEqual(transcript([
            ("Recognize speech today", 0.2), ("Recognise speech today", 0.1),
        ]), "Recognise speech today")
    }

    func test_newSentenceAfterPause_isAdded() {
        XCTAssertEqual(transcript([("Hello", 0), ("Thank you", 1.5)]), "Hello Thank you")
        XCTAssertEqual(transcript([
            ("I am trying to record a voice note.", 0.2), ("I am", 3), ("I am going home now.", 0.3),
        ]), "I am trying to record a voice note.\nI am going home now.")
    }

    /// The final result can contain the whole recording again.
    func test_wholeRecordingReportedAgain_isNotRepeated() {
        XCTAssertEqual(transcript([
            ("Buy twelve bags of soil.", 0.2), ("Call Maria", 2), ("Call Maria on Friday.", 0.2),
            ("Buy twelve bags of soil. Call Maria on Friday.", 0.1),
        ]), "Buy twelve bags of soil. Call Maria on Friday.")
    }

    func test_nextTask_continues() {
        var merger = LiveTranscriptMerger()
        merger.add("Hello there.", silence: 0)
        merger.endTask()
        merger.add(" ", silence: 1)
        merger.add("Hello there.", silence: 0.5)
        XCTAssertEqual(merger.text, "Hello there. Hello there.")
    }
}
