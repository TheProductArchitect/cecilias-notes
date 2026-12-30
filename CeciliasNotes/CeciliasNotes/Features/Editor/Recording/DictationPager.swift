import Foundation

/// Decides which part of a running transcript belongs on the current
/// page. The recorder always delivers the WHOLE transcript, so words
/// already left on earlier pages must be skipped each time. Counting
/// words, not characters, survives the recogniser revising punctuation
/// or capitals in text it has already delivered.
struct DictationPager {
    /// Body text that fits a typical page.
    static let charactersPerPage = 1200

    private var wordsOnEarlierPages = 0
    var hasEarlierPages: Bool { wordsOnEarlierPages > 0 }

    /// The current page's text and, when it no longer fits, the text
    /// that belongs on the next page.
    func route(_ transcript: String) -> (current: String, overflow: String?) {
        let body = Self.dropWords(wordsOnEarlierPages, from: transcript)
        guard body.count > Self.charactersPerPage else { return (body, nil) }
        let window = body.prefix(Self.charactersPerPage)
        let middle = body.index(body.startIndex, offsetBy: Self.charactersPerPage / 2)
        // Last sentence end in the second half of the page, else the
        // last space, else a hard cut.
        var sentenceEnd: String.Index?
        var lastSpace: String.Index?
        var previous: Character = " "
        for i in window.indices where i >= middle {
            if window[i].isWhitespace {
                lastSpace = i
                if ".!?".contains(previous) { sentenceEnd = i }
            }
            previous = window[i]
        }
        let cut = sentenceEnd ?? lastSpace ?? window.endIndex
        return (Self.trim(body[..<cut]), Self.trim(body[cut...]))
    }

    /// Call once the next page exists; `current` stays behind.
    mutating func turnPage(leaving current: String) {
        wordsOnEarlierPages += current.split(whereSeparator: \.isWhitespace).count
    }

    private static func dropWords(_ count: Int, from text: String) -> String {
        guard count > 0 else { return trim(text[...]) }
        var words = 0
        var inWord = false
        for i in text.indices {
            if text[i].isWhitespace {
                if inWord {
                    words += 1
                    inWord = false
                    if words == count { return trim(text[i...]) }
                }
            } else {
                inWord = true
            }
        }
        return ""
    }

    private static func trim(_ text: Substring) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
