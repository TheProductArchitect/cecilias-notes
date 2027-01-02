import Combine
import PencilKit
import SwiftData
import SwiftUI
import UIKit

/// One way to handle anything placed on a page, whatever the tool:
/// a tap uses it, press and hold lifts it to follow the finger, and a
/// hold let go in place shows its menu, which ends in Delete.
///
/// It lives on the scroll view, not in each element, so it works the
/// same for all of them and wins over scrolling once it starts.
@MainActor
final class ElementHold: NSObject, UIGestureRecognizerDelegate, UIEditMenuInteractionDelegate {

    typealias PageAt = (CGPoint) -> (pageId: UUID, view: UIView)?

    private struct Held {
        let element: PageElement
        let page: UIView
        let start: CGPoint
        var moved = false
    }

    private let viewModel: EditorViewModel
    private let pageAt: PageAt
    private let fingerDraws: () -> Bool
    private weak var scrollView: UIScrollView?
    private weak var contentView: UIView?
    private let press = UILongPressGestureRecognizer()
    private lazy var menu = UIEditMenuInteraction(delegate: self)
    private var held: Held?
    private var byPencil = false
    private var menuElement: PageElement?
    private var scroller: CADisplayLink?
    private var watching: Set<AnyCancellable> = []

    init(viewModel: EditorViewModel, scrollView: UIScrollView, contentView: UIView,
         fingerDraws: @escaping () -> Bool, pageAt: @escaping PageAt) {
        self.viewModel = viewModel
        self.scrollView = scrollView
        self.contentView = contentView
        self.fingerDraws = fingerDraws
        self.pageAt = pageAt
        super.init()
        press.minimumPressDuration = 0.35
        press.allowableMovement = 8
        press.delegate = self
        press.addTarget(self, action: #selector(pressed))
        scrollView.addGestureRecognizer(press)
        scrollView.addInteraction(menu)
        if DeviceCapabilities.isPhoneIdiom { returnToTextWhenDone() }
    }

    // MARK: - Finding

    /// The element under a point of the page. Of overlapping kinds the
    /// smallest wins, so a photo inside a drawn box can be picked up.
    static func element(at point: CGPoint, pageId: UUID, pageSize: CGSize, kinds: [ElementKind]? = nil) -> PageElement? {
        let context = StorageService.shared.context
        return (kinds ?? [.audio, .shape, .text, .stickyNote, .image, .pdfPage])
            .compactMap { kind in
                PageElementOverlayFetch.elements(pageId: pageId, kind: kind, context: context).last {
                    !fillsPage($0) && contains(point, $0, pageSize)
                }
            }
            .min { area($0, pageSize) < area($1, pageSize) }
    }

    /// An imported PDF page or a scan is the paper, not something on it.
    private static func fillsPage(_ element: PageElement) -> Bool {
        element.normalizedWidth >= 0.95 && element.normalizedHeight >= 0.95
    }

    /// Where the element is drawn, in page points.
    static func frame(of element: PageElement, pageSize: CGSize) -> CGRect {
        var rect = CGRect(
            x: element.normalizedX * pageSize.width, y: element.normalizedY * pageSize.height,
            width: element.normalizedWidth * pageSize.width, height: element.normalizedHeight * pageSize.height
        )
        switch element.kind {
        case .text:   // always as wide as the page's margins
            rect.origin.x = 32
            rect.size.width = max(40, pageSize.width - 64)
            rect.size.height = max(24, rect.height)
        case .audio:  // always centred
            rect.origin.x = max(0, (pageSize.width - rect.width) / 2)
            rect.size.height = AudioElementView.stripHeight
        default: break
        }
        return rect
    }

    private static func area(_ element: PageElement, _ pageSize: CGSize) -> CGFloat {
        let rect = frame(of: element, pageSize: pageSize)
        return rect.width * rect.height
    }

    private static func contains(_ point: CGPoint, _ element: PageElement, _ pageSize: CGSize) -> Bool {
        let rect = frame(of: element, pageSize: pageSize)
        let upright = point.applying(
            CGAffineTransform(translationX: rect.midX, y: rect.midY)
                .rotated(by: -element.rotation)
                .translatedBy(x: -rect.midX, y: -rect.midY)
        )
        // A line is a pixel high; give a finger something to land on.
        return rect.insetBy(dx: min(0, (rect.width - 32) / 2), dy: min(0, (rect.height - 32) / 2)).contains(upright)
    }

    // MARK: - Press and hold

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Holding in text being typed moves the cursor.
        var view = touch.view
        while let current = view {
            if (current as? UITextView)?.isFirstResponder == true { return false }
            // The Pencil writes, and must never wait for this.
            if touch.type == .pencil, current is PKCanvasView { return false }
            view = current.superview
        }
        byPencil = touch.type == .pencil
        return true
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        held = nil
        let tool = viewModel.selectedTool
        // These draw. Nothing can be drawn on a recording, so it always moves.
        let draws = byPencil || tool.isLassoMode || tool.isShapeMode || (tool.isDrawingTool && fingerDraws())
        guard let contentView, let page = pageAt(gesture.location(in: contentView)) else { return false }
        let point = gesture.location(in: page.view)
        let lasso = LassoSelectionState.shared
        if lasso.hasSelection, lasso.pageId == page.pageId, lasso.selectionBounds.insetBy(dx: -32, dy: -32).contains(point) {
            return false
        }
        guard let element = Self.element(at: point, pageId: page.pageId, pageSize: page.view.bounds.size, kinds: draws ? [.audio] : nil),
              // With its handles showing it can already be dragged.
              element.id != ElementLift.shared.selectedId,
              !RecordingSession.shared.isRecording(into: element.id) else { return false }
        held = Held(element: element, page: page.view, start: point)
        return true
    }

    @objc private func pressed() {
        guard let held else { return }
        switch press.state {
        case .began:
            LassoSelectionState.shared.clear()
            ElementLift.select(nil)
            HapticManager.shared.contextMenuOpened()
            ElementLift.shared.lift(held.element)
            NotificationCenter.default.post(
                name: .pageElementDragBegan, object: nil, userInfo: ["pageId": held.element.pageId]
            )
        case .changed:
            follow()
        case .ended:
            follow()
            if self.held?.moved == true { drop(held) } else { showMenu(for: held) }
            finish()
        default:
            finish()
        }
    }

    private func follow() {
        guard let held else { return }
        let point = press.location(in: held.page)
        var offset = CGSize(width: point.x - held.start.x, height: point.y - held.start.y)
        if !held.moved {
            guard hypot(offset.width, offset.height) > 6 else { return }
            self.held?.moved = true
            startScrolling()
        }
        // These keep their column.
        if held.element.kind == .text || held.element.kind == .audio { offset.width = 0 }
        ElementLift.shared.offset = offset
    }

    private func finish() {
        scroller?.invalidate()
        scroller = nil
        held = nil
        ElementLift.shared.drop()
    }

    private func drop(_ held: Held) {
        let element = held.element, size = held.page.bounds.size, offset = ElementLift.shared.offset
        guard size.width > 0, size.height > 0 else { return }
        let x = element.normalizedX + offset.width / size.width
        let y = element.normalizedY + offset.height / size.height
        // A PDF page carries its highlights, so it stays on its page.
        if element.kind != .pdfPage, y < 0 || y > 1 - element.normalizedHeight {
            NotificationCenter.default.post(name: .imageElementCrossPageHandoffRequested, object: nil, userInfo: [
                "elementId": element.id, "currentPageId": element.pageId, "proposedNormX": x, "proposedNormY": y,
            ])
            return
        }
        LassoTransformUndo.withUndo(elementId: element.id, actionName: "Move") {
            element.normalizedX = max(0, min(1 - element.normalizedWidth, x))
            element.normalizedY = max(0, min(1 - element.normalizedHeight, y))
            element.updatedAt = Date()
        }
        try? StorageService.shared.context.save()
    }

    // MARK: - Scrolling at the edges

    private func startScrolling() {
        let link = CADisplayLink(target: self, selector: #selector(scrollAtEdge))
        link.add(to: .main, forMode: .common)
        scroller = link
    }

    @objc private func scrollAtEdge() {
        guard let scrollView, held != nil else { return }
        let y = press.location(in: scrollView).y - scrollView.bounds.minY
        let top = scrollView.contentInset.top + 50, bottom = scrollView.bounds.height - scrollView.contentInset.bottom - 70
        let speed: CGFloat = y < top ? max(-9, (y - top) / 6) : y > bottom ? min(9, (y - bottom) / 6) : 0
        // Only the way it is being carried, or lifting something near an edge would scroll.
        guard speed != 0, speed * ElementLift.shared.offset.height > 0 else { return }
        let lowest = scrollView.contentSize.height + scrollView.contentInset.bottom - scrollView.bounds.height
        let target = max(-scrollView.contentInset.top, min(max(-scrollView.contentInset.top, lowest), scrollView.contentOffset.y + speed))
        guard target != scrollView.contentOffset.y else { return }
        scrollView.contentOffset.y = target
        follow()
    }

    // MARK: - Menu

    // Short on purpose: an iPhone hides what doesn't fit behind an arrow,
    // and Delete comes last. Everything else is under Adjust.

    private func showMenu(for held: Held) {
        guard let scrollView else { return }
        menuElement = held.element
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: press.location(in: scrollView)))
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        guard let element = menuElement else { return nil }
        var actions: [UIAction] = []
        func add(_ title: String, _ symbol: String, _ attributes: UIMenuElement.Attributes = [], _ run: @escaping () -> Void) {
            actions.append(UIAction(title: title, image: UIImage(systemName: symbol), attributes: attributes) { _ in run() })
        }
        switch element.kind {
        case .audio:
            let words = element.audioContent?.transcript.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !words.isEmpty {
                add("Copy Text", "doc.on.doc") { PlatformClipboard.copy(words) }
                add("Share Text…", "square.and.arrow.up") { [weak self] in self?.share(words, from: configuration.sourcePoint) }
            }
        case .text, .stickyNote:
            let words = element.textContent?.text ?? element.stickyNoteContent?.text ?? ""
            if !words.isEmpty { add("Copy", "doc.on.doc") { PlatformClipboard.copy(words) } }
            add("Adjust", "slider.horizontal.3") { [viewModel] in Self.adjust(element, in: viewModel) }
        default:
            add("Adjust", "slider.horizontal.3") { [viewModel] in Self.adjust(element, in: viewModel) }
        }
        add("Delete", "trash", .destructive) { Self.delete(element) }
        return UIMenu(children: actions)
    }

    private func share(_ words: String, from point: CGPoint) {
        guard let scrollView, var top = scrollView.window?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let sheet = UIActivityViewController(activityItems: [words], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = scrollView
        sheet.popoverPresentationController?.sourceRect = CGRect(origin: point, size: .zero)
        top.present(sheet, animated: true)
    }

    static func delete(_ element: PageElement) {
        guard element.deletedAt == nil else { return }
        let context = StorageService.shared.context
        PageElementUndo.registerDelete(elementId: element.id, kind: element.kind, actionName: "Delete")
        element.deletedAt = Date()
        element.updatedAt = Date()
        StrokeCommit.stampPage(pageId: element.pageId, context: context)
        try? context.save()
        HapticManager.shared.destructiveConfirmed()
        PageElementUndo.postRefreshNotification(for: element.kind)
    }

    // MARK: - Handles

    /// Show the element's handles, or start typing in it.
    static func adjust(_ element: PageElement, in viewModel: EditorViewModel, typing: Bool = false) {
        let usable = viewModel.selectedTool.isCursorMode || (element.kind == .text && viewModel.selectedTool.isTextMode)
        if !usable { viewModel.selectTool(.cursor, tracksLastTool: false) }
        // After the overlays have heard about the tool.
        DispatchQueue.main.async {
            guard element.kind == .shape else { return ElementLift.select(element.id, typing: typing) }
            guard let page = viewModel.pages.first(where: { $0.id == element.pageId }) else { return }
            LassoSelectionState.shared.setSelection(
                elementIds: [element.id], partialStrokes: [:], pageId: element.pageId,
                bounds: frame(of: element, pageSize: page.pageSize.pointSize)
            )
        }
    }

    /// The iPhone has no tools to choose from. It borrows the cursor while
    /// handles show, then goes back to typing where you tap.
    private func returnToTextWhenDone() {
        let ended = NotificationCenter.default.publisher(for: .elementHandlesHidden).map { _ in () }
        let shapes = LassoSelectionState.shared.$selectedElementIds.dropFirst().filter(\.isEmpty).map { _ in () }
        ended.merge(with: shapes)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self, self.viewModel.selectedTool.isCursorMode,
                      ElementLift.shared.selectedId == nil, !LassoSelectionState.shared.hasSelection else { return }
                self.viewModel.selectTool(.text, tracksLastTool: false)
            }
            .store(in: &watching)
        viewModel.$currentPageIndex.dropFirst().removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in
                guard !KeyboardObserver.shared.isKeyboardVisible else { return }
                ElementLift.select(nil)
                LassoSelectionState.shared.clear()
            }
            .store(in: &watching)
    }
}

// MARK: - What is lifted, and what shows handles

@MainActor
final class ElementLift: ObservableObject {
    static let shared = ElementLift()
    private init() {}

    @Published private(set) var elementId: UUID?
    private(set) var pageId: UUID?
    @Published var offset: CGSize = .zero
    /// The one element showing its handles.
    private(set) var selectedId: UUID?

    func lift(_ element: PageElement) {
        offset = .zero
        pageId = element.pageId
        elementId = element.id
    }

    func drop() {
        elementId = nil
        pageId = nil
        offset = .zero
    }

    static func select(_ id: UUID?, typing: Bool = false) {
        NotificationCenter.default.post(
            name: .elementSelectRequested, object: nil, userInfo: id.map { ["id": $0, "typing": typing] } ?? [:]
        )
    }

    fileprivate func selectionChanged(from old: UUID?, to new: UUID?) {
        if let new {
            guard selectedId != new else { return }
            selectedId = new
            Self.select(new)   // the other kinds let go of theirs
        } else if selectedId == old {
            selectedId = nil
            NotificationCenter.default.post(name: .elementHandlesHidden, object: nil)
        }
    }
}

extension Notification.Name {
    /// `userInfo["id"]` should show its handles; anything else hides its own.
    static let elementSelectRequested = Notification.Name("elementSelectRequested")
    static let elementHandlesHidden = Notification.Name("elementHandlesHidden")
}

extension View {
    /// Keep an overlay's selection in step with the other overlays.
    func sharesSelection(
        _ selected: Binding<UUID?>, typing: Binding<UUID?> = .constant(nil), owns: @escaping (UUID) -> Bool
    ) -> some View {
        onChange(of: selected.wrappedValue) { old, new in
            ElementLift.shared.selectionChanged(from: old, to: new)
        }
        .onReceive(NotificationCenter.default.publisher(for: .elementSelectRequested)) { note in
            let id = note.userInfo?["id"] as? UUID
            if let id, owns(id) {
                if selected.wrappedValue != id {
                    selected.wrappedValue = id
                    typing.wrappedValue = nil
                }
                if note.userInfo?["typing"] as? Bool == true { typing.wrappedValue = id }
            } else if selected.wrappedValue != nil {
                typing.wrappedValue = nil
                selected.wrappedValue = nil
            }
        }
    }

    /// Small controls drawn on the page shrink with it; an iPhone page is
    /// shown at about two thirds.
    func fingerSized() -> some View {
        scaleEffect(DeviceCapabilities.isPhoneIdiom ? 1.5 : 1)
    }
}
