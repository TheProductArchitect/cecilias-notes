import Foundation
import PencilKit
import SwiftData

/// Lasting target for undo steps: `UndoManager` drops steps whose target
/// is gone, and canvases come and go while scrolling.
final class LassoUndoAnchor {
    @MainActor static let shared = LassoUndoAnchor()
    private init() {}
}

/// Undo plumbing for lasso group transforms (move / resize /
/// rotate). Unlike `PageElementUndo` (a boolean deletedAt toggle),
/// a transform mutates continuous geometry — and the commit path
/// clamps to page bounds, so "apply the inverse transform" would
/// drift at the edges. Snapshots are exact: capture every affected
/// element's geometry (and stroke bytes for stroke elements) before
/// and after the op, undo = write back the before-state, redo = the
/// after-state.
///
/// Recorded in `EditHistory`.
@MainActor
enum LassoTransformUndo {

    struct ElementSnapshot: Equatable {
        let elementId: UUID
        let kind: ElementKind
        let pageId: UUID
        let normalizedX: Double
        let normalizedY: Double
        let normalizedWidth: Double
        let normalizedHeight: Double
        let rotation: Double
        /// Stroke elements only — full PKDrawing bytes. Geometry
        /// fields above are captured but unused for strokes (their
        /// element rect is the whole-page singleton).
        let strokeData: Data?
        /// Text and sticky notes only.
        let text: String?
        let attributedText: Data?
        let deletedAt: Date?
    }

    /// Snapshot the current state of the given elements. Call once
    /// BEFORE the transform mutates them and once AFTER.
    static func capture(
        elementIds: [UUID],
        context: ModelContext
    ) -> [ElementSnapshot] {
        var out: [ElementSnapshot] = []
        out.reserveCapacity(elementIds.count)
        for id in elementIds {
            let descriptor = FetchDescriptor<PageElement>(
                predicate: #Predicate<PageElement> { $0.id == id }
            )
            guard let el = (try? context.fetch(descriptor))?.first else { continue }
            out.append(ElementSnapshot(
                elementId: id,
                kind: el.kind,
                pageId: el.pageId,
                normalizedX: el.normalizedX,
                normalizedY: el.normalizedY,
                normalizedWidth: el.normalizedWidth,
                normalizedHeight: el.normalizedHeight,
                rotation: el.rotation,
                strokeData: el.kind == .stroke ? el.strokeContent?.strokeData : nil,
                text: el.textContent?.text ?? el.stickyNoteContent?.text,
                attributedText: el.textContent?.attributedTextData,
                deletedAt: el.deletedAt
            ))
        }
        return out
    }

    /// Convenience for single-element direct-manipulation commits
    /// (an element's own drag / resize / rotate handles, as opposed
    /// to the lasso chrome): capture the before-state, run the
    /// mutation, capture the after-state, register.
    static func withUndo(
        elementId: UUID,
        actionName: String,
        _ mutate: () -> Void
    ) {
        let context = StorageService.shared.context
        let before = capture(elementIds: [elementId], context: context)
        mutate()
        let after = capture(elementIds: [elementId], context: context)
        // Thumbnails key on `page.updatedAt`; element mutations that
        // only stamped `element.updatedAt` left the strip thumbnail
        // stale (visible now that thumbnails composite image
        // elements). One stamp here covers every per-element
        // move/resize/rotate commit.
        if before != after, let pageId = after.first?.pageId {
            StrokeCommit.stampPage(pageId: pageId, context: context)
        }
        register(
            before: before,
            after: after,
            actionName: actionName
        )
    }

    /// Register the undo step for a committed transform. `before`
    /// and `after` must cover the same element set.
    static func register(
        before: [ElementSnapshot],
        after: [ElementSnapshot],
        actionName: String
    ) {
        guard !before.isEmpty, let manager = EditHistory.current else { return }
        // No-op commits (pinch ended at scale 1, drag clamped back to
        // the start) shouldn't burn an undo step.
        guard before != after else { return }
        registerApply(
            state: before, opposite: after,
            manager: manager, anchor: LassoUndoAnchor.shared, actionName: actionName
        )
    }

    /// Recursive register: applying `state` re-registers with the
    /// roles swapped so undo/redo ping-pongs. Runs synchronously
    /// inside the undo invocation — same reasoning as
    /// `PageElementUndo.registerToggle` (a deferred re-register
    /// would land on the undo stack instead of the redo stack).
    private static func registerApply(
        state: [ElementSnapshot],
        opposite: [ElementSnapshot],
        manager: UndoManager,
        anchor: AnyObject,
        actionName: String
    ) {
        manager.registerUndo(withTarget: anchor) { anchorRef in
            MainActor.assumeIsolated {
                registerApply(
                    state: opposite, opposite: state,
                    manager: manager, anchor: anchorRef, actionName: actionName
                )
                apply(state)
            }
        }
        manager.setActionName(actionName)
    }

    /// A page has one ink element. Drawing after all ink was deleted made a
    /// new one; when the old one comes back, move the newer ink into it.
    private static func absorbOtherInk(
        into element: PageElement, content: StrokeContent, context: ModelContext
    ) {
        let pageId = element.pageId, elementId = element.id
        let descriptor = FetchDescriptor<PageElement>(
            predicate: #Predicate { $0.pageId == pageId && $0.id != elementId && $0.deletedAt == nil }
        )
        for other in (try? context.fetch(descriptor)) ?? [] where other.kind == .stroke {
            if let data = other.strokeContent?.strokeData, let ink = try? PKDrawing(data: data), !ink.strokes.isEmpty,
               let own = try? PKDrawing(data: content.strokeData) {
                content.strokeData = own.appending(ink).dataRepresentation()
            }
            context.delete(other)
        }
    }

    /// Write a snapshot set back to the model, refresh caches and
    /// overlays, and drop the (now misplaced) selection chrome.
    private static func apply(_ snapshots: [ElementSnapshot]) {
        let context = StorageService.shared.context
        var strokePageIds: Set<UUID> = []
        var kinds: Set<ElementKind> = []
        for snap in snapshots {
            let id = snap.elementId
            let descriptor = FetchDescriptor<PageElement>(
                predicate: #Predicate<PageElement> { $0.id == id }
            )
            guard let el = (try? context.fetch(descriptor))?.first else { continue }
            el.pageId           = snap.pageId
            el.normalizedX      = snap.normalizedX
            el.normalizedY      = snap.normalizedY
            el.normalizedWidth  = snap.normalizedWidth
            el.normalizedHeight = snap.normalizedHeight
            el.rotation         = snap.rotation
            el.updatedAt        = Date()
            el.deletedAt        = snap.deletedAt
            if let text = snap.text {
                el.textContent?.attributedTextData = snap.attributedText
                el.textContent?.text = text
                el.stickyNoteContent?.text = text
            }
            if let data = snap.strokeData, let content = el.strokeContent {
                content.strokeData = data
                content.updatedAt  = Date()
                if snap.deletedAt == nil {
                    absorbOtherInk(into: el, content: content, context: context)
                    if let drawing = try? PKDrawing(data: content.strokeData) {
                        StrokeCache.shared.cache(drawing, forPage: snap.pageId)
                    }
                } else {
                    StrokeCache.shared.invalidate(pageId: snap.pageId)
                }
                StrokeCommit.stampPage(pageId: snap.pageId, context: context)
                strokePageIds.insert(snap.pageId)
            }
            kinds.insert(snap.kind)
        }
        do {
            try context.save()
        } catch {
            #if DEBUG
            dlog("[Undo] transform snapshot apply SAVE FAILED: \(error)")
            #endif
        }
        // Overlay + canvas refresh, mirroring LassoGroupOps.
        for kind in kinds {
            switch kind {
            case .shape:
                NotificationCenter.default.post(name: .shapeElementsChanged, object: nil)
            case .stickyNote:
                NotificationCenter.default.post(name: .stickyNotesChanged, object: nil)
            case .text:
                NotificationCenter.default.post(name: .textElementsChanged, object: nil)
            case .image:
                NotificationCenter.default.post(name: .mediaAttachmentsChanged, object: nil)
            case .audio:
                NotificationCenter.default.post(name: .audioElementsChanged, object: nil)
            case .highlight:
                NotificationCenter.default.post(name: .highlightElementsChanged, object: nil)
            case .stroke, .pdfPage:
                break
            }
        }
        if !strokePageIds.isEmpty {
            NotificationCenter.default.post(
                name: .strokeContentRewritten,
                object: nil,
                userInfo: ["pageIds": Array(strokePageIds)]
            )
        }
        // The chrome's cached bounds no longer match the restored
        // geometry — clear rather than showing a box around nothing.
        LassoSelectionState.shared.clear()
        if let pageId = snapshots.first?.pageId { EditHistory.showPage?(pageId) }
    }
}
