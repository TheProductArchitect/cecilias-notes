import XCTest
@testable import CeciliasNotes

/// A long dictation must fill pages one after another. It used to start
/// a new page with every speech update once past the first page.
@MainActor
final class DictationPagerTests: XCTestCase {

    /// Delivers `words` the way the recogniser does: the whole
    /// transcript so far, every few words. Returns the pages.
    private func dictate(_ words: [String], revise: (String) -> String = { $0 }) -> [String] {
        var pager = DictationPager()
        var pages = [""]
        for end in stride(from: 3, through: words.count, by: 3) {
            let (current, overflow) = pager.route(revise(words[..<end].joined(separator: " ")))
            pages[pages.count - 1] = current
            if let overflow {
                pager.turnPage(leaving: current)
                pages.append(overflow)
            }
        }
        return pages
    }

    private let speech = (1...1500).map { $0 % 12 == 0 ? "word\($0)." : "word\($0)" }

    func test_longDictation_usesOnlyThePagesItNeeds() {
        let pages = dictate(speech)
        let needed = speech.joined(separator: " ").count / DictationPager.charactersPerPage + 1
        XCTAssertLessThanOrEqual(pages.count, needed * 2)
        XCTAssertGreaterThan(pages.count, 1)
        XCTAssertTrue(pages.allSatisfy { $0.count <= DictationPager.charactersPerPage })
    }

    func test_longDictation_losesAndRepeatsNothing() {
        XCTAssertEqual(dictate(speech).joined(separator: " ").split(separator: " ").map(String.init), speech)
    }

    func test_pagesBreakAtSentences() {
        for page in dictate(speech).dropLast() { XCTAssertTrue(page.hasSuffix("."), String(page.suffix(20))) }
    }

    func test_speechWithoutPunctuation_breaksBetweenWords() {
        let words = speech.map { $0.replacingOccurrences(of: ".", with: "") }
        XCTAssertEqual(dictate(words).joined(separator: " ").split(separator: " ").map(String.init), words)
    }

    /// The recogniser adds punctuation to words it already delivered.
    func test_revisedPunctuation_doesNotShiftLaterPages() {
        var update = 0
        let pages = dictate(speech) { text in
            update += 1
            return update % 2 == 0 ? text.replacingOccurrences(of: "word5 ", with: "word5, ") : text
        }
        XCTAssertTrue(pages[1].hasPrefix("word"))
        XCTAssertEqual(pages.dropFirst().joined(separator: " ").split(separator: " ").count
                       + pages[0].split(separator: " ").count, speech.count)
    }
}
