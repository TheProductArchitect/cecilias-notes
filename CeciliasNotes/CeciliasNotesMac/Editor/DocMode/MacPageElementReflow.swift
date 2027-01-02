import Foundation
import SwiftData

/// The Mac shows a page as one column. Where things sit on the paper is
/// decided on the device they were placed on, so the only thing moved here
/// is text that other text has grown over.
@MainActor
enum MacPageElementReflow {
    static func makeRoom(onPage pageId: UUID) {
        let context = StorageService.shared.context
        let descriptor = FetchDescriptor<PageElement>(
            predicate: #Predicate<PageElement> { $0.pageId == pageId && $0.deletedAt == nil },
            sortBy: [SortDescriptor(\.normalizedY), SortDescriptor(\.zIndex)]
        )
        // Text and recordings span the page; the rest is placed by hand.
        let column = ((try? context.fetch(descriptor)) ?? []).filter { $0.kind == .text || $0.kind == .audio }
        var bottom = 0.0, changed = false, grown: [PageElement] = []
        for element in column {
            if element.normalizedY < bottom - 0.005 {
                changed = true
                element.updatedAt = Date()
                // No room left here: on to the next page, whole.
                if bottom + 0.02 > 0.85,
                   let spot = MacTextElementSplitter.spot(after: pageId, notebookId: element.notebookId) {
                    element.pageId = spot.page.id
                    element.normalizedY = spot.y
                    try? context.save()
                    grown.append(element)
                    continue
                }
                element.normalizedY = min(0.92, bottom + 0.02)
                grown.append(element)
            }
            bottom = max(bottom, element.normalizedY + element.normalizedHeight)
        }
        if changed {
            Page.clearInkbookStash(forPageId: pageId, context: context)
            try? context.save()
        }
        for element in grown {
            guard let content = element.textContent, let page = StorageService.shared.fetchPage(id: element.pageId),
                  let split = MacTextElementSplitter.splitIfNeeded(
                      element: element, content: content, pageSize: page.pageSize.pointSize, originY: top(of: element)
                  ) else { continue }
            MacRecordingSession.shared.retargetIfWriting(
                from: element.id, to: split.continuationElementId, consumedUTF16: split.overflowStartUTF16
            )
        }
        if !grown.isEmpty { NotificationCenter.default.post(name: .textElementsChanged, object: nil) }
    }

    /// Top edge of an element in page points.
    static func top(of element: PageElement) -> CGFloat {
        CGFloat(element.normalizedY) * pageHeight(element.pageId)
    }

    /// Bottom of the usable content area on a page, in page points.
    static func contentBottomPoints(pageId: UUID) -> CGFloat {
        pageHeight(pageId) - MacDocPageLayout.topMargin
    }

    private static func pageHeight(_ pageId: UUID) -> CGFloat {
        StorageService.shared.fetchPage(id: pageId)?.pageSize.pointSize.height ?? PageSize.a4.pointSize.height
    }
}
