import PencilKit
import SwiftData
import SwiftUI
import XCTest
@testable import CeciliasNotes

/// Undo, lasso and dragging on real, mounted pages.
@MainActor
final class CanvasEditingTests: XCTestCase {
    private var window: UIWindow!
    private var viewModel: EditorViewModel!
    private let storage = StorageService.shared

    private func openCanvas() throws {
        let subject = try storage.createSubject(name: "Canvas", colorHex: "#FF3B30")
        let notebook = try storage.createNotebook(
            title: "Canvas", subjectId: subject.id, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        while storage.fetchPages(in: notebook).count < 8 { _ = try storage.createPage(in: notebook, after: nil) }
        viewModel = EditorViewModel(notebook: notebook, storage: storage)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: ContinuousCanvasView(viewModel: viewModel).ignoresSafeArea())
        window.isHidden = false
        addTeardownBlock { @MainActor in
            LassoSelectionState.shared.clear()
            self.window.isHidden = true
            self.window = nil
            self.viewModel = nil
            // Deleted the way the app does it: work the editor left running
            // may still read the notebook.
            try? self.storage.deleteNotebook(notebook)
        }
        wait(1)
    }

    private func wait(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func pageId(_ index: Int) -> UUID { viewModel.pages[index].id }
    private func canvas(_ index: Int) -> CeciliasNotesPKCanvasView? {
        viewModel.canvasForPageHandler?(pageId(index)) as? CeciliasNotesPKCanvasView
    }

    private func stroke(_ points: [CGPoint], width: CGFloat = 4) -> PKStroke {
        PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points.map {
            PKStrokePoint(location: $0, timeOffset: 0, size: CGSize(width: width, height: width),
                          opacity: 1, force: 1, azimuth: 0, altitude: 1)
        }, creationDate: Date()))
    }

    private func line(y: CGFloat, width: CGFloat = 4) -> PKStroke {
        stroke(stride(from: CGFloat(100), through: 300, by: 20).map { CGPoint(x: $0, y: y) }, width: width)
    }

    /// As if the user drew: the canvas reports the change to its delegate.
    private func draw(_ stroke: PKStroke, onPage index: Int) throws {
        let canvas = try XCTUnwrap(canvas(index))
        canvas.hasUserInput = true
        canvas.drawing.strokes.append(stroke)
        canvas.delegate?.canvasViewDrawingDidChange?(canvas)
        wait(0.05)
    }

    private func savedStrokes(_ index: Int) -> [PKStroke] {
        guard let page = storage.fetchPage(id: pageId(index)), let data = storage.strokeData(for: page),
              let drawing = try? PKDrawing(data: data) else { return [] }
        return drawing.strokes
    }

    private func undoRedo(_ steps: () -> Void) { steps(); wait(0.6) }

    func test_undoRedo_afterAutosaveAndReload() throws {
        try openCanvas()
        try draw(line(y: 100), onPage: 0)
        try draw(line(y: 200), onPage: 0)
        wait(2)
        XCTAssertEqual(savedStrokes(0).count, 2)
        // Sync replaces the drawing with an identical stored one.
        NotificationCenter.default.post(name: .strokeContentRewritten, object: nil, userInfo: ["pageIds": [pageId(0)]])
        wait(0.2)
        XCTAssertTrue(viewModel.canUndo)
        undoRedo { viewModel.undo() }
        XCTAssertEqual(canvas(0)?.drawing.strokes.count, 1)
        XCTAssertEqual(savedStrokes(0).count, 1)
        undoRedo { viewModel.undo() }
        XCTAssertEqual(savedStrokes(0).count, 0)
        XCTAssertFalse(viewModel.canUndo)
        undoRedo { viewModel.redo(); viewModel.redo() }
        XCTAssertEqual(savedStrokes(0).count, 2)
        XCTAssertFalse(viewModel.canRedo)
    }

    /// Pages far from the screen lose their canvas; undo must still work.
    func test_undo_afterScrollingAway() throws {
        try openCanvas()
        try draw(line(y: 100), onPage: 0)
        viewModel.goToPage(index: 7)
        wait(2)
        XCTAssertNil(canvas(0), "the test needs page 1 to be unloaded")
        XCTAssertEqual(savedStrokes(0).count, 1)
        XCTAssertTrue(viewModel.canUndo)
        undoRedo { viewModel.undo() }
        wait(1)
        XCTAssertEqual(savedStrokes(0).count, 0)
        XCTAssertEqual(viewModel.currentPageIndex, 0, "undo shows the page it changed")
        undoRedo { viewModel.redo() }
        XCTAssertEqual(savedStrokes(0).count, 1)
        XCTAssertEqual(canvas(0)?.drawing.strokes.count, 1)
    }

    func test_undo_keepsInkFromAnotherDevice() {
        let mine = line(y: 100), theirs = line(y: 200)
        let result = EditHistory.reverting(
            PKDrawing(strokes: [mine, theirs]), from: PKDrawing(strokes: [mine]), to: PKDrawing())
        XCTAssertEqual(result.strokes.count, 1)
        XCTAssertEqual(result.strokes.first?.renderBounds.midY ?? 0, theirs.renderBounds.midY, accuracy: 1)
    }

    private func selectInk(_ indices: Set<Int>) throws -> LassoSelectionState {
        viewModel.canvasFlushAllHandler?()
        let element = try XCTUnwrap(StrokeCommit.strokeElement(forPageId: pageId(0)))
        let selection = LassoSelectionState.shared
        let strokes = savedStrokes(0)
        selection.setSelection(
            elementIds: indices.count == strokes.count ? [element.id] : [],
            partialStrokes: indices.count == strokes.count ? [:] : [element.id: indices],
            pageId: pageId(0),
            bounds: indices.map { strokes[$0].renderBounds }.reduce(CGRect.null) { $0.union($1) })
        return selection
    }

    /// The reported bug: after a move the canvas could keep the old ink and
    /// save it over the moved strokes.
    func test_lassoMove_staysMoved_andCanBeUndone() throws {
        try openCanvas()
        try draw(line(y: 100), onPage: 0)
        try draw(line(y: 300), onPage: 0)
        let selection = try selectInk([1])
        viewModel.hideStrokesHandler?(pageId(0), [1])
        XCTAssertEqual(canvas(0)?.drawing.strokes.count, 1, "the selected stroke is shown by the lasso")
        XCTAssertEqual(canvas(0)?.inkToSave.strokes.count, 2)
        let size = viewModel.pages[0].pageSize.pointSize
        LassoGroupOps.translate(selection: selection, delta: CGSize(width: 0, height: 150), pageSize: size)
        viewModel.hideStrokesHandler?(pageId(0), nil)
        wait(2.5)
        for strokes in [savedStrokes(0), canvas(0)?.drawing.strokes ?? []] {
            XCTAssertEqual(strokes.map { $0.renderBounds.midY.rounded() }, [100, 450])
        }
        undoRedo { viewModel.undo() }
        XCTAssertEqual(savedStrokes(0).map { $0.renderBounds.midY.rounded() }, [100, 300])
        XCTAssertEqual(canvas(0)?.drawing.strokes.map { $0.renderBounds.midY.rounded() }, [100, 300])
        undoRedo { viewModel.redo() }
        XCTAssertEqual(savedStrokes(0).map { $0.renderBounds.midY.rounded() }, [100, 450])
    }

    func test_lassoDeleteOfAllInk_drawMore_undoBoth() throws {
        try openCanvas()
        try draw(line(y: 100), onPage: 0)
        try draw(line(y: 200), onPage: 0)
        LassoGroupOps.delete(selection: try selectInk([0, 1]))
        wait(0.3)
        XCTAssertEqual(canvas(0)?.drawing.strokes.count, 0)
        try draw(line(y: 400), onPage: 0)
        wait(1.6)
        XCTAssertEqual(savedStrokes(0).count, 1)
        undoRedo { viewModel.undo() }
        XCTAssertEqual(savedStrokes(0).count, 0)
        undoRedo { viewModel.undo() }
        XCTAssertEqual(savedStrokes(0).count, 2)
        XCTAssertEqual(canvas(0)?.drawing.strokes.count, 2)
    }

    func test_lasso_followsTheLineNotItsBox() {
        // An L shape: its box is large, the line only runs along two sides.
        let l = stroke([CGPoint(x: 100, y: 100), CGPoint(x: 100, y: 250), CGPoint(x: 100, y: 400),
                        CGPoint(x: 250, y: 400), CGPoint(x: 400, y: 400)], width: 20)
        func inside(_ rect: CGRect, _ stroke: PKStroke) -> Bool {
            LassoMath.strokeInside(stroke, path: CGPath(rect: rect, transform: nil))
        }
        XCTAssertTrue(LassoMath.isNearlyStraight([CGPoint(x: 0, y: 0), CGPoint(x: 50, y: 52), CGPoint(x: 100, y: 99)]))
        XCTAssertFalse(LassoMath.isNearlyStraight([CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 5), CGPoint(x: 90, y: 90)]))
        XCTAssertFalse(inside(CGRect(x: 180, y: 90, width: 250, height: 250), l), "only empty space inside the box")
        XCTAssertTrue(inside(CGRect(x: 80, y: 80, width: 340, height: 340), l))
        XCTAssertTrue(inside(CGRect(x: 80, y: 80, width: 60, height: 300), l), "one arm")
        var moved = l
        moved.transform = CGAffineTransform(translationX: 0, y: 500)
        XCTAssertFalse(inside(CGRect(x: 80, y: 80, width: 340, height: 340), moved))
        XCTAssertTrue(inside(CGRect(x: 80, y: 580, width: 340, height: 340), moved))
    }

    // MARK: Images

    private func addImage(y: Double) throws -> PageElement {
        let element = PageElement(
            pageId: pageId(0), notebookId: viewModel.notebook.id, kind: .image,
            normalizedX: 0.2, normalizedY: y, normalizedWidth: 0.4, normalizedHeight: 0.2, zIndex: 1)
        storage.context.insert(element)
        try storage.context.save()
        return element
    }

    private func drop(_ element: PageElement, y: Double) {
        NotificationCenter.default.post(name: .pageElementDragBegan, object: nil, userInfo: ["pageId": element.pageId])
        NotificationCenter.default.post(name: .imageElementCrossPageHandoffRequested, object: nil, userInfo: [
            "elementId": element.id, "currentPageId": element.pageId,
            "proposedNormX": element.normalizedX, "proposedNormY": y,
        ])
        wait(0.2)
    }

    func test_image_landsWhereItIsDropped() throws {
        try openCanvas()
        let image = try addImage(y: 0.7)
        drop(image, y: 0.85)   // hangs over the edge, centre still on page 1
        XCTAssertEqual(image.pageId, pageId(0))
        XCTAssertEqual(image.normalizedY, 0.8, accuracy: 0.001, "stays at the bottom, does not jump back")
        drop(image, y: 0.95)   // centre past the edge
        XCTAssertEqual(image.pageId, pageId(1))
        XCTAssertEqual(image.normalizedY, 0, accuracy: 0.001)
        drop(image, y: 1.3)    // well into page 3: exactly there, no snapping
        XCTAssertEqual(image.pageId, pageId(2))
        XCTAssertGreaterThan(image.normalizedY, 0.2)
        XCTAssertLessThan(image.normalizedY, 0.3)
        undoRedo { viewModel.undo() }
        XCTAssertEqual(image.pageId, pageId(1))
        undoRedo { viewModel.undo() }
        XCTAssertEqual(image.pageId, pageId(0))
        XCTAssertEqual(image.normalizedY, 0.8, accuracy: 0.001)
    }
}
