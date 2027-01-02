import AppKit
import Foundation
import SwiftData
import SwiftUI

// MARK: - Measured block heights (top-anchored placement)

// MARK: - Auto-add pages when content reaches the lower half

@MainActor
enum MacPageAutoAdd {
    private static var lastAutoAddDate = Date.distantPast

    /// When typing on the last page and content crosses the page
    /// midpoint, append a blank page (mirrors iPad `considerAutoAddAfterElement`).
    static func considerAfterTextGrowth(
        notebook: Notebook,
        page: Page,
        normalizedMaxY: Double,
        storage: StorageService
    ) {
        guard notebook.autoAddPagesOnScroll else { return }
        let pages = storage.fetchPages(in: notebook)
        guard pages.last?.id == page.id else { return }
        guard normalizedMaxY >= 0.5 else { return }
        let now = Date()
        guard now.timeIntervalSince(lastAutoAddDate) > 1.0 else { return }
        lastAutoAddDate = now
        MacStateUpdates.deferred {
            _ = MacPageEditing.addPage(in: notebook, after: page, storage: storage)
        }
    }
}

// MARK: - Overflow split (Mac port of `TextElementSplitter`)

@MainActor
enum MacTextElementSplitter {

    /// More than any page can show.
    private static let mostOnAPage = 24_000
    private static let bottomPadding: CGFloat = 6

    /// Outcome of an overflow split. `overflowStartUTF16` is the UTF-16
    /// offset within the element's pre-split text where the continuation
    /// begins — the live-transcription session uses it to keep writing
    /// only the unconsumed tail into the continuation block.
    struct SplitResult {
        let continuationElementId: UUID
        let overflowStartUTF16: Int
    }

    @discardableResult
    static func splitIfNeeded(
        element: PageElement,
        content: TextContent,
        pageSize: CGSize,
        originY: CGFloat
    ) -> SplitResult? {
        let attributed = current(content)
        guard attributed.length > 0 else { return nil }

        let margin = MacDocPageLayout.horizontalMargin
        let contentWidth = max(40, pageSize.width - 2 * margin)
        let contentBottom = MacPageElementReflow.contentBottomPoints(pageId: element.pageId)
        let availableHeight = max(40, contentBottom - originY - bottomPadding)

        guard let cut = cut(attributed, width: contentWidth, available: availableHeight) else { return nil }
        let fit = attributed.attributedSubstring(from: NSRange(location: 0, length: cut.end))
        let overflow = attributed.attributedSubstring(
            from: NSRange(location: cut.next, length: attributed.length - cut.next)
        )

        // The rest goes onto the next page first: were there no room for it,
        // the text must stay whole.
        guard let last = placeOverflow(
            overflow: overflow,
            afterPageId: element.pageId,
            notebookId: element.notebookId,
            source: content.source,
            thenKeep: { commit(attributed: fit, into: content) }
        ) else { return nil }
        Page.clearInkbookStash(forPageId: element.pageId, context: StorageService.shared.context)
        return SplitResult(
            continuationElementId: last.id,
            overflowStartUTF16: cut.next + last.offset
        )
    }

    static func mayOverflow(_ text: NSAttributedString, element: PageElement, page: Page) -> Bool {
        let size = page.pageSize.pointSize
        let available = size.height * (1 - element.normalizedY) - MacDocPageLayout.topMargin - bottomPadding
        return cut(text, width: max(40, size.width - 2 * MacDocPageLayout.horizontalMargin), available: max(40, available)) != nil
    }

    private static func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        ceil(text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        ).height)
    }

    /// Where the page ends and the next one starts; nil when all of it fits.
    private static func cut(_ text: NSAttributedString, width: CGFloat, available: CGFloat) -> (end: Int, next: Int)? {
        // Never lay out a whole book to see where its first page ends.
        let start = text.attributedSubstring(from: NSRange(location: 0, length: min(text.length, mostOnAPage)))
        guard text.length > mostOnAPage || height(of: start, width: width) > available else { return nil }
        let end = snapToBoundary(text.string, near: findSplitIndex(attributed: text, width: width, available: available))
        guard end > 0, end < text.length else { return nil }
        let characters = text.string as NSString
        var next = end
        while next < characters.length, [0x0A, 0x20].contains(characters.character(at: next)) { next += 1 }
        return next < text.length ? (end, next) : nil
    }

    private static func current(_ content: TextContent) -> NSAttributedString {
        MacRichTextCodec.decode(from: content)
    }

    private static func commit(attributed value: NSAttributedString, into content: TextContent) {
        let plain = value.string
        if content.text != plain { content.text = plain }
        if let data = MacRichTextCodec.encode(value), content.attributedTextData != data {
            content.attributedTextData = data
        }
        content.updatedAt = Date()
    }

    /// Free space on the page after this one, or on a new page put in
    /// between when that one is full or there is none.
    static func spot(after pageId: UUID, notebookId: UUID) -> (page: Page, y: Double, others: [PageElement])? {
        let storage = StorageService.shared
        guard let notebook = try? storage.context.fetch(FetchDescriptor<Notebook>(predicate: #Predicate { $0.id == notebookId })).first,
              let here = storage.fetchPage(id: pageId) else { return nil }
        if let next = storage.fetchPages(in: notebook).first(where: { $0.pageNumber == here.pageNumber + 1 }) {
            let id = next.id
            // Handwriting is stored as covering the whole page.
            let others = ((try? storage.context.fetch(FetchDescriptor<PageElement>(
                predicate: #Predicate { $0.pageId == id && $0.deletedAt == nil }
            ))) ?? []).filter { $0.kind != .stroke }
            let top = MacDocPageLayout.normalizedTopMargin(pageHeight: next.pageSize.pointSize.height)
            let y = max(top, (others.map { $0.normalizedY + $0.normalizedHeight }.max() ?? 0) + 0.01)
            let waiting = others.contains { $0.textContent?.text.isEmpty == true }
            if y <= 0.85 || waiting { return (next, others.isEmpty ? top : y, others) }
        }
        guard let made = try? storage.createPage(
            in: notebook, after: here.pageNumber, pageSize: notebook.pageSize, backgroundTemplate: notebook.defaultTemplate
        ) else { return nil }
        return (made, MacDocPageLayout.normalizedTopMargin(pageHeight: made.pageSize.pointSize.height), [])
    }

    /// Over as many pages as it takes. Returns the last block, and where in
    /// the overflow it starts.
    private static func placeOverflow(
        overflow: NSAttributedString,
        afterPageId: UUID,
        notebookId: UUID,
        source: TextSource,
        thenKeep: () -> Void
    ) -> (id: UUID, offset: Int)? {
        let storage = StorageService.shared
        let context = storage.context
        guard let first = spot(after: afterPageId, notebookId: notebookId), let notebook = first.page.notebook else { return nil }
        // An empty block already waiting there takes the text.
        let waiting = first.others.first { $0.textContent?.text.isEmpty == true }
        let topOnNew = MacDocPageLayout.normalizedTopMargin(pageHeight: notebook.pageSize.pointSize.height)

        func room(_ size: CGSize, from y: Double) -> (width: CGFloat, height: CGFloat) {
            (max(40, size.width - 2 * MacDocPageLayout.horizontalMargin),
             max(40, size.height * (1 - y) - MacDocPageLayout.topMargin - bottomPadding))
        }
        var chunks: [(text: NSAttributedString, offset: Int)] = [], offset = 0
        while offset < overflow.length {
            let left = overflow.attributedSubstring(from: NSRange(location: offset, length: overflow.length - offset))
            let room = chunks.isEmpty
                ? room(first.page.pageSize.pointSize, from: waiting?.normalizedY ?? first.y)
                : room(notebook.pageSize.pointSize, from: topOnNew)
            guard let cut = cut(left, width: room.width, available: room.height) else { chunks.append((left, offset)); break }
            chunks.append((left.attributedSubstring(from: NSRange(location: 0, length: cut.end)), offset))
            offset += cut.next
        }
        var more: [Page] = []
        if chunks.count > 1 {
            guard let made = try? storage.createPages(
                chunks.count - 1, in: notebook, after: first.page.pageNumber,
                pageSize: notebook.pageSize, backgroundTemplate: notebook.defaultTemplate
            ), made.count == chunks.count - 1 else { return nil }
            more = made
        }

        var last: UUID?
        for (index, chunk) in chunks.enumerated() {
            let page = index == 0 ? first.page : more[index - 1], size = page.pageSize.pointSize
            let y = index == 0 ? waiting?.normalizedY ?? first.y : topOnNew
            let height = min(1 - y, Double((height(of: chunk.text, width: room(size, from: y).width) + bottomPadding) / size.height))
            if index == 0, let waiting, let content = waiting.textContent {
                commit(attributed: chunk.text, into: content)
                waiting.normalizedHeight = height
                waiting.updatedAt = Date()
                last = waiting.id
                continue
            }
            let element = PageElement(
                id: UUID(),
                pageId: page.id,
                notebookId: notebookId,
                kind: .text,
                normalizedX: MacDocPageLayout.normalizedHorizontalMargin(pageWidth: size.width),
                normalizedY: y,
                normalizedWidth: MacDocPageLayout.normalizedContentWidth(pageWidth: size.width),
                normalizedHeight: height,
                zIndex: index == 0 ? (first.others.map(\.zIndex).max() ?? 0) + 1 : 1
            )
            element.textContent = TextContent(
                text: chunk.text.string,
                source: source,
                size: .body,
                attributedTextData: MacRichTextCodec.encode(chunk.text)
            )
            context.insert(element)
            last = element.id
        }
        thenKeep()
        try? context.save()
        return last.map { ($0, chunks.last?.offset ?? 0) }
    }

    private static func findSplitIndex(
        attributed: NSAttributedString,
        width: CGFloat,
        available: CGFloat
    ) -> Int {
        var lo = 1
        var hi = min(attributed.length, mostOnAPage)
        var best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            let prefix = attributed.attributedSubstring(from: NSRange(location: 0, length: mid))
            let h = ceil(prefix.boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            ).height)
            if h <= available {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return best
    }

    /// Walks backwards (UTF-16 domain, matching `findSplitIndex`) looking
    /// for the nearest newline, then the nearest whitespace, within a
    /// 120-unit window. Returning UTF-16 offsets keeps the split ranges
    /// aligned with `NSAttributedString` — mixing in `Character` indices
    /// drifts on emoji and can cut a surrogate pair in half.
    private static func snapToBoundary(_ s: String, near index: Int) -> Int {
        let ns = s as NSString
        let safeIdx = min(max(0, index), ns.length)
        let windowStart = max(0, safeIdx - 120)
        var whitespaceCandidate: Int?
        var i = safeIdx - 1
        while i >= windowStart {
            let ch = ns.character(at: i)
            if ch == 0x0A { return i + 1 }
            if whitespaceCandidate == nil,
               let scalar = Unicode.Scalar(ch),
               CharacterSet.whitespaces.contains(scalar) {
                whitespaceCandidate = i + 1
            }
            i -= 1
        }
        return whitespaceCandidate ?? safeIdx
    }
}
