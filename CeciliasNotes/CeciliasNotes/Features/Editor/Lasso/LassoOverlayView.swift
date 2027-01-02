import PencilKit
import SwiftData
import SwiftUI
import UIKit

/// Per-page lasso surface. Mounted INSIDE the page renderer (NOT
/// at the editor level — the page's coordinate space already
/// matches the user's gesture, dodging the zoom/scroll translation
/// the editor-level alternative would need). Owns:
///
///   • The drag gesture that captures the freeform path or marquee
///     rectangle while `.lasso` is the active tool.
///   • The visual feedback (dashed accent path / dashed rect).
///   • Intersection testing on `.onEnded`. PageElement queries run
///     once per gesture — no per-frame fetch.
///   • The post-selection chrome (bounding box + delete badge +
///     corner-resize handles + rotation handle). Chrome stays
///     visible across tool changes and clears on tap-outside or
///     page change.
///
/// **Mounted per-page; selection clears when the active page
/// changes** — `LassoSelectionState` is page-scoped per the
/// architecture spec.
///
/// Ink follows the finger as an image while the canvas hides the
/// selected strokes; the stored strokes change on release.
struct LassoOverlayView: View {

    @ObservedObject var viewModel: EditorViewModel
    let pageId: UUID
    let coordinateSpace: PageCoordinateSpace
    @ObservedObject private var selection = LassoSelectionState.shared
    @ObservedObject private var modifierKeys = ModifierKeyObserver.shared
    @Environment(\.theme) private var theme
    @Environment(\.displayScale) private var displayScale

    private var modelContext: ModelContext {
        StorageService.shared.container.mainContext
    }
    private var pageSize: CGSize { coordinateSpace.baseSize }

    @State private var lassoPoints: [CGPoint] = []
    @State private var isDragging: Bool = false

    // Manipulation transient state — drives chrome preview during
    // a gesture so the user sees the bbox move/scale/rotate
    // before the model writes happen on `.onEnded`.
    @State private var dragOffset:    CGSize = .zero
    @State private var resizeTranslation: CGSize = .zero
    @State private var activeCorner: Corner = .bottomRight
    @State private var rotateAngle:   CGFloat = 0
    @State private var activeManipulation: Manipulation = .none

    private enum Manipulation { case none, drag, resize, rotate }

    /// Turns false when a gesture ends or the system cancels it.
    @GestureState private var isTouching = false

    /// Picture of the selected ink while it is being moved. After release
    /// it stays in place until the canvas has drawn the moved strokes.
    private struct InkPreview {
        let image: UIImage
        var restingRect: CGRect?
        var restingAngle: CGFloat = 0
    }
    @State private var inkPreview: InkPreview?

    /// Answers that need a database query, kept for one selection.
    private final class SelectionFacts {
        var version = -1
        var isLocked = false, isTextOnly = false, hasInk = false
    }
    @State private var facts = SelectionFacts()

    /// Which corner of the selection bbox the user is grabbing.
    /// Drives the resize gesture's anchor: the OPPOSITE corner
    /// stays fixed while the grabbed corner follows the finger.
    /// This matches every direct-manipulation tool the user
    /// already knows (Photos / Pages / Notability) where dragging
    /// the bottom-right corner outward grows the box rightward
    /// and downward while the top-left edge stays put.
    enum Corner: Equatable {
        case topLeft, topRight, bottomLeft, bottomRight

        /// The OPPOSITE-corner anchor point of `rect`, in `rect`'s
        /// coordinate space. The element-scale commit pivots
        /// around this point so the chrome preview and the
        /// committed positions agree.
        func anchor(in rect: CGRect) -> CGPoint {
            switch self {
            case .topLeft:     return CGPoint(x: rect.maxX, y: rect.maxY)
            case .topRight:    return CGPoint(x: rect.minX, y: rect.maxY)
            case .bottomLeft:  return CGPoint(x: rect.maxX, y: rect.minY)
            case .bottomRight: return CGPoint(x: rect.minX, y: rect.minY)
            }
        }
    }

    // MARK: - Body

    var body: some View {
        ZStack {
            // Capture layer — active only when the lasso tool is
            // selected AND no in-flight selection chrome owns the
            // gesture surface.
            if isLassoActive && !selectionForThisPage {
                lassoCaptureLayer
            }

            // In-flight lasso visual feedback.
            if isDragging, let path = currentLassoCGPath {
                Path(path)
                    .stroke(theme.accent,
                            style: StrokeStyle(lineWidth: 1.5,
                                               lineCap: .round,
                                               lineJoin: .round,
                                               dash: [6, 4]))
            }

            // Post-selection chrome. Visible whenever the singleton
            // says this page owns the selection — survives tool
            // changes per the spec.
            if selectionForThisPage {
                selectionChrome
            }
        }
        .frame(width: pageSize.width, height: pageSize.height,
               alignment: .topLeading)
        .allowsHitTesting(isLassoActive || selectionForThisPage)
        .onChange(of: isTouching) { _, touching in
            // Cancelled gestures don't get `onEnded`: put everything back.
            guard !touching else { return }
            DispatchQueue.main.async {
                if activeManipulation != .none { resetManipulation() }
            }
        }
        .onDisappear {
            if inkPreview != nil { resetManipulation() }
        }
        .onChange(of: viewModel.currentPage.id) { _, newId in
            // Page-scoped: navigating to a different page clears
            // the selection. The current page's overlay (now newId)
            // doesn't fire this onChange, so only "old" pages
            // observe the change and call clear once.
            if selection.pageId != nil && selection.pageId != newId {
                selection.clear()
            }
        }
    }

    // MARK: - Capture layer

    private var lassoCaptureLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(lassoGesture)
    }

    private var lassoGesture: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .local)
            .onChanged { value in
                if !isDragging {
                    isDragging = true
                    lassoPoints = [value.startLocation]
                }
                appendLassoPoint(value.location)
            }
            .onEnded { _ in
                isDragging = false
                guard let path = currentLassoCGPath else {
                    lassoPoints = []
                    return
                }
                commitSelection(from: path)
                lassoPoints = []
            }
    }

    private func appendLassoPoint(_ point: CGPoint) {
        // For freeform we sample at a coarse spacing so the path
        // doesn't explode on long drags; marquee only ever needs
        // first + last so we keep just those two.
        switch selection.mode {
        case .marquee:
            if lassoPoints.count >= 2 {
                lassoPoints[1] = point
            } else {
                lassoPoints.append(point)
            }
        case .freeform:
            if let last = lassoPoints.last {
                let dx = point.x - last.x
                let dy = point.y - last.y
                if dx * dx + dy * dy < 4 { return }   // ~2pt minimum spacing
            }
            lassoPoints.append(point)
        }
    }

    private var currentLassoCGPath: CGPath? {
        // A nearly straight swipe encloses nothing: use the rectangle it
        // spans.
        let mode = selection.mode == .freeform && LassoMath.isNearlyStraight(lassoPoints)
            ? .marquee : selection.mode
        return LassoMath.selectionPath(for: mode, points: lassoPoints)
    }

    // MARK: - Commit selection

    private func commitSelection(from path: CGPath) {
        // Flush any in-flight canvas drawings before the fetch.
        // canvasViewDrawingDidChange debounces persistence by ~1.2s;
        // a user who draws then immediately lassoes within that
        // window would otherwise see no strokes selected because
        // StrokeContent.strokeData hasn't been written yet.
        viewModel.canvasFlushAllHandler?()

        let lassoBBox = LassoMath.boundingBox(of: path)

        var elementIds:   Set<UUID> = []
        var partials:     [UUID: Set<Int>] = [:]
        var unionBounds:  CGRect? = nil
        // Point cloud feeding the freeform hugging outline —
        // sampled stroke points + (rotated) element corners. Only
        // collected in freeform mode; marquee keeps its rectangle.
        var hullInput:    [CGPoint] = []
        let wantsHull = selection.mode == .freeform

        // Fetch every element on this page once.
        let pid = pageId
        let descriptor = FetchDescriptor<PageElement>(
            predicate: #Predicate<PageElement> {
                $0.pageId == pid && $0.deletedAt == nil
            }
        )
        let elements = (try? modelContext.fetch(descriptor)) ?? []

        #if DEBUG
        dlog("[Lasso] commit mode=\(selection.mode) points=\(lassoPoints.count) bbox=\(lassoBBox) pageSize=\(pageSize) fetched=\(elements.count) elements")
        #endif

        // Highlights project through their parent PDF-page element —
        // their own normalizedX/Y/W/H are all zeros (see
        // `HighlightCommit`), so the generic rect path below would
        // test a degenerate rect at the page origin: never selected
        // by a normal lasso, spuriously selected by any lasso that
        // grazes (0,0). Build the same contentId → parent map the
        // highlight overlay uses for rendering.
        var pdfParentsByContentId: [UUID: PageElement] = [:]
        for element in elements where element.kind == .pdfPage {
            if let content = element.pdfPageContent {
                pdfParentsByContentId[content.id] = element
            }
        }

        for element in elements {
            switch element.kind {
            case .stroke:
                guard let content = element.strokeContent,
                      let drawing = try? PKDrawing(data: content.strokeData)
                else {
                    #if DEBUG
                    dlog("[Lasso]   stroke element \(element.id.uuidString.prefix(8)) — no content/decode failed")
                    #endif
                    continue
                }
                let strokes = drawing.strokes
                guard !strokes.isEmpty else { continue }

                var matchedIndices: Set<Int> = []
                var matchedBBoxes: [CGRect] = []
                for (i, stroke) in strokes.enumerated() {
                    let bbox = stroke.renderBounds
                    // Cheap reject — if the stroke's bbox doesn't
                    // intersect the lasso's bbox, skip the check.
                    if !bbox.intersects(lassoBBox) { continue }
                    if LassoMath.strokeInside(stroke, path: path) {
                        matchedIndices.insert(i)
                        matchedBBoxes.append(bbox)
                        if wantsHull {
                            // Sample the stroke's real path (coarse —
                            // the hull only needs the silhouette).
                            // `PKStrokePath` points are pre-transform;
                            // apply `stroke.transform` to land in the
                            // same page space as `renderBounds`.
                            var sampled = 0
                            for sp in stroke.path.interpolatedPoints(by: .distance(24)) {
                                hullInput.append(sp.location.applying(stroke.transform))
                                sampled += 1
                            }
                            if sampled < 2 {
                                // Dot-like stroke — fall back to its
                                // bbox corners so it still shapes
                                // the hull.
                                hullInput.append(contentsOf: [
                                    CGPoint(x: bbox.minX, y: bbox.minY),
                                    CGPoint(x: bbox.maxX, y: bbox.minY),
                                    CGPoint(x: bbox.maxX, y: bbox.maxY),
                                    CGPoint(x: bbox.minX, y: bbox.maxY),
                                ])
                            }
                        }
                    }
                }
                #if DEBUG
                let firstBBox = strokes.first?.renderBounds ?? .zero
                dlog("[Lasso]   stroke element \(element.id.uuidString.prefix(8)) strokes=\(strokes.count) matched=\(matchedIndices.count) firstStrokeBBox=\(firstBBox)")
                #endif
                if matchedIndices.isEmpty { continue }
                if matchedIndices.count == strokes.count {
                    // Whole stroke element — promote to elementIds.
                    elementIds.insert(element.id)
                } else {
                    partials[element.id] = matchedIndices
                }
                for bbox in matchedBBoxes { unionBounds = unionBounds?.union(bbox) ?? bbox }

            case .highlight:
                // Render rect comes from HighlightContent projected
                // through the parent PDF-page element — mirror the
                // projection in `HighlightElementsOverlayView.renderRect`.
                // Highlights are thin (underline / strikethrough), so
                // use the forgiving multi-sample rule like shapes.
                guard let content = element.highlightContent,
                      let parent = pdfParentsByContentId[content.pdfPageContentId]
                else { continue }
                let rect = highlightRectInPagePoints(content: content, parent: parent)
                let hit = LassoMath.shapeSubstantiallyInside(rect, in: path)
                #if DEBUG
                dlog("[Lasso]   highlight element \(element.id.uuidString.prefix(8)) rect=\(rect) contained=\(hit)")
                #endif
                if hit {
                    elementIds.insert(element.id)
                    unionBounds = unionBounds?.union(rect) ?? rect
                    if wantsHull { hullInput.append(contentsOf: rectCorners(rect)) }
                }

            default:
                let rect = elementRectInPagePoints(element)
                // Degenerate rect (zero width or height) — nothing
                // visible to select; the centre test on a zero rect
                // at the origin would otherwise fire for any lasso
                // touching the page's top-left corner.
                guard rect.width > 0, rect.height > 0 else { continue }
                let centre = CGPoint(x: rect.midX, y: rect.midY)
                // Shape elements use a more forgiving rule — five
                // sample points (corners + centre) and a 10% area
                // threshold — because shapes are often thin (a
                // single line, a narrow rectangle) and the
                // centre-inside check missed lassos that clearly
                // envelop the shape but graze its centre point.
                // Device logs from 2026-06-22 showed the user
                // lassoing over shapes that fell juuuuust outside
                // the 25% rule; user-impact called it out as
                // "shapes can't be deleted with the delete icon".
                let hit: Bool
                if element.kind == .shape {
                    hit = LassoMath.shapeSubstantiallyInside(rect, in: path)
                } else {
                    hit = LassoMath.rectSubstantiallyInside(rect, in: path)
                }
                #if DEBUG
                dlog("[Lasso]   \(element.kind) element \(element.id.uuidString.prefix(8)) rect=\(rect) centre=\(centre) contained=\(hit)")
                #endif
                if hit {
                    elementIds.insert(element.id)
                    unionBounds = unionBounds?.union(rect) ?? rect
                    if wantsHull {
                        // Corners rotated around the rect centre so a
                        // rotated shape/image contributes its true
                        // footprint, not its unrotated frame.
                        if abs(element.rotation) > 0.001 {
                            let t = LassoMath.rotation(
                                angle: element.rotation,
                                around: CGPoint(x: rect.midX, y: rect.midY)
                            )
                            hullInput.append(contentsOf: rectCorners(rect).map { $0.applying(t) })
                        } else {
                            hullInput.append(contentsOf: rectCorners(rect))
                        }
                    }
                }
            }
        }

        #if DEBUG
        dlog("[Lasso] result — wholeElements=\(elementIds.count) partialStrokeElements=\(partials.count)")
        #endif

        selection.setSelection(
            elementIds: elementIds,
            partialStrokes: partials,
            pageId: pageId,
            bounds: (unionBounds ?? .zero).intersection(CGRect(origin: .zero, size: pageSize)),
            hull: wantsHull ? LassoMath.convexHull(hullInput) : []
        )
    }

    private func rectCorners(_ rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.maxY),
         CGPoint(x: rect.minX, y: rect.maxY)]
    }

    private func elementRectInPagePoints(_ element: PageElement) -> CGRect {
        CGRect(
            x: element.normalizedX * pageSize.width,
            y: element.normalizedY * pageSize.height,
            width:  element.normalizedWidth  * pageSize.width,
            height: element.normalizedHeight * pageSize.height
        )
    }

    /// Same composition as `HighlightElementsOverlayView.renderRect`:
    /// the highlight's rect is normalised to the PDF page, the parent
    /// PDF element's rect is normalised to the canvas page.
    private func highlightRectInPagePoints(
        content: HighlightContent,
        parent: PageElement
    ) -> CGRect {
        let normX = parent.normalizedX + content.rectOriginX * parent.normalizedWidth
        let normY = parent.normalizedY + content.rectOriginY * parent.normalizedHeight
        let normW = content.rectWidth  * parent.normalizedWidth
        let normH = content.rectHeight * parent.normalizedHeight
        return CGRect(
            x: normX * pageSize.width,
            y: normY * pageSize.height,
            width:  normW * pageSize.width,
            height: normH * pageSize.height
        )
    }

    // MARK: - Selection chrome

    private var selectionForThisPage: Bool {
        selection.hasSelection && selection.pageId == pageId
    }

    private var isLassoActive: Bool {
        viewModel.selectedTool.isLassoMode
    }

    @ViewBuilder
    private var selectionChrome: some View {
        let base = selection.selectionBounds
        let displayed = chromeDisplayRect(base: base)
        let locked = selectionIsLocked()

        ZStack {
            // Background tap-outside-to-clear. Covers the whole
            // page area but only matters when the user taps
            // OUTSIDE the chrome's interactive zones.
            Color.clear
                .contentShape(Rectangle())
                .frame(width: pageSize.width, height: pageSize.height)
                .onTapGesture { selection.clear() }

            if let inkPreview {
                let rect = inkPreview.restingRect ?? displayed
                Image(uiImage: inkPreview.image)
                    .resizable()
                    .frame(width: rect.width, height: rect.height)
                    .rotationEffect(.radians(inkPreview.restingRect == nil ? rotateAngle : inkPreview.restingAngle))
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
            }

            // Bbox. For unlocked selections it carries the body
            // drag gesture; for locked selections (e.g. PDF page
            // elements that fill the page) it's tap-to-clear
            // instead — dragging the box would create a false
            // promise of movement that the model rejects, leaving
            // the chrome stranded mid-air while the element snaps
            // back. Tap-to-clear also gives the user a way out
            // when the chrome covers the whole page and the
            // background-clear layer is fully occluded.
            Group {
                if locked {
                    Rectangle()
                        .strokeBorder(theme.accent,
                                      style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                        .background(theme.accent.opacity(0.05))
                        .frame(width: displayed.width, height: displayed.height)
                        .contentShape(Rectangle())
                        .position(x: displayed.midX, y: displayed.midY)
                        .onTapGesture { selection.clear() }
                } else {
                    // Freeform selections carry a convex hull of the
                    // selected content — draw that hugging outline
                    // instead of the axis-aligned box ("it doesn't
                    // make sense to have a rectangle bounding box to
                    // represent a freeform selection"). Handles,
                    // badge, and the drag hit-area still use the
                    // rect: the hull is the visual, not the gesture
                    // surface. Marquee (and degenerate hulls) fall
                    // back to the rectangle.
                    Group {
                        if let hull = hullLocalPath(displayed: displayed) {
                            ZStack {
                                hull.fill(theme.accent.opacity(0.05))
                                hull.stroke(theme.accent,
                                            style: StrokeStyle(lineWidth: 1.5,
                                                               lineJoin: .round,
                                                               dash: [4, 3]))
                            }
                        } else {
                            Rectangle()
                                .strokeBorder(theme.accent,
                                              style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                                .background(theme.accent.opacity(0.05))
                        }
                    }
                    .frame(width: displayed.width, height: displayed.height)
                    .contentShape(Rectangle())
                    // Rotation BEFORE .position — after it, the effect
                    // anchors on the overlay's own coordinate origin
                    // (visually the page centre) and the selection
                    // chrome ORBITS instead of spinning in place. Same
                    // bug class as the aedf390 element-rotation fix;
                    // this stroke-selection site was the one missed.
                    .rotationEffect(.radians(rotateAngle))
                    .position(x: displayed.midX, y: displayed.midY)
                    .gesture(bodyDragGesture)
                }
            }

            // Delete badge — anchored OUTSIDE the bbox at the
            // top-right corner so it can't overlap with the
            // bottom-right resize handle (it used to sit at
            // `(maxX, maxY)`, same coordinate as the corner
            // handle, and the 44pt hit target swallowed taps
            // intended for the resize handle).
            //
            // Hidden during rotation because the rest of the
            // chrome is hidden too — leaving just the delete
            // floating at an unrotated corner would look broken.
            if activeManipulation != .rotate {
                // Place the delete badge OUTSIDE the chrome's top-
                // right corner by default, but clamp the centre so
                // the 44pt hit target stays fully inside the page.
                // Without the clamp the badge floats into the
                // gutter beside the notebook (or above the masthead)
                // and the user can't tap it.
                let badgeRadius: CGFloat = 22
                let badgeGap: CGFloat = 24
                // Prefer OUTSIDE the top-right corner. But when the
                // bbox reaches the page's right edge (full-width text
                // selections), the old right-edge clamp parked the
                // badge exactly where the floating tool palette
                // hovers over the page — the palette swallowed the
                // tap and the selection was effectively undeletable.
                // Mirror to the LEFT of the bbox instead; the left
                // edge has no palette.
                let idealX = displayed.maxX + badgeGap
                let badgeX = idealX <= pageSize.width - badgeRadius
                    ? max(badgeRadius, idealX)
                    : max(badgeRadius,
                          min(pageSize.width - badgeRadius,
                              displayed.minX - badgeGap))
                let badgeY = max(badgeRadius,
                                 min(pageSize.height - badgeRadius,
                                     displayed.minY - 24))
                Button {
                    viewModel.canvasFlushAllHandler?()
                    LassoGroupOps.delete(selection: selection,
                                         context: modelContext)
                } label: {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(theme.accent)
                        .background(Circle().fill(theme.surfaceElevated))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("trash.circle.fill")
                .position(x: badgeX, y: badgeY)
            }

            // Resize + rotation chrome — hidden for locked
            // selections (their dimensions are pinned, the handles
            // would either no-op or lie about the result).
            // Also hidden mid-rotation: the corner handles are
            // anchored to the unrotated bbox corners, so they
            // visibly desync from the rotated dashed rectangle
            // and confuse the user about where to grab next.
            if !locked, activeManipulation != .rotate {
                cornerHandle(corner: .topLeft,
                             at: CGPoint(x: displayed.minX, y: displayed.minY))
                cornerHandle(corner: .topRight,
                             at: CGPoint(x: displayed.maxX, y: displayed.minY))
                cornerHandle(corner: .bottomLeft,
                             at: CGPoint(x: displayed.minX, y: displayed.maxY))
                cornerHandle(corner: .bottomRight,
                             at: CGPoint(x: displayed.maxX, y: displayed.maxY))
            }
            // Rotation knob stays visible — it follows the rotated
            // bbox by computing the rotated "top of the box" point
            // directly, so the user can keep dragging from the
            // same conceptual handle as the rectangle spins.
            if !locked {
                rotationHandle(displayed: displayed)
            }
        }
    }

    /// True when the selection contains any element whose
    /// dimensions are pinned (currently: `.pdfPage` filling the
    /// full page). Locked selections can't be translated, scaled,
    /// or rotated — every move would clamp back, so we hide the
    /// manipulation chrome and switch the bbox tap action from
    /// "drag" to "clear selection."
    private func selectionIsLocked() -> Bool { currentFacts().isLocked }

    private func currentFacts() -> SelectionFacts {
        guard facts.version != selection.selectionVersion else { return facts }
        facts.version = selection.selectionVersion
        let kinds: [(kind: ElementKind, fillsPage: Bool)] = selection.selectedElementIds.compactMap { id in
            let descriptor = FetchDescriptor<PageElement>(
                predicate: #Predicate<PageElement> { $0.id == id }
            )
            guard let el = (try? modelContext.fetch(descriptor))?.first else { return nil }
            return (el.kind, el.normalizedWidth >= 0.999 && el.normalizedHeight >= 0.999)
        }
        let onlyWholeElements = selection.partialStrokeSelections.isEmpty && !kinds.isEmpty
        // Highlights belong to the PDF text under them, so a selection of
        // only highlights can be deleted but not moved.
        facts.isLocked = onlyWholeElements
            && (kinds.contains { $0.kind == .pdfPage && $0.fillsPage } || kinds.allSatisfy { $0.kind == .highlight })
        facts.isTextOnly = onlyWholeElements && kinds.allSatisfy { $0.kind == .text }
        facts.hasInk = !selection.partialStrokeSelections.isEmpty || kinds.contains { $0.kind == .stroke }
        return facts
    }

    // MARK: - Live ink

    /// Call on every gesture update; does its work on the first.
    private func beginManipulation(_ kind: Manipulation) {
        guard activeManipulation == .none else { return }
        activeManipulation = kind
        inkPreview = nil
        LassoLiveDrag.shared.isManipulating = true
        guard currentFacts().hasInk else {
            NotificationCenter.default.post(
                name: .pageElementDragBegan, object: nil, userInfo: ["pageId": pageId]
            )
            return
        }
        viewModel.canvasFlushAllHandler?()
        let ink = viewModel.currentInk(forPage: pageId)
        let indices = selection.partialStrokeSelections.values.first ?? Set(ink.strokes.indices)
        let selected = PKDrawing(strokes: ink.strokes.enumerated()
            .filter { indices.contains($0.offset) }.map(\.element))
        // The canvas is always drawn in light mode.
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            inkPreview = InkPreview(image: selected.image(
                from: selection.selectionBounds,
                scale: displayScale * max(1, min(2, viewModel.zoomScale))
            ))
        }
        viewModel.hideStrokesHandler?(pageId, indices)
    }

    /// Call after the change is stored.
    private func endManipulation(restingAt rect: CGRect, angle: CGFloat = 0) {
        let hadInk = inkPreview != nil
        inkPreview?.restingRect = rect
        inkPreview?.restingAngle = angle
        resetManipulation(keepsPreview: true)
        guard hadInk else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            if activeManipulation == .none { inkPreview = nil }
        }
    }

    private func resetManipulation(keepsPreview: Bool = false) {
        viewModel.hideStrokesHandler?(pageId, nil)
        activeManipulation = .none
        dragOffset = .zero
        resizeTranslation = .zero
        rotateAngle = 0
        LassoLiveDrag.shared.reset()
        if !keepsPreview { inkPreview = nil }
    }

    /// Restrict an arbitrary rect so the chrome cannot extend past
    /// the page bounds. The selection bbox itself can legitimately
    /// land mid-drag at the edge — but rendering its border 100pt
    /// off-page shows the user an empty blue box hovering in the
    /// gutter beside the notebook, which they called out as broken.
    /// We still permit the chrome to *touch* the edge so the
    /// in-bounds case is unchanged.
    private func clampToPage(_ rect: CGRect) -> CGRect {
        let maxW = pageSize.width
        let maxH = pageSize.height
        var x = max(0, min(maxW, rect.minX))
        var y = max(0, min(maxH, rect.minY))
        let xEnd = max(0, min(maxW, rect.maxX))
        let yEnd = max(0, min(maxH, rect.maxY))
        let w = max(0, xEnd - x)
        let h = max(0, yEnd - y)
        // Preserve at least 1pt so SwiftUI doesn't collapse the
        // chrome into invisibility when the user drags right onto
        // the edge.
        if w < 1 { x = max(0, min(maxW - 1, x)); }
        if h < 1 { y = max(0, min(maxH - 1, y)); }
        return CGRect(x: x, y: y, width: max(1, w), height: max(1, h))
    }

    private func chromeDisplayRect(base: CGRect) -> CGRect {
        let raw = rawChromeDisplayRect(base: base)
        return clampToPage(raw)
    }

    /// The stored hull mapped into the displayed rect's LOCAL
    /// coordinate space (origin at the rect's top-left). The
    /// rect-to-rect map from the base selection bounds to the
    /// displayed rect carries the live drag offset and the
    /// anchored corner-resize for free — both manipulations are
    /// exactly that affine map. The rotation preview comes from
    /// the parent view's `rotationEffect`, which the hull path
    /// inherits by living inside the bbox-sized view. Returns nil
    /// for marquee selections / degenerate hulls (chrome falls
    /// back to the rectangle).
    private func hullLocalPath(displayed: CGRect) -> Path? {
        let pts = selection.hullPoints
        guard pts.count >= 3 else { return nil }
        let base = selection.selectionBounds
        guard base.width > 0.5, base.height > 0.5,
              displayed.width > 0.5, displayed.height > 0.5 else { return nil }
        let sx = displayed.width  / base.width
        let sy = displayed.height / base.height
        var path = Path()
        let mapped = pts.map {
            CGPoint(x: ($0.x - base.minX) * sx,
                    y: ($0.y - base.minY) * sy)
        }
        path.move(to: mapped[0])
        for p in mapped.dropFirst() { path.addLine(to: p) }
        path.closeSubpath()
        return path
    }

    private func rawChromeDisplayRect(base: CGRect) -> CGRect {
        switch activeManipulation {
        case .none:
            return base
        case .drag:
            return base.offsetBy(dx: dragOffset.width, dy: dragOffset.height)
        case .resize:
            // Opposite-corner anchor: the two edges that share the
            // grabbed corner follow the finger; the other two
            // stay fixed. Direct-manipulation behaviour every
            // direct-manipulation tool (Photos, Pages, Notability)
            // uses by default. The earlier center-anchored model
            // moved every edge symmetrically — pulling the bottom-
            // right corner outward also pushed the top-left edge
            // outward, which the user explicitly called out as
            // wrong: "expand the two edges the vertex is connected
            // to, not the whole thing."
            let dx = resizeTranslation.width
            let dy = resizeTranslation.height
            var x = base.minX, y = base.minY, w = base.width, h = base.height
            switch activeCorner {
            case .topLeft:
                x += dx; y += dy; w -= dx; h -= dy
            case .topRight:
                y += dy; w += dx; h -= dy
            case .bottomLeft:
                x += dx; w -= dx; h += dy
            case .bottomRight:
                w += dx; h += dy
            }
            // Clamp to a sane minimum without breaking the anchor:
            // if width / height would go below the minimum, pin
            // the dragged corner so the anchor edge stays put.
            let minSide: CGFloat = 20
            if w < minSide {
                if activeCorner == .topLeft || activeCorner == .bottomLeft {
                    x = base.maxX - minSide
                }
                w = minSide
            }
            if h < minSide {
                if activeCorner == .topLeft || activeCorner == .topRight {
                    y = base.maxY - minSide
                }
                h = minSide
            }
            return CGRect(x: x, y: y, width: w, height: h)
        case .rotate:
            return base
        }
    }

    // MARK: - Body drag

    private var bodyDragGesture: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(PageOverlaysContainer.dragSpace))
            .updating($isTouching) { _, touching, _ in touching = true }
            .onChanged { value in
                beginManipulation(.drag)
                // Constrain the chrome's apparent translation to the
                // axes the selection can actually commit. Text-only
                // selections can't move horizontally (text blocks span
                // the full content width and are pinned to the page
                // margin), so showing the box drifting on X creates a
                // false promise — the box snaps back to its column
                // when the user releases. Lock X when nothing in the
                // selection can move horizontally.
                let raw = value.translation
                let constrained = constrainTranslation(raw)
                dragOffset = constrained
                LassoLiveDrag.shared.transientOffset = constrained
            }
            .onEnded { value in
                let delta = constrainTranslation(value.translation)
                LassoGroupOps.translate(
                    selection: selection,
                    delta: delta,
                    pageSize: pageSize,
                    context: modelContext
                )
                endManipulation(restingAt: selection.selectionBounds)
            }
    }

    /// Mask out axes the selection can't actually move along. Today
    /// the only constrained kind is `.text` (full-width, Y-only); a
    /// pure text selection therefore loses its X component so the
    /// chrome no longer drifts left/right while the underlying
    /// blocks stay column-pinned.
    private func constrainTranslation(_ raw: CGSize) -> CGSize {
        if currentFacts().isTextOnly {
            return CGSize(width: 0, height: raw.height)
        }
        guard currentFacts().hasInk else { return raw }
        // Ink pushed off the page could not be selected again.
        let box = selection.selectionBounds
        return CGSize(
            width: max(-box.minX, min(pageSize.width - box.maxX, raw.width)),
            height: max(-box.minY, min(pageSize.height - box.maxY, raw.height))
        )
    }

    // MARK: - Corner handle (resize)

    private func cornerHandle(corner: Corner, at point: CGPoint) -> some View {
        Circle()
            .fill(theme.accent)
            .overlay(Circle().stroke(theme.surfaceElevated, lineWidth: 1.5))
            .frame(width: 12, height: 12)
            .contentShape(Rectangle().inset(by: -10))
            .position(point)
            .gesture(resizeGesture(corner: corner))
    }

    private func resizeGesture(corner: Corner) -> some Gesture {
        // Live translation feeds `chromeDisplayRect` directly so
        // the dragged corner stays under the finger and the
        // opposite corner stays nailed in place. On release we
        // compute the equivalent scale factors and commit through
        // `LassoGroupOps.scaleXY(..., anchor:)`.
        DragGesture(minimumDistance: 0, coordinateSpace: .named(PageOverlaysContainer.dragSpace))
            .updating($isTouching) { _, touching, _ in touching = true }
            .onChanged { value in
                beginManipulation(.resize)
                activeCorner = corner
                resizeTranslation = value.translation
            }
            .onEnded { value in
                let base = selection.selectionBounds
                let finalRect = chromeDisplayRect(base: base)
                let scaleX = base.width  > 0.001 ? finalRect.width  / base.width  : 1
                let scaleY = base.height > 0.001 ? finalRect.height / base.height : 1
                let anchor = corner.anchor(in: base)
                LassoGroupOps.scaleXY(
                    selection: selection,
                    scaleX: scaleX,
                    scaleY: scaleY,
                    pageSize: pageSize,
                    anchor: anchor,
                    context: modelContext
                )
                endManipulation(restingAt: selection.selectionBounds)
            }
    }

    // MARK: - Rotation handle

    private func rotationHandle(displayed: CGRect) -> some View {
        // Compute the knob position in rotated bbox space so the
        // handle visibly follows the dashed rectangle as the user
        // drags. The bbox itself rotates around its centre via
        // `.rotationEffect(.radians(rotateAngle))`; the knob has
        // to track that same rotation by hand because it lives
        // outside the bbox view in the ZStack.
        let centre = CGPoint(x: displayed.midX, y: displayed.midY)
        let knobOffset = displayed.height / 2 + 22
        let topCentreOffset = displayed.height / 2
        let cosA = cos(rotateAngle)
        let sinA = sin(rotateAngle)
        let topCentre = CGPoint(
            x: centre.x + topCentreOffset * sinA,
            y: centre.y - topCentreOffset * cosA
        )
        let knob = CGPoint(
            x: centre.x + knobOffset * sinA,
            y: centre.y - knobOffset * cosA
        )

        return ZStack {
            Path { p in
                p.move(to: topCentre)
                p.addLine(to: knob)
            }
            .stroke(theme.accent.opacity(0.4), lineWidth: 1)

            Circle()
                .fill(theme.accent)
                .overlay(Circle().stroke(theme.surfaceElevated, lineWidth: 1.5))
                .frame(width: 14, height: 14)
                .contentShape(Rectangle().inset(by: -12))
                .position(knob)
                .gesture(rotateGesture(centre: centre))
        }
    }

    private func rotateGesture(centre: CGPoint) -> some Gesture {
        // Track the angle from the gesture's `startLocation` →
        // `value.location`, both relative to the bbox centre. The
        // earlier implementation read the knob position at gesture
        // creation time — but the knob position is captured in the
        // view-builder closure once, and on the second rotation
        // pass the captured "origin" was the already-rotated knob
        // from the previous gesture. Using `startLocation` is
        // gesture-local and immune to that staleness.
        DragGesture(minimumDistance: 0, coordinateSpace: .named(PageOverlaysContainer.dragSpace))
            .updating($isTouching) { _, touching, _ in touching = true }
            .onChanged { value in
                beginManipulation(.rotate)
                LassoLiveDrag.shared.rotationCenter = centre
                let a = angle(
                    from: value.startLocation,
                    to: value.location,
                    around: centre
                )
                rotateAngle = a
                // Publish the live angle so every selected element
                // can rotate with the bbox preview instead of
                // standing still and snapping on release.
                LassoLiveDrag.shared.rotationAngle = a
            }
            .onEnded { _ in
                let θ = rotateAngle
                let box = selection.selectionBounds
                LassoGroupOps.rotate(
                    selection: selection,
                    angle: θ,
                    pageSize: pageSize,
                    context: modelContext
                )
                endManipulation(restingAt: box, angle: θ)
            }
    }

    private func angle(from origin: CGPoint, to current: CGPoint, around centre: CGPoint) -> CGFloat {
        let v0 = CGVector(dx: origin.x  - centre.x, dy: origin.y  - centre.y)
        let v1 = CGVector(dx: current.x - centre.x, dy: current.y - centre.y)
        let a0 = atan2(v0.dy, v0.dx)
        let a1 = atan2(v1.dy, v1.dx)
        return a1 - a0
    }
}
