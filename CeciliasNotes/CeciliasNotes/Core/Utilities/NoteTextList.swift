import Foundation

/// Bulleted and numbered lines in a note. The marker is ordinary text at
/// the start of a line, so a list reads the same wherever it is opened.
nonisolated enum NoteTextList {
    enum Style { case bullet, numbered }

    /// Length of the marker a line starts with, and its kind.
    static func marker(of line: String) -> (style: Style, length: Int, number: Int)? {
        if line.hasPrefix("• ") { return (.bullet, 2, 0) }
        let digits = line.prefix { $0.isASCII && $0.isNumber }
        guard (1...3).contains(digits.count), line.dropFirst(digits.count).hasPrefix(". ") else { return nil }
        return (.numbered, digits.count + 2, Int(digits) ?? 0)
    }

    static func style(in text: NSString, at location: Int) -> Style? {
        marker(of: text.substring(with: text.lineRange(for: NSRange(location: min(location, text.length), length: 0))))?.style
    }

    /// Give the selected lines this marker, or none. Only the markers
    /// change; the words keep their style. Returns the new selection.
    static func set(_ style: Style?, in text: NSMutableAttributedString, selection: NSRange, typing: [NSAttributedString.Key: Any]) -> NSRange {
        let words = (text.string as NSString).copy() as! NSString
        let whole = words.lineRange(for: selection)
        var lines: [NSRange] = []
        var next = whole.location
        repeat {
            let line = words.lineRange(for: NSRange(location: next, length: 0))
            lines.append(line)
            next = NSMaxRange(line)
        } while next < NSMaxRange(whole)

        var number = 0, grown = 0, firstLineGrown = 0
        for (i, line) in lines.enumerated() {
            let string = words.substring(with: line), old = marker(of: string)?.length ?? 0
            let isEmpty = string.trimmingCharacters(in: .newlines).utf16.count == old
            var new = ""
            // An empty line gets a marker only when it is the one being started.
            if let style, !isEmpty || lines.count == 1 {
                number += 1
                new = style == .bullet ? "• " : "\(number). "
            }
            let start = line.location + grown
            let look = start + old < text.length ? text.attributes(at: start + old, effectiveRange: nil) : typing
            text.replaceCharacters(in: NSRange(location: start, length: old), with: NSAttributedString(string: new, attributes: look))
            grown += new.utf16.count - old
            if i == 0 { firstLineGrown = grown }
        }
        if selection.length == 0 {
            return NSRange(location: max(whole.location, selection.location + firstLineGrown), length: 0)
        }
        let end = NSMaxRange(whole) + grown
        let all = text.string as NSString
        let trailing = end > whole.location && end <= all.length && all.character(at: end - 1) == 0x0A ? 1 : 0
        return NSRange(location: whole.location, length: end - whole.location - trailing)
    }

    enum Return: Equatable {
        /// Start the next item with this.
        case next(String)
        /// Return on an empty item ends the list: take its marker away.
        case end(NSRange)
    }

    static func returnPressed(in text: NSString, at caret: Int) -> Return? {
        let line = text.lineRange(for: NSRange(location: caret, length: 0))
        let string = text.substring(with: line)
        guard let marker = marker(of: string), caret >= line.location + marker.length else { return nil }
        if string.trimmingCharacters(in: .newlines).utf16.count == marker.length {
            return .end(NSRange(location: line.location, length: marker.length))
        }
        return .next(marker.style == .bullet ? "• " : "\(marker.number + 1). ")
    }
}
