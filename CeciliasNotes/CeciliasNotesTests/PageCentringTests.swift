import Combine
import SwiftData
import SwiftUI
import XCTest
@testable import CeciliasNotes

/// The page must sit in the middle of the screen at every zoom. On
/// iPhone it used to sit about 110 points to the right.
@MainActor
final class PageCentringTests: XCTestCase {

    private var window: UIWindow!

    private func openCanvas() throws -> (UIScrollView, EditorViewModel) {
        let storage = StorageService.shared
        let subject = try storage.createSubject(name: "Centring", colorHex: "#FF3B30")
        let notebook = try storage.createNotebook(
            title: "Centring", subjectId: subject.id, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        if storage.fetchPages(in: notebook).isEmpty {
            _ = try storage.createPage(in: notebook, after: nil)
        }
        let viewModel = EditorViewModel(notebook: notebook, storage: storage)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: ContinuousCanvasView(viewModel: viewModel).ignoresSafeArea())
        window.isHidden = false
        addTeardownBlock { @MainActor in
            self.window.isHidden = true
            self.window = nil
            storage.context.delete(notebook); storage.context.delete(subject)
            try? storage.context.save()
        }
        wait(1)
        return (try XCTUnwrap(find(PalmRejectingScrollView.self, in: window)), viewModel)
    }

    private func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews { if let match = find(type, in: child) { return match } }
        return nil
    }

    private func checkCentred(_ scrollView: UIScrollView, _ when: String) throws {
        let page = try XCTUnwrap(find(PageRenderer.self, in: scrollView))
        let shown = page.convert(page.bounds, to: scrollView.superview)
        let width = scrollView.bounds.width
        XCTAssertEqual(shown.midX, width / 2, accuracy: 1.5, "\(when): page \(shown) in \(width)")
        XCTAssertLessThanOrEqual(shown.width, width + 1, when)
    }

    func test_pageIsCentred_whenOpened_andAfterMorePagesArrive() throws {
        let (scrollView, viewModel) = try openCanvas()
        try checkCentred(scrollView, "opened")
        viewModel.addPage()
        wait(1.5)
        try checkCentred(scrollView, "after adding a page")
    }

    /// A screen refresh right after the page is fitted must not undo it.
    func test_fitSurvivesAnImmediateRefresh() throws {
        let (scrollView, viewModel) = try openCanvas()
        let width = window.bounds.width
        // Only iPhone fits the page to the screen; iPad opens it at 100%.
        let page = try XCTUnwrap(find(PageRenderer.self, in: scrollView)).bounds.width
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad && width - 40 < page,
                      "The page is wider than this narrowed iPad window by design")
        for step in 1...6 {
            window.frame.size.width = step % 2 == 0 ? width : width - 40
            window.layoutIfNeeded()
            viewModel.objectWillChange.send()
            window.rootViewController?.view.setNeedsLayout()
            window.layoutIfNeeded()
            wait(0.3)
            try checkCentred(scrollView, "refresh \(step)")
        }
    }

    func test_pageIsCentred_whenZoomedOut() throws {
        let (scrollView, viewModel) = try openCanvas()
        // Below the zoom that fits the page to each device.
        let zoom: CGFloat = UIDevice.current.userInterfaceIdiom == .phone ? 0.4 : 0.55
        scrollView.setZoomScale(zoom, animated: false)
        wait(0.5)
        try checkCentred(scrollView, "zoomed out")
        viewModel.addPage()
        wait(1.5)
        try checkCentred(scrollView, "zoomed out, after adding a page")
        XCTAssertEqual(scrollView.zoomScale, zoom, accuracy: 0.02, "adding a page keeps the user's zoom")
    }
}
