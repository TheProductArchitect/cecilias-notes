import Foundation

/// Joins what the older speech engine reports into one transcript.
///
/// The engine sends its best guess again and again. Usually a guess
/// replaces the previous one, but after a pause it can start over and send
/// only the new words. Taking a correction for a new sentence repeats the
/// sentence with its mistakes; the opposite loses it.
nonisolated struct LiveTranscriptMerger {
    /// A silence this long starts a new paragraph.
    static let paragraphPause: TimeInterval = 2.5
    /// A different guess after a silence this long is a new sentence.
    private static let sentencePause: TimeInterval = 1.2

    /// Text from before the current guess.
    private(set) var committed = ""
    private(set) var guess = ""
    private var separator = " "
    /// State when the current recognition task began.
    private var beforeTask = (committed: "", separator: " ")
    /// Sentences set aside during this task.
    private var setAside = ""

    var text: String { Self.join(committed, guess, separator) }

    /// `silence` is the time since the previous guess.
    mutating func add(_ newGuess: String, silence: TimeInterval) {
        guard !Self.words(newGuess).isEmpty else { return }
        let nextSeparator = silence >= Self.paragraphPause ? "\n" : " "
        if guess.isEmpty {
            separator = nextSeparator
            beforeTask = (committed, separator)
        } else if !setAside.isEmpty, Self.contains(newGuess, setAside) {
            // The engine is reporting the whole recording again.
            committed = beforeTask.committed
            separator = beforeTask.separator
            setAside = ""
        } else if Self.isNewSentence(newGuess, after: guess, silence: silence) {
            setAside = Self.join(setAside, guess, " ")
            committed = text
            separator = nextSeparator
        }
        guess = newGuess
    }

    /// The recognition task ended; the next guess comes from a new one.
    mutating func endTask() {
        committed = text
        guess = ""
        setAside = ""
    }

    private static func isNewSentence(_ new: String, after old: String, silence: TimeInterval) -> Bool {
        let newWords = words(new), oldWords = words(old)
        // Dropped most of its text: it started over.
        if oldWords.count >= 4, newWords.count * 2 < oldWords.count { return true }
        // Mostly the same words: a correction.
        let shared = sharedCount(newWords, oldWords)
        if shared * 2 > min(newWords.count, oldWords.count) { return false }
        let oldIsFinished = old.trimmingCharacters(in: .whitespacesAndNewlines).last.map { ".!?".contains($0) } ?? false
        return oldIsFinished || silence >= sentencePause || new.count < old.count
    }

    /// Whether `text` includes nearly all words of `part`, and more.
    private static func contains(_ text: String, _ part: String) -> Bool {
        let all = words(text), wanted = words(part)
        return all.count >= wanted.count && sharedCount(all, wanted) * 5 >= wanted.count * 4
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }

    private static func sharedCount(_ a: [String], _ b: [String]) -> Int {
        var left = Dictionary(a.map { ($0, 1) }, uniquingKeysWith: +)
        return b.reduce(0) { count, word in
            guard let n = left[word], n > 0 else { return count }
            left[word] = n - 1
            return count + 1
        }
    }

    static func join(_ base: String, _ next: String, _ separator: String) -> String {
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = next.trimmingCharacters(in: .whitespacesAndNewlines)
        if b.isEmpty { return n }
        if n.isEmpty { return b }
        return b + separator + n
    }
}
