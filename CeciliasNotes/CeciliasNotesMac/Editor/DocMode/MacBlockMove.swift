import SwiftData
import SwiftUI

/// Where the blocks and pages are on screen, for dropping one between others.
@MainActor
final class MacBlockPlaces {
    static let space = "macDocPages"
    var blocks: [UUID: CGRect] = [:]
    var pages: [UUID: CGRect] = [:]
}

/// Moves a block up or down the column, and onto other pages.
@MainActor
enum MacBlockMove {
    static func canMove(_ element: PageElement) -> Bool {
        switch element.kind {
        case .image, .shape, .stickyNote: return true
        case .audio:
            guard case .voiceMemo(let recording) = MacRecordingSession.shared.mode else { return true }
            return recording.audioElementId != element.id
        case .text, .stroke, .pdfPage, .highlight: return false
        }
    }

    /// Sideways along a recording seeks; up or down carries it.
    static func carries(_ drag: CGSize) -> Bool {
        abs(drag.height) > 24 || (abs(drag.height) > 6 && abs(drag.height) > abs(drag.width))
    }

    /// What a page shows, top to bottom.
    static func blocks(on pageId: UUID) -> [PageElement] {
        let descriptor = FetchDescriptor<PageElement>(
            predicate: #Predicate { $0.pageId == pageId && $0.deletedAt == nil },
            sortBy: [SortDescriptor(\.normalizedY), SortDescriptor(\.normalizedX), SortDescriptor(\.zIndex)]
        )
        return ((try? StorageService.shared.context.fetch(descriptor)) ?? []).filter { $0.kind != .stroke }
    }

    /// Dropped with its middle at `y`.
    static func drop(_ element: PageElement, at y: CGFloat, places: MacBlockPlaces, undo: UndoManager?) {
        guard let page = places.pages.min(by: { distance(y, $0.value) < distance(y, $1.value) })?.key else { return }
        let others = blocks(on: page).filter { $0.id != element.id }
        let index = others.firstIndex { (places.blocks[$0.id]?.midY ?? -.infinity) > y } ?? others.count
        place(element, on: page, at: index, undo: undo)
    }

    private static func distance(_ y: CGFloat, _ frame: CGRect) -> CGFloat {
        max(frame.minY - y, y - frame.maxY, 0)
    }

    /// One place up (-1) or down (1), going on to the next page at the end.
    static func step(_ element: PageElement, by step: Int, pages: [Page], undo: UndoManager?) {
        guard let target = stepTarget(element, by: step, pages: pages) else { return }
        place(element, on: target.page, at: target.index, undo: undo)
    }

    static func stepTarget(_ element: PageElement, by step: Int, pages: [Page]) -> (page: UUID, index: Int)? {
        let here = blocks(on: element.pageId)
        guard let index = here.firstIndex(where: { $0.id == element.id }),
              let page = pages.firstIndex(where: { $0.id == element.pageId }) else { return nil }
        if here.indices.contains(index + step) { return (element.pageId, index + step) }
        guard pages.indices.contains(page + step) else { return nil }
        let next = pages[page + step].id
        return (next, step > 0 ? 0 : blocks(on: next).count)
    }

    /// Put it at `index` among the page's other blocks.
    static func place(_ element: PageElement, on pageId: UUID, at index: Int, undo: UndoManager?) {
        let oldPage = element.pageId
        let here = blocks(on: pageId)
        if oldPage == pageId, here.firstIndex(where: { $0.id == element.id }) == index { return }
        let others = here.filter { $0.id != element.id }
        let index = min(max(0, index), others.count)
        let before = spots(others + [element])

        let previous = index > 0 ? others[index - 1] : nil
        var y = previous.map { $0.normalizedY + $0.normalizedHeight + 0.01 } ?? 0.05
        // Words and recordings below are moved out of the way; a picture stays.
        if index < others.count, y >= others[index].normalizedY, !spansPage(others[index]) {
            y = ((previous?.normalizedY ?? 0) + others[index].normalizedY) / 2
        }
        y = min(y, 0.95)
        if let previous, y <= previous.normalizedY { y = previous.normalizedY + 0.001 }
        element.pageId = pageId
        element.normalizedY = y

        var last = y, bottom = element.kind == .audio ? y + element.normalizedHeight : y
        for other in others[index...] {
            let spansPage = spansPage(other)
            if other.normalizedY <= last || (spansPage && other.normalizedY < bottom - 0.005) {
                other.normalizedY = max(last + 0.001, min(0.92, spansPage ? bottom + 0.01 : last + 0.001))
                other.updatedAt = Date()
            }
            last = other.normalizedY
            if spansPage { bottom = max(bottom, last + other.normalizedHeight) }
        }
        finish(element, pages: [oldPage, pageId])
        register(before, element: element, undo: undo)
    }

    private static func spansPage(_ element: PageElement) -> Bool { element.kind == .text || element.kind == .audio }

    // MARK: - Undo

    private typealias Spot = (id: UUID, page: UUID, y: Double)

    private static func spots(_ elements: [PageElement]) -> [Spot] {
        elements.map { ($0.id, $0.pageId, $0.normalizedY) }
    }

    private static func register(_ spots: [Spot], element: PageElement, undo: UndoManager?) {
        guard let undo else { return }
        undo.registerUndo(withTarget: StorageService.shared) { storage in
            MainActor.assumeIsolated {
                var now: [Spot] = [], pages: Set<UUID> = []
                for spot in spots {
                    let id = spot.id
                    guard let item = try? storage.context.fetch(FetchDescriptor<PageElement>(predicate: #Predicate { $0.id == id })).first else { continue }
                    now.append((item.id, item.pageId, item.normalizedY))
                    pages.formUnion([item.pageId, spot.page])
                    item.pageId = spot.page
                    item.normalizedY = spot.y
                    item.updatedAt = Date()
                }
                finish(element, pages: pages)
                register(now, element: element, undo: undo)
            }
        }
        undo.setActionName("Move")
    }

    private static func finish(_ element: PageElement, pages: Set<UUID>) {
        let context = StorageService.shared.context
        element.updatedAt = Date()
        for page in pages {
            Page.clearInkbookStash(forPageId: page, context: context)
            StrokeCommit.stampPage(pageId: page, context: context)
        }
        try? context.save()
        NotebookOriginRecorder.markNotebookModified(notebookId: element.notebookId, context: context)
        MultipeerNotebookHint.broadcastNotebookChanged(notebookId: element.notebookId)
    }
}

/// Drag a block up or down to move it.
struct MacMovableBlock: ViewModifier {
    let element: PageElement
    let places: MacBlockPlaces
    let isEditing: Bool
    @Binding var carried: UUID?
    @State private var offset: CGFloat = 0
    @Environment(\.undoManager) private var undoManager

    func body(content: Content) -> some View {
        content
            .offset(y: offset)
            .opacity(offset == 0 ? 1 : 0.85)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(MacBlockPlaces.space)) } action: {
                places.blocks[element.id] = $0
            }
            .onDisappear { places.blocks[element.id] = nil }
            .simultaneousGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .named(MacBlockPlaces.space))
                    .onChanged { drag in
                        if carried != element.id {
                            guard carried == nil, MacBlockMove.carries(drag.translation) else { return }
                            carried = element.id
                        }
                        offset = drag.translation.height
                    }
                    .onEnded { drag in
                        guard carried == element.id else { return }
                        carried = nil
                        offset = 0
                        guard let frame = places.blocks[element.id] else { return }
                        MacBlockMove.drop(element, at: frame.midY + drag.translation.height, places: places, undo: undoManager)
                    },
                including: !isEditing && MacBlockMove.canMove(element) ? .all : .subviews
            )
    }
}
