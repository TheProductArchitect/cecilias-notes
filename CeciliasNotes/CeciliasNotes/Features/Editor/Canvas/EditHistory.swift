import Foundation
import PencilKit

/// Undo and redo for the open notebook: one list for all pages and all
/// kinds of edits, so undo always reverts the latest change.
@MainActor
enum EditHistory {
    /// The open editor's list (owned by `EditorViewModel`).
    static weak var current: UndoManager?
    /// Scrolls to a page changed by undo or redo, so the change is seen.
    static var showPage: ((UUID) -> Void)?

    /// Record an ink change. `restore` shows and saves a page's drawing;
    /// `currentInk` returns what the page holds now.
    static func recordInk(
        pageId: UUID,
        before: PKDrawing,
        after: PKDrawing,
        in history: UndoManager,
        currentInk: @escaping @MainActor (UUID) -> PKDrawing,
        restore: @escaping @MainActor (UUID, PKDrawing) -> Void
    ) {
        history.registerUndo(withTarget: LassoUndoAnchor.shared) { _ in
            MainActor.assumeIsolated {
                recordInk(
                    pageId: pageId, before: after, after: before, in: history,
                    currentInk: currentInk, restore: restore
                )
                restore(pageId, reverting(currentInk(pageId), from: after, to: before))
            }
        }
        history.setActionName("Ink")
    }

    /// `current` with the change `after` -> `before` applied. Strokes that
    /// arrived from another device in the meantime are kept.
    static func reverting(_ current: PKDrawing, from after: PKDrawing, to before: PKDrawing) -> PKDrawing {
        let known = Set(after.strokes.map(StrokeKey.init)).union(before.strokes.map(StrokeKey.init))
        let others = current.strokes.filter { !known.contains(StrokeKey($0)) }
        return others.isEmpty ? before : PKDrawing(strokes: before.strokes + others)
    }

    /// Whether a stroke that is in both drawings has another position.
    static func movesStrokes(from old: PKDrawing, to new: PKDrawing) -> Bool {
        let positions = Dictionary(old.strokes.map { (StrokeKey($0), $0.transform) }, uniquingKeysWith: { a, _ in a })
        return new.strokes.contains { stroke in
            positions[StrokeKey(stroke)].map { $0 != stroke.transform } ?? false
        }
    }

    private struct StrokeKey: Hashable {
        let created: Date
        let seed: UInt32
        init(_ stroke: PKStroke) {
            created = stroke.path.creationDate
            seed = stroke.randomSeed
        }
    }
}
