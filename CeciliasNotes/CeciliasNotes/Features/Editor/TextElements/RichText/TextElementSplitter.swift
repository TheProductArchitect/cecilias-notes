import Foundation
import SwiftData
import SwiftUI
import UIKit

/// Auto-split a text block whose content overflows the page. The
/// editor's height clamp already prevents glyphs from rendering past
/// the page boundary while typing, but on commit (when the user
/// dismisses the keyboard) any content that doesn't fit is moved
/// onto a fresh text block on the next page — creating one if the
/// current page is the last in the notebook.
///
/// Why split at end-of-editing rather than per-keystroke: mutating
/// the live `attributedText` of an active first responder cancels
/// the user's in-flight typing/dictation and frequently causes
/// caret-position drift. Splitting only once the user has stepped
/// away avoids both classes of bug while still enforcing the
/// "nothing past the page" contract — the user types freely, the
/// height clamp keeps the overflow off the chrome below, and the
/// commit relocates it cleanly.
enum TextElementSplitter {

    /// Vertical padding the editor leaves below the last line — must
    /// match `TextElementView.height`'s `+ 6` so the splitter
    /// agrees with what the user can visually see fits.
    private static let bottomPadding: CGFloat = 6

    private static let textElementTopInset: Double = 0.08

    /// Run the split check. Returns true if a split happened (the
    /// caller should refresh fetched elements / pages).
    @discardableResult
    static func splitIfNeeded(
        element: PageElement,
        content: TextContent,
        pageInkColor: UIColor,
        pageSize: CGSize,
        originY: CGFloat
    ) -> Bool {
        // Reconstitute the attributed string from storage. The split
        // operates on the *persisted* representation so dictation /
        // AI-written blocks (which only update `text`) split cleanly.
        let attributed = current(content, ink: pageInkColor)
        guard attributed.length > 0 else { return false }

        let pageMargin: CGFloat = 32
        let contentWidth = max(40, pageSize.width - 2 * pageMargin)
        let availableHeight = max(40, pageSize.height - originY - bottomPadding)

        guard !fits(attributed, width: contentWidth, available: availableHeight) else { return false }
        let snapped = fitting(attributed, width: contentWidth, available: availableHeight)
        guard snapped > 0, snapped < attributed.length else { return false }

        let fit = attributed.attributedSubstring(from: NSRange(location: 0, length: snapped))
        guard let overflow = rest(of: attributed, after: snapped) else { return false }

        // The rest goes onto the next page first: were there no room for it,
        // the text must stay whole.
        guard placeOverflow(
            overflow: overflow,
            afterPageId: element.pageId,
            notebookId: element.notebookId,
            thenKeep: { commit(attributed: fit, into: content) }
        ) else { return false }
        // Splitting is a user-edit on this page — invalidate the
        // inkbook stash so the mirror reflects the post-split text.
        Page.clearInkbookStash(
            forPageId: element.pageId,
            context: StorageService.shared.context
        )

        return true
    }

    // MARK: - Persistence helpers

    private static func current(_ content: TextContent, ink: UIColor) -> NSAttributedString {
        if let decoded = NoteTextCodec.decode(content.attributedTextData, ink: ink) { return decoded }
        let attrs = RichTextController.defaultAttributes(ink: ink)
        return NSAttributedString(string: content.text, attributes: attrs)
    }

    private static func commit(attributed value: NSAttributedString, into content: TextContent) {
        let plain = value.string
        if content.text != plain { content.text = plain }
        if let data = NoteTextCodec.encode(value), content.attributedTextData != data {
            content.attributedTextData = data
        }
        content.updatedAt = Date()
    }

    private static func placeOverflow(
        overflow: NSAttributedString,
        afterPageId: UUID,
        notebookId: UUID,
        thenKeep: () -> Void
    ) -> Bool {
        let storage = StorageService.shared
        let context = storage.context

        let notebookDescriptor = FetchDescriptor<Notebook>(
            predicate: #Predicate { $0.id == notebookId }
        )
        guard let notebook = try? context.fetch(notebookDescriptor).first,
              let parentPage = storage.fetchPage(id: afterPageId) else {
            return false
        }

        // Prefer the existing next page; create one only when this
        // is the last page in the notebook. This means typing past
        // the end of page N flows into page N+1 if it already
        // exists, joining at the top.
        let allPages = storage.fetchPages(in: notebook).sorted { $0.pageNumber < $1.pageNumber }
        var nextPage: Page
        if let existing = allPages.first(where: { $0.pageNumber == parentPage.pageNumber + 1 }) {
            nextPage = existing
        } else if let made = try? storage.createPage(
            in: notebook,
            after: parentPage.pageNumber,
            pageSize: notebook.pageSize,
            backgroundTemplate: notebook.defaultTemplate
        ) {
            nextPage = made
        } else {
            return false
        }

        // Find an open Y on the next page: scan existing non-deleted
        // elements, take the largest `y + height` (clamped to [0,1]),
        // and place the overflow just below. Falls back to the
        // default top inset when the next page is empty. Avoids
        // stomping on existing typed / dictated content.
        let pid = nextPage.id
        let descriptor = FetchDescriptor<PageElement>(
            predicate: #Predicate<PageElement> {
                $0.pageId == pid && $0.deletedAt == nil
            }
        )
        // Handwriting is stored as covering the whole page.
        var existingOnNext = ((try? context.fetch(descriptor)) ?? []).filter { $0.kind != .stroke }
        var openY: Double
        if existingOnNext.isEmpty {
            openY = textElementTopInset
        } else {
            let lowestBottom = existingOnNext
                .map { $0.normalizedY + $0.normalizedHeight }
                .max() ?? textElementTopInset
            openY = max(textElementTopInset, lowestBottom + 0.01)
        }
        // That page is full: a new one goes in between.
        if openY > 0.85 {
            guard let made = try? storage.createPage(
                in: notebook, after: parentPage.pageNumber,
                pageSize: notebook.pageSize, backgroundTemplate: notebook.defaultTemplate
            ) else { return false }
            nextPage = made
            existingOnNext = []
            openY = textElementTopInset
        }

        // As many more pages as it takes, so that nothing is left out of
        // sight below the last one.
        let pageSize = nextPage.pageSize.pointSize, newPageSize = notebook.pageSize.pointSize
        func room(_ size: CGSize, from top: Double) -> (CGFloat, CGFloat) {
            (max(40, size.width - 64), max(40, size.height * (1 - top) - bottomPadding))
        }
        var chunks: [NSAttributedString] = [], left: NSAttributedString? = overflow
        while let text = left {
            let (width, available) = chunks.isEmpty ? room(pageSize, from: openY) : room(newPageSize, from: textElementTopInset)
            let end = fits(text, width: width, available: available) ? text.length : fitting(text, width: width, available: available)
            guard end > 0, end < text.length else { chunks.append(text); break }
            chunks.append(text.attributedSubstring(from: NSRange(location: 0, length: end)))
            left = rest(of: text, after: end)
        }
        let more = (try? storage.createPages(
            chunks.count - 1, in: notebook, after: nextPage.pageNumber,
            pageSize: notebook.pageSize, backgroundTemplate: notebook.defaultTemplate
        )) ?? []
        if more.count < chunks.count - 1 { chunks = [overflow] }
        for (index, chunk) in chunks.enumerated() {
            let page = index == 0 ? nextPage : more[index - 1]
            let size = page.pageSize.pointSize, top = index == 0 ? openY : textElementTopInset
            let element = PageElement(
                id: UUID(),
                pageId: page.id,
                notebookId: notebookId,
                kind: .text,
                normalizedX: TextElementView.pageMargin / size.width,
                normalizedY: top,
                normalizedWidth: 1 - 2 * TextElementView.pageMargin / size.width,
                normalizedHeight: min(1 - top, (height(of: chunk, width: size.width - 2 * TextElementView.pageMargin) + bottomPadding) / size.height),
                zIndex: index == 0 ? (existingOnNext.map(\.zIndex).max() ?? 0) + 1 : 1
            )
            element.textContent = TextContent(
                text: chunk.string,
                source: .typed,
                size: .body,
                attributedTextData: NoteTextCodec.encode(chunk)
            )
            context.insert(element)
        }
        thenKeep()
        do {
            try context.save()
        } catch {
            // Failure here means a long text block split off an
            // overflow tail but the new tail-element wasn't
            // persisted — the user types past the bottom of the
            // page and the overflowing text never reappears on
            // the continuation. Log so the lossy split is visible
            // in device logs.
            #if DEBUG
            dlog("[TextSplit] new tail element SAVE FAILED: \(error)")
            #endif
        }

        // Let overlays re-fetch so the new element appears
        // immediately rather than waiting on the next view-tree
        // invalidation.
        NotificationCenter.default.post(name: .textElementsChanged, object: nil)
        return true
    }

    // MARK: - What fits

    /// More than any page can show. Laying out a book to find where its
    /// first page ends froze the app.
    static let mostOnAPage = 24_000

    static func start(of text: NSAttributedString) -> NSAttributedString {
        guard text.length > mostOnAPage else { return text }
        let end = (text.string as NSString).rangeOfComposedCharacterSequence(at: mostOnAPage).location
        return text.attributedSubstring(from: NSRange(location: 0, length: end))
    }

    private static func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        ceil(start(of: text).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        ).height)
    }

    private static func fits(_ text: NSAttributedString, width: CGFloat, available: CGFloat) -> Bool {
        text.length <= mostOnAPage && height(of: text, width: width) <= available
    }

    /// How much of the text fits, ending between paragraphs or words.
    private static func fitting(_ text: NSAttributedString, width: CGFloat, available: CGFloat) -> Int {
        var lo = 1, hi = min(text.length, mostOnAPage), best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if height(of: text.attributedSubstring(from: NSRange(location: 0, length: mid)), width: width) <= available {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard best > 0, best < text.length else { return best }
        let words = text.string as NSString
        let near = NSRange(location: max(0, best - 120), length: best - max(0, best - 120))
        for gaps in [CharacterSet.newlines, .whitespaces] {
            let gap = words.rangeOfCharacter(from: gaps, options: .backwards, range: near)
            if gap.location != NSNotFound { return gap.upperBound }
        }
        return words.rangeOfComposedCharacterSequence(at: best).location
    }

    /// Without the blank space it would start with; nil when there is no more.
    private static func rest(of text: NSAttributedString, after index: Int) -> NSAttributedString? {
        let first = (text.string as NSString).rangeOfCharacter(
            from: CharacterSet(charactersIn: " \n").inverted,
            range: NSRange(location: index, length: text.length - index)
        ).location
        guard first != NSNotFound else { return nil }
        return text.attributedSubstring(from: NSRange(location: first, length: text.length - first))
    }
}
