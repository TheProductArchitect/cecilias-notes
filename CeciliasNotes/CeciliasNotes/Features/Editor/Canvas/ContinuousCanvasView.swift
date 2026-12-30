import Combine
import PencilKit
import SwiftData
import SwiftUI
import UIKit

// MARK: - Palm-rejecting scroll view

/// `UIScrollView` subclass that drops palm contacts from its built-in
/// pinch-zoom recognizer. A resting palm registers as large-radius
/// `.direct` touches; without this, the moment the hand lands the
/// pinch recognizer reads two of them as a zoom (the "accidental
/// zoom on palm plant" bug).
///
/// This MUST be done by subclassing — `UIScrollView` requires that its
/// built-in pinch recognizer keep the scroll view itself as delegate
/// (reassigning it throws `NSInvalidArgumentException`). The scroll
/// view *is* its own gesture delegate, so overriding the delegate
/// method here is the supported hook. We return `true` for every
/// non-palm / non-pinch case, matching UIKit's default, and only veto
/// palm-sized touches reaching the pinch recognizer — pan, fingertip
/// pinches, and Pencil input are untouched.
final class PalmRejectingScrollView: UIScrollView {
    /// `majorRadius` cutoff: comfortably above a fingertip (~10–25pt),
    /// well below a resting palm/forearm contact.
    private let palmRadiusThreshold: CGFloat = 60

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        if gestureRecognizer === pinchGestureRecognizer,
           touch.type == .direct,
           touch.majorRadius > palmRadiusThreshold {
            return false
        }
        return true
    }
}

// MARK: - UIHostingController parenting helper
//
// SwiftUI's `UIViewRepresentable` is itself wrapped in a private
// `UIHostingController`. Adding *another* hosting controller's `.view`
// as a raw subview inside that tree triggers the runtime warning
//   "Adding '_UIReparentingView' as a subview of UIHostingController.view
//    is not supported"
// which in turn destabilises the system input infrastructure
// (handwritingd daemon invalidations → SFSpeechRecognizer dies →
// transcription returns empty strings). The fix is to register each
// overlay's hosting controller as a proper child view controller of
// the nearest ancestor UIViewController instead of dangling its view.
private extension UIHostingController {
    /// Walks `parentView`'s responder chain to find the nearest
    /// UIViewController and parents `self` as its child. Retries on the
    /// next runloop tick if no VC is reachable yet (the view may not
    /// be in a window during `makeUIView`).
    func attachAsChild(of parentView: UIView, retriesLeft: Int = 8) {
        var responder: UIResponder? = parentView.next
        while let r = responder {
            if let vc = r as? UIViewController, vc !== self {
                if parent !== vc {
                    if parent != nil {
                        willMove(toParent: nil)
                        removeFromParent()
                    }
                    vc.addChild(self)
                    didMove(toParent: vc)
                }
                return
            }
            responder = r.next
        }
        guard retriesLeft > 0 else { return }
        DispatchQueue.main.async { [weak self, weak parentView] in
            guard let self, let parentView else { return }
            self.attachAsChild(of: parentView, retriesLeft: retriesLeft - 1)
        }
    }

    /// Reverses `attachAsChild` and removes the hosted view from its
    /// superview. Safe to call regardless of attachment state.
    func detachFromParentVC() {
        willMove(toParent: nil)
        view.removeFromSuperview()
        removeFromParent()
    }
}

/// Plain `UIView` subclass whose only job is to fire `onLayoutSubviews`
/// after every layout pass. `ContinuousCanvasView` uses it as the
/// outer host so it can recompute the scroll view's content inset
/// whenever the window/device resizes — the canvas's content inset
/// has to stay equal to `(bounds.width - pageWidth) / 2` to keep the
/// page horizontally centred, but SwiftUI doesn't natively notify a
/// `UIViewRepresentable` on layout-only changes.
/// Hosting controller that opts out of iPadOS's system three-finger
/// undo/redo gestures. `CeciliasNotesPKCanvasView` already opts the
/// canvas out, but the per-page overlay hosts cover the FULL page
/// (TextCatcher is a page-sized background catcher), and UIKit's
/// editing-interaction gestures fired through them land on the
/// SHARED window undo manager — where PencilKit registers every
/// stroke. Result: a multi-finger scroll over an overlay region
/// still read as system undo ("strokes undo themselves") after the
/// canvas-only fix. Toolbar / squeeze-wheel undo call `undoManager`
/// directly and are unaffected.
final class NoSystemUndoHostingController<Content: View>: UIHostingController<Content> {
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    // Swift 6.3.3's Release optimizer (EarlyPerfInliner) crashes while
    // processing the SYNTHESIZED deinit of this generic
    // UIHostingController subclass — "Command SwiftCompile failed" on
    // every Archive/-O build; Debug is untouched (no optimizer).
    // Coverage/profiling flags are irrelevant (reproduced without).
    // An explicit deinit opted out of optimization sidesteps the
    // compiler bug; there is nothing here worth optimizing anyway.
    // Remove when a fixed toolchain lands.
    @_optimize(none) deinit {}
}

private final class CanvasHostView: UIView {
    var onLayoutSubviews: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayoutSubviews?()
    }
}

/// Observe-only recognizer that reports every touch-down to
/// `InputCapabilityDetector` and then fails, so it never competes
/// with scroll/draw/tap recognizers. Attached to the editor's TOP
/// container so it sees Pencil contacts regardless of which
/// descendant (scroll view, disabled canvas, or an overlay hosting
/// view) actually handles the touch.
///
/// Why this exists: the editor opens in `.cursor` so one-finger drag
/// scrolls; the first Pencil contact is meant to auto-swap to the
/// inking tool via `.pencilTouchObserved`, which is otherwise only
/// posted from the canvas's `touchesBegan`. But in cursor mode the
/// canvas is `isUserInteractionEnabled = false`, and on a real page
/// the Pencil often lands on an overlay above the canvas — so the
/// canvas never sees the touch that would enable it. After a fresh
/// install / reinstall reset `hasPencil`, the editor then sat in
/// cursor forever and the Pencil drew nothing. Detecting here (an
/// ancestor of every page view) closes that deadlock without
/// affecting scroll or drawing.
private final class PencilObservingGestureRecognizer: UIGestureRecognizer {
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        InputCapabilityDetector.shared.recordTouches(touches)
        // Never recognise — pure observer. Failing immediately means
        // this recogniser imposes no dependency on any other gesture.
        state = .failed
    }
}

/// Vertical-stack writing surface.
///
/// Lays every page out vertically inside one `UIScrollView` with
/// `CeciliasNotes.Spacing.lg` gaps (~24pt) of editor background between pages.
/// Pinch-zoom zooms the stack together so all pages scale as one
/// document. Each page is its fixed `page.pageSize.pointSize` — the
/// previous auto-extend-last-page / scroll-mode machinery was
/// removed in Phase 3b. Pages only
/// grow in count when the user explicitly inserts one via the page-strip
/// menu or the `+` page button.
///
/// Memory invariants
///   • `PageRenderer` (lightweight Core Graphics view) is mounted for
///     every page — needed to draw paper colour + template even when
///     offscreen, so a fast scroll never reveals an empty void.
///   • `PKCanvasView` (heavy — Metal-backed) is mounted lazily only for
///     pages whose frame intersects the *warm band* (visible viewport
///     ± one viewport height). Outside that band the canvas is torn
///     down after a synchronous save flush.
///
/// Active page tracking
///   The page whose vertical centre is closest to the viewport centre
///   is the "active" page. We update `viewModel.currentPageIndex` and
///   point `viewModel.canvasView` at that page's PKCanvasView so existing
///   features (toolbar undo manager, shape recognition, text/media/audio
///   overlays) keep working unchanged.
struct ContinuousCanvasView: UIViewRepresentable {

    @ObservedObject var viewModel: EditorViewModel
    /// User's resolution policy. Step 3 replaced the binary
    /// `fingerDrawingEnabled` toggle with a three-mode picker
    /// (`.auto` / `.always` / `.never`). The resolved bool used by
    /// PKCanvasView's drawing policy is computed from this mode +
    /// `InputCapabilityDetector.shared.hasPencil` in
    /// `resolvedFingerDrawingEnabled`.
    @AppStorage("ceciliasnotes.canvas.fingerDrawingMode") private var fingerDrawingMode: FingerDrawingMode = .auto
    /// Bumped on `.inputCapabilityChanged` so view-tree updates
    /// re-evaluate the resolved bool after the first pencil touch
    /// flips `hasPencil`. AppStorage already drives updates for
    /// the mode side.
    @State private var capabilityTick: Int = 0
    @Environment(\.theme) private var theme

    /// Resolved finger-drawing bool that the canvas plumbing
    /// expects. Reads the mode + detector each evaluation; cheap.
    private var resolvedFingerDrawingEnabled: Bool {
        let _ = capabilityTick
        return fingerDrawingMode.fingerDrawingEnabled(
            hasPencil: InputCapabilityDetector.shared.hasPencil
        )
    }

    private let pageGap: CGFloat              = 24
    /// Canvas prefetch band — one viewport above/below the visible
    /// area so the next page is ready to draw when scroll rests.
    private let warmBandPaddingFactor: CGFloat = 0.5
    /// Overlay hosts are far heavier than PKCanvasView (full SwiftUI
    /// trees per page). Keep overlays on the visible viewport only —
    /// a quarter-screen pad at most — and unmount when pages leave.
    private let overlayWarmBandPaddingFactor: CGFloat = 0.25

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel,
                    fingerDrawingEnabled: resolvedFingerDrawingEnabled,
                    pageGap: pageGap,
                    warmBandPaddingFactor: warmBandPaddingFactor,
                    overlayWarmBandPaddingFactor: overlayWarmBandPaddingFactor)
    }

    // MARK: makeUIView

    func makeUIView(context: Context) -> UIView {
        // Freeze forensics: one line per REPRESENTABLE recreation.
        // Repeated makeUIView with no editor exit/enter = something
        // is churning this view's SwiftUI identity — every recreation
        // tears down and rebuilds all page hosts from scratch.
        dlog("[Hosts] makeUIView — fresh coordinator (notebook=\(viewModel.notebook.id.uuidString.prefix(8)))")
        let host = CanvasHostView()
        host.backgroundColor = UIColor(theme.pageBackground)
        host.isUserInteractionEnabled = true
        // Re-centre the page horizontally whenever the host's bounds
        // change. `rebuildPageHosts` only fires once in a deferred
        // `DispatchQueue.main.async` from this method, by which point
        // the scroll view's bounds may not yet equal the final
        // window width. With `bounds.width == 0` at that moment the
        // computed `hInset` is `0` on both sides and the page hugs
        // the left edge (visible as the "narrow column on the left,
        // massive whitespace on the right" symptom). Refiring on
        // every layout pass keeps the content inset in sync.
        host.onLayoutSubviews = { [weak coord = context.coordinator] in
            coord?.refreshContentInsetForBounds()
        }

        // Top-level Pencil sniffer so the cursor→pen auto-swap fires
        // even when the Pencil lands on a disabled canvas or an overlay
        // (see `PencilObservingGestureRecognizer`). Observe-only; does
        // not cancel touches or block any other gesture.
        let pencilObserver = PencilObservingGestureRecognizer()
        pencilObserver.cancelsTouchesInView = false
        pencilObserver.delaysTouchesBegan = false
        pencilObserver.delaysTouchesEnded = false
        host.addGestureRecognizer(pencilObserver)

        let scrollView = PalmRejectingScrollView(frame: host.bounds)
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.backgroundColor = .clear
        // iPhone needs to be able to zoom further out than iPad —
        // A4 at 1.0× is ~595pt wide, an iPhone is ~393pt, so the
        // page only fits when zoomScale ≈ 0.66. 0.5× was too high
        // a floor; lowering to 0.3× lets the user pinch to even
        // smaller if they want. iPad keeps the original 0.5× floor.
        scrollView.minimumZoomScale = DeviceCapabilities.isPhoneIdiom ? 0.3 : 0.5
        // Capped at 1.5× (+50% from native). Higher values were available
        // but caused stroke-rendering blur and made the active page hard
        // to keep on-screen; pinching to ~2× was nearly always followed
        // by a double-tap back to 1×.
        scrollView.maximumZoomScale = 1.5
        scrollView.bouncesZoom = true
        scrollView.bounces = true
        scrollView.alwaysBounceVertical = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.showsVerticalScrollIndicator   = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = context.coordinator
        scrollView.delaysContentTouches = false
        // Allow both finger and pencil touches to drive the pan
        // recognizer — when the active tool is the cursor (or any
        // other non-drawing tool) the PKCanvasView yields its
        // interaction, so Apple Pencil drags need to fall through
        // to the scroll view. Without `.pencil` in this list the
        // pencil silently did nothing in cursor mode.
        scrollView.panGestureRecognizer.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue)
        ]
        // Two-finger pan only when both finger-drawing is on AND a
        // drawing tool is selected. See updateUIView for the same gate.
        let fingersDrawingNow0 = resolvedFingerDrawingEnabled && viewModel.selectedTool.isDrawingTool
        scrollView.panGestureRecognizer.minimumNumberOfTouches = fingersDrawingNow0 ? 2 : 1
        host.addSubview(scrollView)

        // Single content view holds every page-host stacked vertically.
        // viewForZooming returns this so pinch zooms the whole document.
        let contentView = UIView(frame: .zero)
        contentView.backgroundColor = .clear
        contentView.isUserInteractionEnabled = true
        scrollView.addSubview(contentView)

        // Floating overlay layer — hosts the audio-annotation pins for
        // the active page. `AudioPassthroughContainer` lets empty-area
        // taps fall through to PKCanvasView while still routing taps
        // on actual SwiftUI pin views. Re-parented to the active page
        // host as the user scrolls.
        let overlayLayer = AudioPassthroughContainer(frame: .zero)
        overlayLayer.backgroundColor = .clear
        overlayLayer.isUserInteractionEnabled = true
        contentView.addSubview(overlayLayer)

        // Audio pin overlays are mounted PER-PAGE inside each
        // `PageRenderer` below — the single global overlay that
        // used to live here re-parented onto the active page via
        // `installOverlayLayerIntoActivePage`, which lagged behind
        // the scroll and made pins appear to drift relative to
        // their pages. Per-page mounting eliminates the lag: each
        // overlay is a child of its page renderer and scrolls with
        // it mechanically.

        // Sticky notes — per-page mount, see `rebuildPageHosts`. The
        // legacy global single overlay was removed in Phase 3b.

        // Text block overlay — same floating-active-page model as
        // Text-block overlay — per-page mount, see `rebuildPageHosts`.
        // The legacy global single overlay was removed in Phase 3b.

        context.coordinator.host             = host
        context.coordinator.scrollView       = scrollView
        context.coordinator.contentView      = contentView
        context.coordinator.overlayLayer     = overlayLayer
        // `audioPinsHost` is intentionally left nil — audio pin
        // overlays now mount per-page inside each `PageRenderer`
        // (see the page-mount loop below). The coordinator's
        // `audioPinsHost` slot stays in the model for legacy
        // diagnostics but isn't populated.

        // Two-finger double tap → 100% zoom. The page-by-page two-finger
        // *swipe* navigation is intentionally absent — continuous scroll
        // makes it redundant, and freeing two-finger gestures unblocks the
        // canvas in Focus Mode for further extensions.
        let twoFingerDoubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTwoFingerDoubleTap)
        )
        twoFingerDoubleTap.numberOfTapsRequired = 2
        twoFingerDoubleTap.numberOfTouchesRequired = 2
        scrollView.addGestureRecognizer(twoFingerDoubleTap)

        // Apple Pencil double-tap — single interaction attached to
        // the stable scrollView so the gesture fires regardless of
        // which page's PKCanvasView is mounted. Earlier the
        // interaction was attached per-canvas inside `mountCanvas`,
        // which meant 2–3 instances existed at any moment (one per
        // warm-band canvas); only the most recently-mounted one
        // received events from iOS in practice, and unmounting the
        // active canvas during scroll silently broke double-tap
        // until the user scrolled enough to remount it.
        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = context.coordinator
        scrollView.addInteraction(pencilInteraction)

        // Single-finger double tap → fit-to-width.
        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap)
        )
        doubleTap.numberOfTapsRequired = 2
        doubleTap.numberOfTouchesRequired = 1
        doubleTap.cancelsTouchesInView = false
        // Don't steal double-taps that land on a UITextView — that's
        // word-select, not fit-to-width zoom. Same for the two-finger
        // variant so it doesn't clash with text selection either.
        doubleTap.delegate = context.coordinator
        twoFingerDoubleTap.delegate = context.coordinator
        scrollView.addGestureRecognizer(doubleTap)
        // NOTE: a single-tap "global dismiss" recognizer used to be
        // attached here to resign the keyboard on any tap outside a
        // UITextView. Even with `cancelsTouchesInView = false`, the
        // recognizer's mere presence on the scrollview interfered
        // with single-finger pan-to-scroll under some configurations
        // (the "scroll function is not working" report). The
        // per-page background-tap catcher in
        // `TextElementsOverlayView.showsBackgroundCatcher` covers
        // the in-page dismissal case without touching the scroll
        // gesture machinery; if global out-of-page dismissal is
        // needed later we'll do it through a UIKit window-level
        // tap-outside instead.

        // Defer initial layout to the next runloop so SwiftUI's frame
        // assignment has settled.
        context.coordinator.deferringInitialPageHostBuild = true
        DispatchQueue.main.async {
            context.coordinator.rebuildPageHosts()
            context.coordinator.deferringInitialPageHostBuild = false
            context.coordinator.scrollToPage(viewModel.currentPageIndex, animated: false)
            context.coordinator.installOverlayLayerIntoActivePage(animated: false)
            context.coordinator.installFlushHandler()
        }
        return host
    }

    // MARK: updateUIView

    func updateUIView(_ host: UIView, context: Context) {
        let coord = context.coordinator
        guard let scrollView = coord.scrollView else { return }

        let fingerDraws = resolvedFingerDrawingEnabled
        coord.fingerDrawingEnabled = fingerDraws

        // Pan gesture touch count: require two fingers only when a
        // drawing tool is active and finger-drawing is on. In cursor
        // mode (or any non-drawing tool) the canvas isn't consuming
        // finger input, so single-finger pan must scroll the document
        // — otherwise the user gets a frozen-looking page.
        let fingersDrawingNow = fingerDraws && viewModel.selectedTool.isDrawingTool
        // Shape tool + no Pencil detected: the shape overlay's
        // PencilFingerDragSurface claims single-finger drags for
        // shape creation, and both recognisers fire simultaneously —
        // the page scrolled underneath the drag, so the committed
        // rect came out squat and displaced from where the user drew.
        // Require two fingers to scroll, exactly like finger-drawing
        // mode. (With a Pencil, fingers scroll and the Pencil draws
        // the shape — the allowedTouchTypes split below handles it.)
        let inShapeMode = viewModel.selectedTool.isShapeMode
        let fingerCreatesShapes = inShapeMode && !InputCapabilityDetector.shared.hasPencil
        let desiredTouches = (fingersDrawingNow || fingerCreatesShapes) ? 2 : 1
        if scrollView.panGestureRecognizer.minimumNumberOfTouches != desiredTouches {
            scrollView.panGestureRecognizer.minimumNumberOfTouches = desiredTouches
        }

        // Dynamic allowedTouchTypes on the scroll's pan recognizer.
        // - Shape tool active: drop .pencil so Pencil drags belong to
        //   the shape-overlay's PencilFingerDragSurface and don't
        //   double-fire scroll + shape-create (this was producing a
        //   page that scrolled while the user tried to draw).
        // - Otherwise: both finger + Pencil scroll — the cursor-mode
        //   Pencil-scroll fix from earlier in this branch.
        let desiredTouchTypes: [NSNumber] = inShapeMode
            ? [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            : [NSNumber(value: UITouch.TouchType.direct.rawValue),
               NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        let currentTouchTypes = scrollView.panGestureRecognizer.allowedTouchTypes
        if currentTouchTypes != desiredTouchTypes {
            scrollView.panGestureRecognizer.allowedTouchTypes = desiredTouchTypes
        }

        // Drawing policy + tool propagate to every mounted canvas.
        coord.applyDrawingPolicyToAll(fingerDraws: fingerDraws)
        coord.applyToolToAll(viewModel.selectedTool)
        coord.applyOverlayHitTestingToAll(canvasInteractive: viewModel.canvasIsInteractive)
        // OPEN_ISSUES #1: per-tool overlay z-order promotion is gone.
        // With every overlay in one `PageOverlaysContainer`, SwiftUI
        // routes each tap to the element actually at the point — a
        // fixed ZStack order is all that's needed, no per-tool
        // `bringSubviewToFront` shuffling.

        // Page list change (autoAdd appended a page, or first run).
        coord.rebuildPageHostsIfNeeded()

        // External "scroll to page" requests from the page strip / keyboard.
        // Clear conditionally so a second tap landing while we're still
        // dispatched doesn't clobber the newer request.
        if let target = viewModel.pendingScrollPageIndex {
            // Next runloop: scrolling publishes the current page, which must
            // not happen while SwiftUI is updating views.
            DispatchQueue.main.async {
                guard viewModel.pendingScrollPageIndex == target else { return }
                viewModel.pendingScrollPageIndex = nil
                coord.scrollToPage(target, animated: true)
            }
        }

        // External zoom (minimap, etc.)
        if abs(scrollView.zoomScale - viewModel.zoomScale) > 0.001 {
            // While a fit is on its way to the view model, the view model
            // still holds the old zoom: don't put it back.
            if !coord.suppressZoomUpdate, !coord.isFitZoomPending {
                coord.suppressZoomUpdate = true
                scrollView.setZoomScale(viewModel.zoomScale, animated: false)
                coord.suppressZoomUpdate = false
            }
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject,
                             UIScrollViewDelegate,
                             PKCanvasViewDelegate,
                             UIPencilInteractionDelegate,
                             UIGestureRecognizerDelegate {

        let viewModel: EditorViewModel
        var fingerDrawingEnabled: Bool

        /// iPhone-only — cached `scrollView.bounds.width` from the
        /// last time we forced a fit-to-width zoom. Bounds change
        /// (rotation, sheet present/dismiss, split-view resize) drop
        /// us out of cache and re-fit; otherwise we leave the user's
        /// in-flight zoom alone. iPad never reads this.
        var phoneFitAppliedForWidth: CGFloat = -1

        /// The view model has not yet been told about a fit-to-width zoom.
        var isFitZoomPending = false

        /// Size of all pages at zoom 1. Use this for layout maths, not
        /// `scrollView.contentSize`: UIKit scales that with the zoom.
        private var baseContentSize = CGSize.zero

        private let pageGap: CGFloat
        private let warmBandPaddingFactor: CGFloat
        private let overlayWarmBandPaddingFactor: CGFloat
        /// Ceiling on simultaneously-mounted PKCanvasViews while a
        /// scroll is in flight. Unmounts are normally deferred to
        /// scroll-rest (mid-scroll teardown caused hitches), but with
        /// no ceiling a long fling accumulated one Metal-backed canvas
        /// per crossed page. Above the ceiling, pages outside the keep
        /// band (a full viewport away) are evicted even mid-scroll.
        /// 8 ≈ two viewports of A4 pages at 1× zoom — comfortably more
        /// than the warm band can legitimately hold.
        static let maxCanvasesWhileScrolling = 8
        /// Same idea for overlay trees (the heavier per-page build).
        /// Without a mid-scroll ceiling a long fling accumulated 13
        /// live overlay hosts, and their one-frame teardown at rest
        /// was the "stuck at the end of a scroll" hitch.
        static let maxOverlaysWhileScrolling = 8

        weak var host:         UIView?
        weak var scrollView:   UIScrollView?
        weak var contentView:  UIView?
        weak var overlayLayer: UIView?
        // Strong ref — UIHostingController keeps the SwiftUI overlay
        // alive. Released when the coordinator deinits (i.e. when the
        // editor view is dismissed).
        // Step 5 retired the V5 `AudioAnnotationCardsOverlayView`
        // global-overlay slot; audio is per-page now via the V6
        // `AudioElementsOverlayView` mounted inside each renderer.
        // The unused slot stays nil — leaving it here so future
        // diagnostic hooks have a place to live without a struct
        // change.
        var audioPinsHost: UIView?

        struct PageHostState {
            let pageId: UUID
            var frame: CGRect              // in contentView coords
            let renderer: PageRenderer     // always mounted (paper bg)
            /// SwiftUI `TemplatePatternView` mounted inside the
            /// renderer to paint the page's template pattern. Kept as
            /// a strong ref alongside the renderer so the controller
            /// outlives `mountCanvas` / `unmountCanvas` cycles.
            var templateHost: UIHostingController<TemplatePatternView>
            /// OPEN_ISSUES #1 — every interactive per-page overlay
            /// (stroke seed, legacy text-block, image, PDF page,
            /// highlight, audio, sticky note, V6 text element,
            /// lasso) is hosted inside ONE `PageOverlaysContainer`
            /// rather than nine separate `UIHostingController`s.
            /// A `_UIHostingView` claims its whole frame for
            /// hit-testing whenever it is interaction-enabled, so
            /// stacked separate hosts meant the topmost absorbed
            /// every tap before the overlays below it were reached.
            /// One host = one SwiftUI tree = correct internal hit
            /// routing. See `PageOverlaysContainer`.
            /// Lazily mounted when the page enters the warm band.
            /// `PageOverlaysContainer` is the heaviest per-page cost
            /// (nine overlay types in one SwiftUI tree) — deferring it
            /// keeps editor open + scroll from mounting every page at once.
            var overlaysHost: UIHostingController<PageOverlaysContainer>?
            var template: PageTemplate
            var canvasView: PKCanvasView?  // lazy-mounted when in warm band
            var saveTask: Task<Void, Never>?
            var strokeDecodeTask: Task<Void, Never>?
            var strokeDecodeGeneration: UInt = 0
            var isDirty: Bool = false
        }

        var hosts: [PageHostState] = []
        private var lastSnapshot: [UUID] = []     // page id list, for diffing
        /// Set while `makeUIView`'s deferred initial mount is
        /// pending — blocks `updateUIView` from duplicating it.
        var deferringInitialPageHostBuild = false
        private var lastActivePageId: UUID?
        var suppressZoomUpdate = false
        private var suppressActivePageUpdates = false
        private var isStrokeInProgress = false
        var appliedTool: CeciliasNotesTool?
        private var lastFingerDrawingEnabled: Bool?
        private var lastCanvasInteractive: Bool?
        private var lastMembershipUpdate: CFTimeInterval = 0
        /// Throttle for auto-add-page-on-bottom-stroke. Without this a
        /// flurry of short strokes near the bottom of the last page would
        /// spawn multiple pages back-to-back.
        private var lastAutoAddDate: Date = .distantPast

        /// Token for the `.inputCapabilityChanged` observer set up
        /// in `init`. Released in `deinit`. Step 3: re-applies the
        /// canvas drawing policy the moment the first pencil touch
        /// flips `InputCapabilityDetector.hasPencil`, so `.auto`
        /// mode users transitioning from finger-only to pencil
        /// don't have to wait for the next SwiftUI tick to lock the
        /// canvas down to pencilOnly.
        private nonisolated(unsafe) var capabilityObserver: NSObjectProtocol?
        private nonisolated(unsafe) var pixelEraserObserver: NSObjectProtocol?
        private nonisolated(unsafe) var imageHandoffObserver: NSObjectProtocol?
        private nonisolated(unsafe) var strokeRewriteObserver: NSObjectProtocol?
        private nonisolated(unsafe) var elementDragObserver: NSObjectProtocol?
        private nonisolated(unsafe) var liveInkObserver: NSObjectProtocol?

        // MARK: Live-ink state (ephemeral peer preview, protocol v2.4)

        /// Per-page transient overlay showing a paired peer's
        /// in-progress ink. Plain image views — NOT canvases, NOT
        /// persisted; removed when the durable drawing catches up,
        /// on TTL, on unmount, and on teardown.
        private var liveInkViews: [UUID: UIImageView] = [:]
        /// Drop out-of-order snapshots (two lanes can race).
        private var liveInkLastSeq: [UUID: UInt64] = [:]
        /// Stroke count of the last applied snapshot — the durable
        /// drawing supersedes the overlay once it has at least this
        /// many strokes.
        private var liveInkStrokeCount: [UUID: Int] = [:]
        private var liveInkTTLTasks: [UUID: Task<Void, Never>] = [:]
        /// Trailing re-send per page so the final stroke of a burst
        /// inside the throttle window still ships.
        private var liveInkTrailingTasks: [UUID: Task<Void, Never>] = [:]
        /// Safety net: if CloudKit never catches up (sync off on
        /// either side), the preview still shouldn't outlive the
        /// glance that needed it.
        private static let liveInkTTL: TimeInterval = 120
        private nonisolated(unsafe) var interactiveRectsObservers: [NSObjectProtocol] = []

        private struct PageInteractiveRects {
            var audio: [CGRect] = []
            var image: [CGRect] = []
        }

        private var interactiveRectCache: [UUID: PageInteractiveRects] = [:]
        /// Stroke snapshots captured at unmount time — flushed after
        /// scroll-rest. Keyed by pageId so a late async flush cannot
        /// overwrite ink the user added after remounting the page.
        private var pendingUnmountDrawings: [UUID: PKDrawing] = [:]
        /// Canvas indices queued while the user is actively scrolling.
        private var pendingCanvasMountIndices = Set<Int>()
        private var pendingCanvasMountTask: Task<Void, Never>?
        /// Overlay hosts deferred until scroll-rest or one-per-tick mount.
        private var pendingOverlayMountIndices = Set<Int>()
        private var pendingOverlayMountTask: Task<Void, Never>?
        /// Remaining page hosts to mount across runloop ticks.
        private var hostBuildQueue: [(page: Page, frame: CGRect)] = []
        private var hostBuildMaxW: CGFloat = 0

        init(viewModel: EditorViewModel,
             fingerDrawingEnabled: Bool,
             pageGap: CGFloat,
             warmBandPaddingFactor: CGFloat,
             overlayWarmBandPaddingFactor: CGFloat) {
            self.viewModel = viewModel
            self.fingerDrawingEnabled = fingerDrawingEnabled
            self.pageGap = pageGap
            self.warmBandPaddingFactor = warmBandPaddingFactor
            self.overlayWarmBandPaddingFactor = overlayWarmBandPaddingFactor
            super.init()
            self.capabilityObserver = NotificationCenter.default.addObserver(
                forName: .inputCapabilityChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                // queue: .main delivers on main; assume MainActor to
                // call the @MainActor capability + view-model reads
                // without an extra hop.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Re-read the mode from AppStorage at notification
                    // time. The resolved bool may flip from anyInput to
                    // pencilOnly (or vice versa) when hasPencil changes
                    // under `.auto` mode.
                    let raw = UserDefaults.standard.string(forKey: "ceciliasnotes.canvas.fingerDrawingMode")
                    let mode = raw.flatMap(FingerDrawingMode.init(rawValue:)) ?? .auto
                    let fingerDraws = mode.fingerDrawingEnabled(
                        hasPencil: InputCapabilityDetector.shared.hasPencil
                    )
                    self.fingerDrawingEnabled = fingerDraws
                    self.applyDrawingPolicyToAll(fingerDraws: fingerDraws)
                }
            }
            // Pixel-eraser width slider rebuilds the PKEraserTool on
            // every mounted canvas. Forced because the selectedTool
            // case doesn't change (.eraser(.pixel) → .eraser(.pixel))
            // — width lives in UserDefaults, which makePKTool reads
            // on every rebuild.
            self.pixelEraserObserver = NotificationCenter.default.addObserver(
                forName: .pixelEraserWidthChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                MainActor.assumeIsolated {
                    self.applyToolToAll(self.viewModel.selectedTool, force: true)
                }
            }
            self.imageHandoffObserver = NotificationCenter.default.addObserver(
                forName: .imageElementCrossPageHandoffRequested,
                object: nil,
                queue: .main
            ) { [weak self] note in
                // queue: .main delivers on the main thread, but
                // `Notification` itself isn't Sendable so we can't
                // capture it into a MainActor closure directly under
                // strict concurrency. Pull the Sendable primitives
                // out *before* the actor hop, then dispatch.
                guard let info = note.userInfo,
                      let elementId = info["elementId"] as? UUID,
                      let sourcePageId = info["currentPageId"] as? UUID,
                      let proposedX = info["proposedNormX"] as? Double,
                      let proposedY = info["proposedNormY"] as? Double
                else { return }
                MainActor.assumeIsolated {
                    self?.handleImageCrossPageHandoff(
                        elementId: elementId,
                        sourcePageId: sourcePageId,
                        proposedNormX: proposedX,
                        proposedNormY: proposedY
                    )
                }
            }
            self.elementDragObserver = NotificationCenter.default.addObserver(
                forName: .pageElementDragBegan, object: nil, queue: .main
            ) { [weak self] note in
                guard let pageId = note.userInfo?["pageId"] as? UUID else { return }
                MainActor.assumeIsolated { self?.raisePaper(ofPage: pageId) }
            }
            self.strokeRewriteObserver = NotificationCenter.default.addObserver(
                forName: .strokeContentRewritten,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let pageIds = note.userInfo?["pageIds"] as? [UUID] else { return }
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.cancelPendingSaves(forPageIds: pageIds)
                    // The stored ink is the newest: a canvas still marked
                    // unsaved would skip the reload and later save its old
                    // ink over it.
                    for i in self.hosts.indices where pageIds.contains(self.hosts[i].pageId) {
                        self.hosts[i].isDirty = false
                    }
                    self.reloadCanvases(forPageIds: pageIds)
                }
            }
            // Live ink from a paired same-household peer (protocol
            // v2.4). Sendable primitives extracted before the actor
            // hop, same pattern as the handoff observer above.
            self.liveInkObserver = NotificationCenter.default.addObserver(
                forName: MultipeerLiveInk.receivedNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let info = note.userInfo,
                      let notebookId = info[MultipeerLiveInk.UserInfoKey.notebookId] as? UUID,
                      let pageId = info[MultipeerLiveInk.UserInfoKey.pageId] as? UUID,
                      let seq = info[MultipeerLiveInk.UserInfoKey.seq] as? UInt64,
                      let drawingData = info[MultipeerLiveInk.UserInfoKey.drawingData] as? Data
                else { return }
                MainActor.assumeIsolated {
                    self?.handleIncomingLiveInk(
                        notebookId: notebookId,
                        pageId: pageId,
                        seq: seq,
                        drawingData: drawingData
                    )
                }
            }
            for rectCacheNote in [
                Notification.Name.audioElementsChanged,
                .mediaAttachmentsChanged,
                .shapeElementsChanged,
            ] {
                let token = NotificationCenter.default.addObserver(
                    forName: rectCacheNote,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.interactiveRectCache.removeAll()
                    }
                }
                interactiveRectsObservers.append(token)
            }
        }

        deinit {
            if let token = capabilityObserver {
                NotificationCenter.default.removeObserver(token)
            }
            if let token = pixelEraserObserver {
                NotificationCenter.default.removeObserver(token)
            }
            if let token = imageHandoffObserver {
                NotificationCenter.default.removeObserver(token)
            }
            if let token = elementDragObserver {
                NotificationCenter.default.removeObserver(token)
            }
            if let token = strokeRewriteObserver {
                NotificationCenter.default.removeObserver(token)
            }
            if let token = liveInkObserver {
                NotificationCenter.default.removeObserver(token)
            }
            for token in interactiveRectsObservers {
                NotificationCenter.default.removeObserver(token)
            }
            // Detach the sticky-notes hosting controller from its
            // parent VC so it doesn't outlive the editor screen as a
            // dangling child VC. Per-page hosting controllers are
            // detached inside `tearDownAllHosts`; this covers the one
            // installed in `makeUIView` that isn't part of the page
            // loop. Capturing as a local prevents the `MainActor`-only
            // call from running off-actor in a deinit chain.
            // Pencil double-tap and other interactions cleaned up when
            // their host views are released. Save tasks are cooperative
            // and will see Task.isCancelled on the next tick.
        }

        // MARK: Page hosts — diff + (re)build

        func rebuildPageHostsIfNeeded() {
            // `makeUIView` schedules the first mount on the next
            // runloop; `updateUIView` can fire first with an empty
            // host stack and duplicate the full tear-down/rebuild.
            if deferringInitialPageHostBuild && hosts.isEmpty {
                return
            }
            let snapshot = viewModel.pages.map(\.id)
            guard snapshot != lastSnapshot else {
                // Page list shape unchanged, but page metadata (size /
                // template) may have changed via Customise panel.
                applyPageMetadataChanges()
                return
            }
            // Fast path: pages appended at the end (the auto-add
            // case). Tearing down every host on a one-page append
            // causes the visible "page refresh" blink that drops any
            // in-flight stroke on the currently-active canvas. We
            // only need to mount the new pages — existing canvases,
            // overlay hosts, and PKDrawings can stay exactly where
            // they are.
            let pages = viewModel.pages
            if isPurelyAppended(old: lastSnapshot, new: snapshot),
               canAppendInPlace(newPages: pages) {
                let appendedStart = lastSnapshot.count
                let appendedPages = Array(pages[appendedStart...])
                appendPageHosts(appendedPages)
                return
            }
            // Incremental reconcile (2026-07-10): reuse hosts for
            // surviving pages, tear down only removed ones, mount only
            // added ones. The previous "rebuild from scratch on any
            // list change" tore down every UIKit host + SwiftUI
            // overlay tree + mounted PKCanvasView on the main thread;
            // a device log showed a page row flapping in and out of
            // the fetched list (open issue #3's un-deleter), which
            // turned that into a rebuild LOOP — multi-second stalls
            // with handwritingd reconnect storms. From-scratch builds
            // (empty host stack) still use the batched full build.
            if hosts.isEmpty {
                rebuildPageHosts()
            } else {
                reconcilePageHosts()
            }
        }

        /// True iff `new` equals `old` followed by zero or more
        /// additional page IDs (the auto-add / "+ new page" case).
        private func isPurelyAppended(old: [UUID], new: [UUID]) -> Bool {
            guard new.count > old.count else { return false }
            for i in 0..<old.count where old[i] != new[i] { return false }
            return true
        }

        /// True iff the appended pages don't widen `maxW` — if they
        /// did, every existing page would need to be re-centred
        /// horizontally, and the full rebuild path is simpler.
        private func canAppendInPlace(newPages: [Page]) -> Bool {
            let currentMaxW = hosts.map(\.frame.width).max() ?? 0
            let newMaxW = newPages.map { $0.pageSize.pointSize.width }.max() ?? 0
            return newMaxW <= currentMaxW + 0.5
        }

        /// Diff-based host reconcile for a changed page list. Hosts
        /// whose page survives keep their renderer, template host,
        /// overlay tree, mounted canvas, and in-flight stroke state —
        /// they are only re-framed. Removed pages flush dirty ink and
        /// tear down; added pages mount fresh. Index-based pending
        /// mount bookkeeping is invalidated by any reorder, so it is
        /// cancelled and re-derived by the forced membership pass.
        private func reconcilePageHosts() {
            guard contentView != nil else { return }
            let pages  = viewModel.pages
            let newIds = pages.map(\.id)
            guard newIds != lastSnapshot else {
                applyPageMetadataChanges()
                return
            }
            #if DEBUG
            let newSet = Set(newIds)
            let oldSet = Set(lastSnapshot)
            let added   = newIds.filter { !oldSet.contains($0) }.map { $0.uuidString.prefix(8) }
            let removed = lastSnapshot.filter { !newSet.contains($0) }.map { $0.uuidString.prefix(8) }
            dlog("[Hosts] reconcile count=\(newIds.count) added=\(added) removed=\(removed) — ids flapping here with no user page action = issue #3's un-deleter fighting a sweep")
            #endif

            hostBuildQueue.removeAll()
            pendingCanvasMountTask?.cancel()
            pendingCanvasMountTask = nil
            pendingCanvasMountIndices.removeAll()
            pendingOverlayMountTask?.cancel()
            pendingOverlayMountTask = nil
            pendingOverlayMountIndices.removeAll()
            flushPendingUnmountSaves()

            // Partition current hosts: survivors keep everything,
            // departures flush + tear down.
            let survivingIds = Set(newIds)
            var surviving: [UUID: PageHostState] = [:]
            for host in hosts {
                if survivingIds.contains(host.pageId) {
                    surviving[host.pageId] = host
                    continue
                }
                if host.isDirty,
                   let canvas = host.canvasView,
                   let page   = page(for: host.pageId) {
                    viewModel.savePage(page, drawing: canvas.inkToSave)
                }
                host.saveTask?.cancel()
                host.strokeDecodeTask?.cancel()
                host.canvasView?.removeFromSuperview()
                host.templateHost.detachFromParentVC()
                host.overlaysHost?.detachFromParentVC()
                host.renderer.removeFromSuperview()
            }

            // Lay out the new order, re-framing survivors in place.
            let maxW = pages.map { $0.pageSize.pointSize.width }.max()
                ?? PageSize.a4.pointSize.width
            var y: CGFloat = 0
            var reused: [PageHostState] = []
            reused.reserveCapacity(pages.count)
            var toMount: [(Page, CGRect)] = []
            for page in pages {
                let baseSize = page.pageSize.pointSize
                let frame = CGRect(
                    x: (maxW - baseSize.width) / 2,
                    y: y,
                    width: baseSize.width,
                    height: baseSize.height
                )
                y += baseSize.height + pageGap
                if var host = surviving[page.id] {
                    host.frame = frame
                    host.renderer.frame = frame
                    host.canvasView?.frame = frame
                    reused.append(host)
                } else {
                    toMount.append((page, frame))
                }
            }
            hosts = reused
            for (page, frame) in toMount {
                mountPageHost(page, frame: frame, contentMaxWidth: maxW, mountOverlays: false)
            }
            // `mountPageHost` appends — restore page-list order so
            // index-based lookups (`currentPageIndex`) stay aligned.
            let order = Dictionary(
                newIds.enumerated().map { ($0.element, $0.offset) },
                uniquingKeysWith: { first, _ in first }
            )
            hosts.sort { (order[$0.pageId] ?? .max) < (order[$1.pageId] ?? .max) }

            updateContentSize(width: maxW, height: max(0, y - pageGap))
            lastSnapshot = newIds
            hostBuildMaxW = maxW
            let activeIdx = viewModel.currentPageIndex
            if hosts.indices.contains(activeIdx) {
                ensureOverlaysMounted(at: activeIdx)
            }
            mountActivePageCanvasFirst()
            DispatchQueue.main.async { [weak self] in
                self?.updateCanvasMembership(force: true)
            }
        }

        func rebuildPageHosts() {
            guard contentView != nil else { return }
            let snapshot = viewModel.pages.map(\.id)
            if snapshot == lastSnapshot && !hosts.isEmpty {
                applyPageMetadataChanges()
                return
            }
            dlog("[Hosts] FULL rebuild count=\(snapshot.count) (had \(hosts.count) hosts) pages=\(snapshot.map { $0.uuidString.prefix(8) })")
            hostBuildQueue.removeAll()
            tearDownAllHosts()
            let pages   = viewModel.pages
            let maxW    = pages.map { $0.pageSize.pointSize.width }.max()
                ?? PageSize.a4.pointSize.width
            var y: CGFloat = 0
            var frames: [(Page, CGRect)] = []
            for page in pages {
                let baseSize = page.pageSize.pointSize
                let frame = CGRect(
                    x: (maxW - baseSize.width) / 2,
                    y: y,
                    width: baseSize.width,
                    height: baseSize.height
                )
                frames.append((page, frame))
                y += baseSize.height + pageGap
            }
            updateContentSize(width: maxW, height: max(0, y - pageGap))
            lastSnapshot = pages.map(\.id)
            hostBuildMaxW = maxW
            // Active page first so the first interactive frame lands
            // on the page the user is actually viewing.
            let activeIdx = viewModel.currentPageIndex
            if frames.indices.contains(activeIdx) {
                let active = frames.remove(at: activeIdx)
                frames.insert(active, at: 0)
            }
            hostBuildQueue = frames.map { ($0.0, $0.1) }
            continueHostBuild(batchSize: 1)
        }

        private func continueHostBuild(batchSize: Int) {
            guard contentView != nil else { return }
            let count = min(batchSize, hostBuildQueue.count)
            guard count > 0 else {
                let activeIdx = viewModel.currentPageIndex
                if hosts.indices.contains(activeIdx) {
                    ensureOverlaysMounted(at: activeIdx)
                }
                mountActivePageCanvasFirst()
                DispatchQueue.main.async { [weak self] in
                    self?.updateCanvasMembership(force: true)
                }
                return
            }
            for _ in 0..<count {
                let item = hostBuildQueue.removeFirst()
                mountPageHost(item.page, frame: item.frame, contentMaxWidth: hostBuildMaxW, mountOverlays: false)
            }
            if hostBuildQueue.isEmpty {
                let activeIdx = viewModel.currentPageIndex
                if hosts.indices.contains(activeIdx) {
                    ensureOverlaysMounted(at: activeIdx)
                }
                mountActivePageCanvasFirst()
                DispatchQueue.main.async { [weak self] in
                    self?.updateCanvasMembership(force: true)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.continueHostBuild(batchSize: batchSize)
                }
            }
        }

        /// Append `newPages` to the bottom of the existing host
        /// stack without touching any existing host. Used by the
        /// auto-add fast path — keeps the active canvas's PKDrawing
        /// and in-flight stroke intact while one extra page slides
        /// in below.
        private func appendPageHosts(_ newPages: [Page]) {
            guard contentView != nil else { return }
            // y picks up where the last existing host ended.
            var y: CGFloat = (hosts.last?.frame.maxY).map { $0 + pageGap } ?? 0
            let maxW = hosts.map(\.frame.width).max()
                ?? newPages.first?.pageSize.pointSize.width
                ?? PageSize.a4.pointSize.width
            for page in newPages {
                y = mountPageHost(page, atY: y, contentMaxWidth: maxW)
            }
            let height = max(0, y - pageGap)
            updateContentSize(width: maxW, height: height)
            lastSnapshot = viewModel.pages.map(\.id)
            // Non-forced membership refresh so canvases already mounted
            // on existing hosts stay mounted. The new page's canvas
            // will mount if it falls in the warm band; otherwise it
            // sits as paper until the user scrolls into it.
            updateCanvasMembership(force: false)
        }

        /// Mount one page's renderer / template host / overlays host
        /// at `y` and append a `PageHostState`. Returns the new `y`
        /// (advance for the next page). Extracted so the full
        /// rebuild and the append-only path share one canonical
        /// per-page mount.
        @discardableResult
        private func mountPageHost(
            _ page: Page,
            atY y: CGFloat,
            contentMaxWidth maxW: CGFloat
        ) -> CGFloat {
            let baseSize = page.pageSize.pointSize
            let frame = CGRect(
                x: (maxW - baseSize.width) / 2,
                y: y,
                width: baseSize.width,
                height: baseSize.height
            )
            mountPageHost(page, frame: frame, contentMaxWidth: maxW, mountOverlays: false)
            return y + baseSize.height + pageGap
        }

        private func mountPageHost(
            _ page: Page,
            frame: CGRect,
            contentMaxWidth maxW: CGFloat,
            mountOverlays: Bool = false
        ) {
            guard let contentView else { return }
            let baseSize = page.pageSize.pointSize
            let renderer = PageRenderer(pageSize: page.pageSize)
            renderer.frame = frame

                let templateHost: UIHostingController<TemplatePatternView> = NoSystemUndoHostingController(
                    rootView: TemplatePatternView(template: page.backgroundTemplate)
                )
                templateHost.view.backgroundColor = .clear
                templateHost.view.isUserInteractionEnabled = false
                templateHost.view.isHidden = false
                templateHost.view.translatesAutoresizingMaskIntoConstraints = false
                renderer.addSubview(templateHost.view)
                NSLayoutConstraint.activate([
                    templateHost.view.topAnchor.constraint(equalTo: renderer.topAnchor),
                    templateHost.view.leadingAnchor.constraint(equalTo: renderer.leadingAnchor),
                    templateHost.view.trailingAnchor.constraint(equalTo: renderer.trailingAnchor),
                    templateHost.view.bottomAnchor.constraint(equalTo: renderer.bottomAnchor),
                ])
                templateHost.attachAsChild(of: renderer)

                let pageCS = PageCoordinateSpace(baseSize: baseSize)

                contentView.addSubview(renderer)

            var overlaysHost: UIHostingController<PageOverlaysContainer>?
            if mountOverlays {
                overlaysHost = mountOverlaysHost(
                    page: page,
                    renderer: renderer,
                    coordinateSpace: pageCS
                )
            }

            hosts.append(PageHostState(
                pageId:       page.id,
                frame:        frame,
                renderer:     renderer,
                templateHost: templateHost,
                overlaysHost: overlaysHost,
                template:     page.backgroundTemplate
            ))
        }

        private func mountOverlaysHost(
            page: Page,
            renderer: PageRenderer,
            coordinateSpace pageCS: PageCoordinateSpace
        ) -> UIHostingController<PageOverlaysContainer> {
            let inputs = overlayInputs(for: page.id)
            let overlaysHost: UIHostingController<PageOverlaysContainer> = NoSystemUndoHostingController(
                rootView: PageOverlaysContainer(
                    viewModel: viewModel,
                    pageId: page.id,
                    notebookId: viewModel.notebook.id,
                    coordinateSpace: pageCS,
                    overlayInputs: inputs
                )
            )
            overlaysHost.view.backgroundColor = .clear
            overlaysHost.view.translatesAutoresizingMaskIntoConstraints = false
            renderer.addSubview(overlaysHost.view)
            NSLayoutConstraint.activate([
                overlaysHost.view.topAnchor.constraint(equalTo: renderer.topAnchor),
                overlaysHost.view.leadingAnchor.constraint(equalTo: renderer.leadingAnchor),
                overlaysHost.view.trailingAnchor.constraint(equalTo: renderer.trailingAnchor),
                overlaysHost.view.bottomAnchor.constraint(equalTo: renderer.bottomAnchor),
            ])
            overlaysHost.attachAsChild(of: renderer)
            return overlaysHost
        }

        private func overlayInputs(for pageId: UUID) -> EditorPageOverlayInputs {
            EditorPageOverlayInputs(
                selectedTool: viewModel.selectedTool,
                canvasView: viewModel.canvasForPageHandler?(pageId)
            )
        }

        /// Tell every loaded page about a new tool or canvas. Several pages
        /// can be on screen, and a tap must work the same on each.
        func refreshOverlayInputs() {
            for host in hosts {
                guard let overlaysHost = host.overlaysHost, let page = page(for: host.pageId) else { continue }
                let inputs = overlayInputs(for: host.pageId)
                if overlaysHost.rootView.overlayInputs == inputs { continue }
                overlaysHost.rootView = PageOverlaysContainer(
                    viewModel: viewModel,
                    pageId: host.pageId,
                    notebookId: viewModel.notebook.id,
                    coordinateSpace: PageCoordinateSpace(baseSize: page.pageSize.pointSize),
                    overlayInputs: inputs
                )
            }
        }

        private func ensureOverlaysMounted(at i: Int) {
            guard hosts.indices.contains(i),
                  hosts[i].overlaysHost == nil,
                  let page = page(for: hosts[i].pageId) else { return }
            dlog("[Overlays] mount idx=\(i) page=\(hosts[i].pageId.uuidString.prefix(8))")
            let pageCS = PageCoordinateSpace(baseSize: page.pageSize.pointSize)
            hosts[i].overlaysHost = mountOverlaysHost(
                page: page,
                renderer: hosts[i].renderer,
                coordinateSpace: pageCS
            )
        }

        private func unmountOverlays(at i: Int) {
            guard hosts.indices.contains(i),
                  let overlaysHost = hosts[i].overlaysHost else { return }
            dlog("[Overlays] unmount idx=\(i) page=\(hosts[i].pageId.uuidString.prefix(8))")
            pendingOverlayMountIndices.remove(i)
            overlaysHost.detachFromParentVC()
            overlaysHost.view.removeFromSuperview()
            hosts[i].overlaysHost = nil
        }

        private func tearDownAllHosts() {
            hostBuildQueue.removeAll()
            pendingCanvasMountTask?.cancel()
            pendingCanvasMountTask = nil
            pendingCanvasMountIndices.removeAll()
            pendingOverlayMountTask?.cancel()
            pendingOverlayMountTask = nil
            pendingOverlayMountIndices.removeAll()
            removeAllLiveInk()
            flushPendingUnmountSaves()
            for i in hosts.indices {
                if hosts[i].isDirty,
                   let canvas = hosts[i].canvasView,
                   let page   = page(for: hosts[i].pageId) {
                    viewModel.savePage(page, drawing: canvas.inkToSave)
                }
                hosts[i].saveTask?.cancel()
                hosts[i].canvasView?.removeFromSuperview()
                // Detach the four overlay hosting controllers from
                // their parent view controller before the renderer is
                // removed — otherwise the VC graph holds dangling
                // children whose `.view` no longer has a window.
                hosts[i].templateHost.detachFromParentVC()
                hosts[i].overlaysHost?.detachFromParentVC()
                hosts[i].renderer.removeFromSuperview()
            }
            hosts.removeAll()
        }

        /// Refresh `PageRenderer.template` / `PageRenderer.pageSize`
        /// when a page's metadata changed without the page list itself
        /// changing. Customise panel mutations land here. A change to
        /// `pageSize` reshapes the layout, so we trigger a full rebuild
        /// of host frames + content size in that case.
        private func applyPageMetadataChanges() {
            var needsLayoutRebuild = false
            for i in hosts.indices {
                guard let page = page(for: hosts[i].pageId) else { continue }
                let templateChanged = hosts[i].template != page.backgroundTemplate
                let pageSizeChanged = hosts[i].renderer.pageSize != page.pageSize
                if pageSizeChanged {
                    hosts[i].renderer.update(pageSize: page.pageSize)
                }
                if templateChanged {
                    hosts[i].template = page.backgroundTemplate
                    hosts[i].templateHost.rootView =
                        TemplatePatternView(template: page.backgroundTemplate)
                }
                if pageSizeChanged {
                    needsLayoutRebuild = true
                }
            }
            if needsLayoutRebuild {
                relayoutHosts()
            }
        }

        /// Recompute every host's frame in place (without tearing down
        /// canvases), then update the scroll view's content size. Used
        /// when the user changes a page's size via the Customise panel.
        private func relayoutHosts() {
            guard let contentView else { return }
            let pages = viewModel.pages
            guard pages.count == hosts.count else {
                // Page list shape changed — fall through to a full rebuild.
                rebuildPageHosts()
                return
            }
            let maxW = pages.map { $0.pageSize.pointSize.width }.max()
                ?? PageSize.a4.pointSize.width
            var y: CGFloat = 0
            for (i, page) in pages.enumerated() {
                let baseSize = page.pageSize.pointSize
                let frame = CGRect(
                    x: (maxW - baseSize.width) / 2,
                    y: y,
                    width: baseSize.width,
                    height: baseSize.height
                )
                hosts[i].frame = frame
                hosts[i].renderer.frame = frame
                hosts[i].canvasView?.frame = frame
                y += baseSize.height + pageGap
            }
            let height = max(0, y - pageGap)
            updateContentSize(width: maxW, height: height)
            // The contentView is a child of the scrollView; updating its
            // own frame is part of `updateContentSize`. Repaint pages.
            for h in hosts { h.renderer.setNeedsDisplay() }
            _ = contentView   // referenced for completeness
        }

        private func updateContentSize(width: CGFloat, height: CGFloat) {
            guard let scrollView, let contentView else { return }
            if abs(baseContentSize.width - width) > 0.5 { phoneFitAppliedForWidth = -1 }
            baseContentSize = CGSize(width: width, height: height)
            // Bounds and centre, not frame: a zoomed view has a transform.
            let scale = scrollView.zoomScale
            contentView.bounds = CGRect(origin: .zero, size: baseContentSize)
            contentView.center = CGPoint(x: width * scale / 2, y: height * scale / 2)
            scrollView.contentSize = CGSize(width: width * scale, height: height * scale)
            applyContentInset()
            applyPhoneFitToWidthIfNeeded()
        }

        /// iPhone-only: set the scroll view's zoom so the widest page
        /// fits the visible width with a small safe-area margin. Page
        /// sizes are stored as iPad-class point values (A4 ≈ 595pt,
        /// Letter ≈ 612pt) so without this they overflow the iPhone
        /// screen and text typed into elements lands off-screen.
        ///
        /// Runs once per scrollView bounds change — `phoneFitApplied`
        /// caches the bounds.width we last fit against. This keeps the user's
        /// subsequent manual zoom in place; we don't ratchet back to
        /// fit-to-width after every page mount.
        private func applyPhoneFitToWidthIfNeeded() {
            guard DeviceCapabilities.isPhoneIdiom,
                  let scrollView,
                  scrollView.bounds.width > 0,
                  baseContentSize.width > 0
            else { return }
            // Already fit against the current bounds — don't override
            // a user pinch.
            if abs(phoneFitAppliedForWidth - scrollView.bounds.width) < 0.5 { return }

            // Aim for 12pt of breathing room on each side so the page
            // edge doesn't kiss the screen edge.
            let target = (scrollView.bounds.width - 24) / baseContentSize.width
            let fit = max(scrollView.minimumZoomScale,
                          min(1.0, target))
            // Suppress scrollViewDidZoom's `viewModel.zoomScale = z`
            // assignment for the duration of the fit-to-width zoom.
            // Without this the delegate fires synchronously during
            // a SwiftUI layout pass (updateContentSize is reached
            // via the host's layoutSubviews hook), the @Published
            // write lands inside the view-update tick, and SwiftUI
            // emits "Publishing changes from within view updates"
            // a dozen times per page swap. The user-driven pinch
            // path still publishes normally.
            suppressZoomUpdate = true
            scrollView.setZoomScale(fit, animated: false)
            suppressZoomUpdate = false
            phoneFitAppliedForWidth = scrollView.bounds.width
            // Re-centre after zoom change.
            applyContentInset()
            // Catch up the view-model now that we're past the layout
            // pass — but defer one runloop tick so the assignment
            // lands outside SwiftUI's update cycle.
            isFitZoomPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isFitZoomPending = false
                guard let z = self.scrollView?.zoomScale,
                      abs(self.viewModel.zoomScale - z) > 0.001 else { return }
                self.viewModel.zoomScale = z
            }
        }

        /// Recompute the scroll view's content inset against its
        /// current bounds + content size. Called from
        /// `updateContentSize` (when the page list changes) AND from
        /// the host's `layoutSubviews` hook (when the window
        /// resizes / orientation flips / the editor cover first
        /// becomes visible at a non-zero bounds). The horizontal
        /// inset is what keeps the page visually centred — without
        /// re-firing on bounds change, an early layout pass with
        /// `bounds.width == 0` locks the inset at zero and the page
        /// stays pinned to the scroll view's left edge.
        func refreshContentInsetForBounds() {
            applyContentInset()
            // Refits only when the width changed (rotation), so a pinch
            // survives other layout passes. No-op on iPad.
            applyPhoneFitToWidthIfNeeded()
        }

        private func applyContentInset() {
            guard let scrollView else { return }
            // Centring compares the DISPLAYED extent to the viewport.
            let scale  = scrollView.zoomScale
            let width  = baseContentSize.width  * scale
            let height = baseContentSize.height * scale
            // Skip when bounds aren't yet sized — the host's
            // `layoutSubviews` will re-fire once SwiftUI gives the
            // representable its real frame.
            guard scrollView.bounds.width > 0, width > 0 else { return }

            // Centre the page TRULY — symmetric insets on both sides,
            // and (critically) pin the centred offset. A previous
            // version reserved the tool-palette strip on one side, but a
            // one-sided reservation is asymmetric and shifted a fitted
            // page off-centre ("leans to the side"). The palette is a
            // small draggable pill floating OVER the canvas; overlapping
            // the page edge beats pushing the page off-centre. Math lives
            // in `MagneticSnapMath.horizontalCentering` (unit-tested
            // across screen sizes / zooms).
            let centering = MagneticSnapMath.horizontalCentering(
                boundsWidth: scrollView.bounds.width,
                contentWidth: baseContentSize.width,
                zoomScale: scale
            )
            let leftInset  = centering.inset
            let rightInset = centering.inset

            let vInset = max(0, scrollView.bounds.height / 2 - height / 2)
            let newInset = UIEdgeInsets(
                top:    Swift.max(scrollView.bounds.height * 0.10, vInset),
                left:   leftInset,
                bottom: Swift.max(scrollView.bounds.height * 0.10, vInset),
                right:  rightInset
            )
            // Only assign when actually different — setting the
            // inset always triggers a `setContentOffset` adjustment
            // that can fight the user's in-flight scroll.
            if scrollView.contentInset != newInset {
                scrollView.contentInset = newInset
            }
            // THE actual centring step. Setting the inset alone does not
            // move `contentOffset.x`: UIScrollView leaves a fitting page
            // pinned wherever it was (usually `x == 0`, glued left with
            // the slack on the right) rather than at the one valid
            // centred offset. Pin it explicitly. Skip mid-gesture so we
            // never fight an in-flight pinch/scroll — the gesture end
            // re-centres via `snapToEdgesIfClose`. This is the piece the
            // inset-only approach was missing, i.e. why centring "was
            // never properly built."
            if let centeredX = centering.centeredOffsetX, !isActivelyScrolling {
                if abs(scrollView.contentOffset.x - centeredX) > 0.5 {
                    scrollView.contentOffset.x = centeredX
                }
            }
        }

        // MARK: Image cross-page hand-off

        /// Called when an image element's drag carried it past the
        /// top or bottom of its source page. We translate the
        /// proposed coords into the source-page's coordinate frame,
        /// find which mounted page host overlaps that point, and if
        /// it's different from the source page, rewrite the
        /// element's pageId + page relationship + normalizedY for
        /// the destination page's frame. SwiftData change
        /// notifications repaint both overlays automatically.
        /// Put the other pages' paper behind this page's, so an element
        /// dragged over the edge stays visible. The dragged view itself is
        /// not moved, which would cancel the drag.
        private func raisePaper(ofPage pageId: UUID) {
            guard let contentView,
                  let mine = hosts.first(where: { $0.pageId == pageId })?.renderer else { return }
            for host in hosts where host.renderer !== mine {
                contentView.insertSubview(host.renderer, belowSubview: mine)
            }
        }

        func handleImageCrossPageHandoff(
            elementId: UUID,
            sourcePageId: UUID,
            proposedNormX proposedX: Double,
            proposedNormY proposedY: Double
        ) {
            guard let source = hosts.first(where: { $0.pageId == sourcePageId }) else { return }
            let ctx = StorageService.shared.context
            let descriptor = FetchDescriptor<PageElement>(
                predicate: #Predicate<PageElement> { $0.id == elementId }
            )
            guard let element = (try? ctx.fetch(descriptor))?.first else { return }

            // The page under the element's centre gets it, exactly where
            // it was dropped, moved only as far as needed to fit.
            let x = source.frame.minX + CGFloat(proposedX) * source.frame.width
            let y = source.frame.minY + CGFloat(proposedY) * source.frame.height
            let height = CGFloat(element.normalizedHeight) * source.frame.height
            let bands = hosts.enumerated().map {
                MagneticSnapMath.PageBand(index: $0.offset,
                                          minY: $0.element.frame.minY,
                                          maxY: $0.element.frame.maxY)
            }
            guard let band = MagneticSnapMath.page(atCentre: y + height / 2, bands: bands) else { return }
            let dest = hosts[band.index]
            let before = LassoTransformUndo.capture(elementIds: [elementId], context: ctx)
            if dest.pageId != sourcePageId {
                // Same size on a page with another format.
                element.normalizedWidth = min(1, element.normalizedWidth * Double(source.frame.width / dest.frame.width))
                element.normalizedHeight = min(1, element.normalizedHeight * Double(source.frame.height / dest.frame.height))
            }
            let destNormX = max(0, min(1 - element.normalizedWidth,
                                       Double((x - dest.frame.minX) / dest.frame.width)))
            let destNormY = max(0, min(1 - element.normalizedHeight,
                                       Double((y - dest.frame.minY) / dest.frame.height)))

            element.pageId      = dest.pageId
            element.normalizedX = destNormX
            element.normalizedY = destNormY
            element.updatedAt   = Date()
            do {
                try ctx.save()
            } catch {
                // Failure here strands the element half-moved —
                // the @Bindable model already has the new pageId
                // in memory, but persistence still points at the
                // old page. After the next app launch the element
                // jumps back. Log so a "my image went back to the
                // wrong page" report surfaces in device logs.
                #if DEBUG
                dlog("[CrossPage] handoff SAVE FAILED elementId=\(elementId) sourcePage=\(sourcePageId) destPage=\(dest.pageId): \(error)")
                #endif
            }

            StrokeCommit.stampPage(pageId: sourcePageId, context: ctx)
            StrokeCommit.stampPage(pageId: dest.pageId, context: ctx)
            LassoTransformUndo.register(
                before: before,
                after: LassoTransformUndo.capture(elementIds: [elementId], context: ctx),
                actionName: "Move"
            )

            // SwiftData saves on the main context don't drive the
            // overlays here — each per-kind overlay uses a manual
            // `refreshTick` bumped by a `Notification.Name` (the
            // overlays render under per-page UIHostingControllers
            // mounted by this coordinator, so they don't get an
            // injected `@Environment(\.modelContext)` change signal).
            // Without the post below the source overlay keeps
            // painting the element until its next unrelated refresh
            // and the destination overlay misses it entirely — which
            // is the "image won't cross pages" bug for images and
            // the "shape flickers / disappears" symptom for shapes.
            // Post the right kind-specific signal so both ends
            // re-fetch. UserInfo carries source + destination page
            // ids so the source overlay can defer its refresh by
            // one runloop tick — without that, both overlays
            // refresh on the same tick and SwiftUI's render commit
            // briefly shows neither (source has dropped the element
            // already, destination's render of the new mount lands
            // on the next frame). The deferred refresh shifts the
            // ordering so the destination renders FIRST, then the
            // source clears — the user sees the shape jump across
            // pages instead of flickering through an empty frame.
            let userInfo: [AnyHashable: Any] = [
                "sourcePageId": sourcePageId,
                "destPageId":   dest.pageId,
                "elementId":    elementId
            ]
            switch element.kind {
            case .image:
                NotificationCenter.default.post(name: .mediaAttachmentsChanged, object: nil, userInfo: userInfo)
            case .shape:
                NotificationCenter.default.post(name: .shapeElementsChanged, object: nil, userInfo: userInfo)
            case .stickyNote:
                NotificationCenter.default.post(name: .stickyNotesChanged, object: nil, userInfo: userInfo)
            case .text:
                NotificationCenter.default.post(name: .textElementsChanged, object: nil, userInfo: userInfo)
            case .audio:
                NotificationCenter.default.post(name: .audioElementsChanged, object: nil, userInfo: userInfo)
            default:
                break
            }
        }

        // MARK: Canvas membership (lazy mount/unmount)

        /// True while the user's finger is down or a flick is
        /// decelerating. During that window `updateCanvasMembership`
        /// runs in a lightweight mode: it mounts only pages entering
        /// the actually-VISIBLE viewport (a canvas the user can see
        /// must exist) and defers warm-band prefetch mounts AND all
        /// unmounts to scroll-rest. Mounting is the expensive step —
        /// PKCanvasView alloc + PKDrawing decode on the main thread
        /// — and running it mid-scroll was the recurring "tiny lag
        /// while resuming smooth scroll" hitch: every page crossing
        /// the padded band cost a frame spike. The full band pass
        /// re-runs from the didEnd callbacks.
        private(set) var isActivelyScrolling = false

        func setActivelyScrolling(_ active: Bool) {
            guard isActivelyScrolling != active else { return }
            isActivelyScrolling = active
            if !active {
                flushPendingCanvasMounts()
                // Settle active page before membership so the single
                // overlay host mounts on the page the user landed on.
                updateActivePageFromScroll(force: true)
                updateCanvasMembership()
                flushPendingOverlayMounts()
                // The throttle may have swallowed the last few
                // scroll ticks — publish the final resting viewport
                // so the minimap doesn't stop a hair off-position.
                if let scrollView {
                    lastViewportPost = CACurrentMediaTime()
                    NotificationCenter.default.post(
                        name: .ceciliasNotesCanvasViewportDidChange,
                        object: nil,
                        userInfo: [
                            "offset": scrollView.contentOffset,
                            "zoom":   scrollView.zoomScale,
                        ]
                    )
                }
            }
        }

        /// Mount only the active page's canvas on the first editor frame;
        /// remaining warm-band pages mount on the next tick.
        private func mountActivePageCanvasFirst() {
            guard let contentView else { return }
            let idx = viewModel.currentPageIndex
            guard hosts.indices.contains(idx),
                  hosts[idx].canvasView == nil else { return }
            ensureOverlaysMounted(at: idx)
            mountCanvas(at: idx, in: contentView)
        }

        func updateCanvasMembership(force: Bool = false) {
            guard let scrollView, let contentView else { return }
            let viewportTop    = scrollView.contentOffset.y
            let viewportBottom = viewportTop + scrollView.bounds.height
            let canvasPad = isActivelyScrolling
                ? 0
                : scrollView.bounds.height * warmBandPaddingFactor
            let overlayPad = isActivelyScrolling
                ? 0
                : scrollView.bounds.height * overlayWarmBandPaddingFactor
            let canvasWarmTop    = viewportTop - canvasPad
            let canvasWarmBottom = viewportBottom + canvasPad
            let overlayWarmTop    = viewportTop - overlayPad
            let overlayWarmBottom = viewportBottom + overlayPad
            // Hysteresis (2026-07-11, device-log confirmed): the
            // mount band and the unmount threshold MUST differ. With
            // a single band, a page sitting on the border flips
            // mounted→unmounted→mounted across consecutive membership
            // passes, and a scroll sweep churns every page it crosses
            // — each canvas mount re-applies a full PKDrawing render
            // and each overlay mount builds a nine-overlay SwiftUI
            // tree, all on main. A freeze capture showed exactly that
            // loop (mass mount → mass unmount → remount) starving
            // touch delivery with the runloop still turning, so the
            // hang watchdog never fired. Once mounted, a host now
            // survives until it drifts a full extra viewport beyond
            // its band.
            let keepPad = scrollView.bounds.height
            var deferredUnmountSaves = false
            var didMountThisPass = false
            var mountedCanvasCount = hosts.reduce(0) { $0 + ($1.canvasView != nil ? 1 : 0) }
            var mountedOverlayCount = hosts.reduce(0) { $0 + ($1.overlaysHost != nil ? 1 : 0) }
            // Unmount budget per pass. The first rest pass after a
            // long fling used to tear down EVERY out-of-band host in
            // one frame — device log: 8 overlay trees + 5 canvases
            // dismantled together, felt as a "stuck" beat right as
            // the scroll settles. Trim a few per pass; `trimBacklog`
            // chains another (cheap) pass next runloop tick until
            // clean.
            let unmountBudget = 3
            var canvasUnmountsThisPass = 0
            var overlayUnmountsThisPass = 0
            var trimBacklog = false

            for i in hosts.indices {
                let f = hosts[i].frame
                let scale = scrollView.zoomScale
                let scaled = CGRect(
                    x:      f.origin.x * scale,
                    y:      f.origin.y * scale,
                    width:  f.width    * scale,
                    height: f.height   * scale
                )
                let inCanvasBand = scaled.maxY >= canvasWarmTop && scaled.minY <= canvasWarmBottom
                let inOverlayBand = scaled.maxY >= overlayWarmTop && scaled.minY <= overlayWarmBottom
                let inCanvasKeepBand = scaled.maxY >= canvasWarmTop - keepPad
                    && scaled.minY <= canvasWarmBottom + keepPad
                let inOverlayKeepBand = scaled.maxY >= overlayWarmTop - keepPad
                    && scaled.minY <= overlayWarmBottom + keepPad
                if inCanvasBand {
                    if hosts[i].canvasView == nil {
                        if isActivelyScrolling {
                            // One synchronous mount per pass (~10 Hz),
                            // and only for a page intersecting the RAW
                            // viewport: the page the user is looking at
                            // gets its ink promptly. Deferring every
                            // mid-scroll mount showed blank paper for
                            // the whole sweep, then the rest-time flush
                            // mounted every crossed page in one burst.
                            if !didMountThisPass,
                               scaled.maxY >= viewportTop, scaled.minY <= viewportBottom {
                                didMountThisPass = true
                                mountCanvas(at: i, in: contentView)
                                mountedCanvasCount += 1
                            } else {
                                pendingCanvasMountIndices.insert(i)
                            }
                        } else if scaled.maxY >= viewportTop, scaled.minY <= viewportBottom {
                            // Visible RIGHT NOW — the user is looking
                            // at this page, so its ink mounts
                            // synchronously.
                            mountCanvas(at: i, in: contentView)
                            mountedCanvasCount += 1
                        } else {
                            // At-rest warm-band prefetch. Mounting
                            // these synchronously stacked every
                            // off-screen PKCanvasView alloc +
                            // PKDrawing decode into ONE pass — at
                            // editor open that was 3-4 canvas decodes
                            // in a single frame, the "laggy initially"
                            // report. The scheduler mounts one per
                            // runloop tick and re-checks the band at
                            // mount time.
                            pendingCanvasMountIndices.insert(i)
                        }
                    }
                } else if !inCanvasKeepBand && hosts[i].canvasView != nil && !force {
                    // At rest: normal trim. Mid-scroll: only under
                    // pressure — a long fling otherwise accumulates
                    // every crossed PKCanvasView (device log: all 13
                    // of a 13-page notebook mounted at once), and a
                    // dozen live Metal-backed canvases is compositor
                    // load the user reads as "laggy". The keep band
                    // sits a full viewport beyond the warm band, so an
                    // evicted page can't flip back next tick; dirty
                    // drawings go through the deferred/async save path
                    // either way.
                    if !isActivelyScrolling
                        || mountedCanvasCount > Self.maxCanvasesWhileScrolling {
                        if canvasUnmountsThisPass < unmountBudget {
                            unmountCanvas(at: i, deferStorageSave: true)
                            canvasUnmountsThisPass += 1
                            mountedCanvasCount -= 1
                            deferredUnmountSaves = true
                        } else {
                            trimBacklog = true
                        }
                    }
                }
                // Any page inside the overlay band queues its overlay
                // mount (batched 1/16 ms by the scheduler). The old
                // "active page only" rule meant text/audio/sticky
                // elements POPPED IN visibly after scrolling onto a
                // page — the ink (canvas) arrived first, the elements
                // only once the page became active at rest, which
                // read as a glitch. Cost is bounded by the keep band
                // (~3 pages of overlay trees alive).
                if inOverlayBand {
                    if hosts[i].overlaysHost == nil {
                        pendingOverlayMountIndices.insert(i)
                    }
                } else if hosts[i].overlaysHost != nil && !inOverlayKeepBand && !force {
                    // Sticky overlays: a page that already paid the
                    // overlay-tree build cost keeps it while anywhere
                    // near the viewport. The old rule unmounted every
                    // non-active page's overlays on every at-rest
                    // pass, so sweeping N pages churned N mount+
                    // unmount cycles of the heaviest per-page cost.
                    //
                    // Mid-scroll, trim only under pressure (mirror of
                    // the canvas cap): with the active-page pruner
                    // gone, a long fling piled up 13 live overlay
                    // trees whose teardown then landed in one frame
                    // at rest — the "stuck at the end of a big
                    // scroll" report.
                    if !isActivelyScrolling
                        || mountedOverlayCount > Self.maxOverlaysWhileScrolling {
                        if overlayUnmountsThisPass < unmountBudget {
                            unmountOverlays(at: i)
                            overlayUnmountsThisPass += 1
                            mountedOverlayCount -= 1
                        } else {
                            trimBacklog = true
                        }
                    }
                }
            }
            // Flush even mid-scroll: the scheduler batches one overlay
            // tree per 16 ms and re-checks the band per mount, so a
            // sweep pays at most a frame here and there instead of
            // showing element-less pages until rest.
            flushPendingOverlayMounts()
            // At rest, drain the warm-band canvas prefetch queue too
            // (one mount per tick). Mid-scroll the queue keeps
            // deferring to the rest flush in `setActivelyScrolling`,
            // preserving the scroll-time mount policy.
            if !isActivelyScrolling {
                flushPendingCanvasMounts()
            }
            // Unmount budget hit with hosts still out of band — chain
            // one more (cheap) pass next tick so the trim drains a
            // few per frame instead of all at once. Mid-scroll the
            // ongoing scroll ticks drive the next pass anyway.
            if trimBacklog && !isActivelyScrolling {
                DispatchQueue.main.async { [weak self] in
                    self?.updateCanvasMembership()
                }
            }
            #if DEBUG
            // Invariant tripwire. The mount/unmount policy above has
            // regressed twice by ACCUMULATION (13 canvases after a
            // fling; 13 overlay trees whose one-frame teardown was a
            // visible hitch) — and both were only caught by reading
            // device logs after a "feels laggy" report. Slack of
            // budget+2 over the scroll caps covers legitimate
            // transients (zoomed-out bands, trim in flight). If this
            // line ever appears in a log, the membership policy is
            // piling hosts up again — treat it as a bug, not noise.
            let capSlack = Self.maxCanvasesWhileScrolling + unmountBudget + 2
            let overlaySlack = Self.maxOverlaysWhileScrolling + unmountBudget + 2
            if mountedCanvasCount > capSlack || mountedOverlayCount > overlaySlack {
                dlog("[Membership] INVARIANT VIOLATION — canvases=\(mountedCanvasCount)/\(capSlack) overlays=\(mountedOverlayCount)/\(overlaySlack) scrolling=\(isActivelyScrolling); host pile-up regression, see 53338b4")
            }
            #endif
            if deferredUnmountSaves {
                flushPendingUnmountSaves()
            }
            dlog("[Membership] offset=\(Int(viewportTop)) zoom=\(String(format: "%.2f", scrollView.zoomScale)) scrolling=\(isActivelyScrolling) force=\(force) canvases=\(hosts.filter { $0.canvasView != nil }.count) overlays=\(hosts.filter { $0.overlaysHost != nil }.count)")
        }

        private func flushPendingCanvasMounts() {
            guard !pendingCanvasMountIndices.isEmpty else { return }
            let indices = pendingCanvasMountIndices
            pendingCanvasMountIndices.removeAll()
            scheduleCanvasMounts(indices)
        }

        /// Mount at most one PKCanvasView per runloop tick so scroll-
        /// rest cannot spike the main thread decoding every warm-band
        /// page in a single frame.
        private func scheduleCanvasMounts(_ indices: Set<Int>) {
            guard let contentView, !indices.isEmpty else { return }
            pendingCanvasMountTask?.cancel()
            var queue = indices.sorted()
            pendingCanvasMountTask = Task { @MainActor [weak self] in
                guard let self else { return }
                while !queue.isEmpty {
                    guard !Task.isCancelled else { return }
                    let i = queue.removeFirst()
                    guard self.hosts.indices.contains(i),
                          self.hosts[i].canvasView == nil,
                          self.isHostNearViewport(i) else { continue }
                    self.mountCanvas(at: i, in: contentView)
                    if queue.isEmpty { break }
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
        }

        /// True when host `i` is within the padded canvas warm band
        /// for the CURRENT scroll position. Deferred mount queues
        /// accumulate every page crossed during a sweep; without this
        /// re-check at mount time the rest flush mounted all of them
        /// and the next membership pass unmounted most again (device
        /// log: 7 mounts then 5 unmounts in a burst at scroll rest).
        private func isHostNearViewport(_ i: Int) -> Bool {
            guard let scrollView, hosts.indices.contains(i) else { return false }
            let viewportTop = scrollView.contentOffset.y
            let viewportBottom = viewportTop + scrollView.bounds.height
            let pad = scrollView.bounds.height * warmBandPaddingFactor
            let f = hosts[i].frame
            let scale = scrollView.zoomScale
            let minY = f.origin.y * scale
            let maxY = (f.origin.y + f.height) * scale
            return maxY >= viewportTop - pad && minY <= viewportBottom + pad
        }

        private func flushPendingOverlayMounts() {
            guard !pendingOverlayMountIndices.isEmpty else { return }
            let indices = pendingOverlayMountIndices
            pendingOverlayMountIndices.removeAll()
            scheduleOverlayMounts(indices)
        }

        /// Mount at most one `PageOverlaysContainer` per runloop tick
        /// so scrolling through a long notebook cannot wedge the main
        /// thread mounting every overlay tree in one frame.
        private func scheduleOverlayMounts(_ indices: Set<Int>) {
            guard !indices.isEmpty else { return }
            pendingOverlayMountTask?.cancel()
            var queue = indices.sorted()
            pendingOverlayMountTask = Task { @MainActor [weak self] in
                guard let self else { return }
                while !queue.isEmpty {
                    guard !Task.isCancelled else { return }
                    let i = queue.removeFirst()
                    guard self.isHostNearViewport(i) else { continue }
                    self.ensureOverlaysMounted(at: i)
                    if queue.isEmpty { break }
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
        }

        private func mountCanvas(at i: Int, in contentView: UIView) {
            guard i < hosts.count else { return }
            guard let page = page(for: hosts[i].pageId) else { return }
            let pageId = hosts[i].pageId
            dlog("[Canvas] mount idx=\(i) page=\(pageId.uuidString.prefix(8))")
            // A remount supersedes any deferred unmount snapshot.
            pendingUnmountDrawings.removeValue(forKey: pageId)
            let frame = hosts[i].frame

            // `CeciliasNotesPKCanvasView` overrides `addGestureRecognizer` to
            // reject `UIHoverGestureRecognizer` at install time —
            // prevents the iPadOS 17.5+ Pencil-hover layout pass that
            // shifted rendered strokes. See
            // `Documentation/MEDIA_SUBSYSTEM_AUDIT.md` §6.D.
            let canvas = CeciliasNotesPKCanvasView(frame: frame)
            canvas.delegate = self
            canvas.backgroundColor = .clear
            canvas.isOpaque = false
            canvas.isScrollEnabled = false
            canvas.maximumZoomScale = 1
            canvas.minimumZoomScale = 1
            canvas.contentInsetAdjustmentBehavior = .never
            canvas.drawingPolicy = fingerDrawingEnabled ? .anyInput : .pencilOnly
            // Render stroke colours literally rather than letting PencilKit
            // auto-invert them for "contrast" in dark mode. Without this,
            // a user picking white in a dark-themed app sees their stroke
            // come out as dark grey because PencilKit treats the canvas
            // as dark and flips white → near-black. The page renderer
            // behind the canvas keeps its own trait-aware paper colour.
            canvas.overrideUserInterfaceStyle = .light

            // Step 8: read via the in-memory cache first; fall
            // back to the V6 stroke singleton on miss and warm the
            // cache with the decoded drawing for next time. On a
            // miss BOTH the blob fetch and the decode run off-main:
            // reading a multi-MB stroke blob out of SQLite on the
            // main thread at mount time was a per-page hitch every
            // time an inked page crossed the warm band while
            // scrolling.
            if let cached = StrokeCache.shared.drawing(forPage: pageId) {
                applyInk(cached, to: canvas)
            } else {
                applyInk(PKDrawing(), to: canvas)
                hosts[i].strokeDecodeTask?.cancel()
                hosts[i].strokeDecodeGeneration &+= 1
                let generation = hosts[i].strokeDecodeGeneration
                let container = StorageService.shared.container
                hosts[i].strokeDecodeTask = Task.detached(priority: .userInitiated) { [weak canvas] in
                    let bg = ModelContext(container)
                    let descriptor = FetchDescriptor<PageElement>(
                        predicate: #Predicate<PageElement> {
                            $0.pageId == pageId && $0.deletedAt == nil
                        }
                    )
                    let elements = (try? bg.fetch(descriptor)) ?? []
                    guard let data = elements
                            .first(where: { $0.kind == .stroke })?
                            .strokeContent?.strokeData,
                          !data.isEmpty,
                          let drawing = try? PKDrawing(data: data) else { return }
                    while await self.isStrokeInProgress {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    await MainActor.run { [weak self, weak canvas] in
                        guard let self, let canvas,
                              i < self.hosts.count,
                              self.hosts[i].strokeDecodeGeneration == generation,
                              self.hosts[i].canvasView === canvas,
                              canvas.superview != nil
                        else { return }
                        // Ink drawn while the page was loading goes on top
                        // of what was there; it must not replace it.
                        let drawing = self.hosts[i].isDirty
                            ? PKDrawing(strokes: drawing.strokes + canvas.drawing.strokes) : drawing
                        dlog("[Canvas] drawing APPLIED (mount decode) page=\(pageId.uuidString.prefix(8)) strokes=\(drawing.strokes.count)")
                        self.applyInk(drawing, to: canvas)
                        StrokeCache.shared.cache(drawing, forPage: pageId)
                        self.clearLiveInkIfSuperseded(
                            pageId: pageId, durableStrokeCount: drawing.strokes.count
                        )
                    }
                }
            }
            applyTool(viewModel.selectedTool, to: canvas)
            // Honour current text-mode state at mount time. Without
            // this a canvas mounted while the user is already in
            // text mode would intercept finger taps for the first
            // tool-change cycle.
            // Disable canvas hit-testing for any non-drawing tool (text /
            // image / sticky-note). PKCanvasView's gesture recognisers
            // greedily consume finger taps even in `.pencilOnly` mode,
            // which prevents the SwiftUI overlays underneath
            // (ImageAttachmentsView, TextBlockOverlayView,
            // StickyNotesOverlayView) from ever seeing taps. Tying this to
            // `isDrawingTool` keeps Pencil drawing disabled in those modes
            // (acceptable — the user explicitly switched away from a
            // drawing tool) while letting finger taps reach the overlays.
            // Phase 5E: single-source `canvasIsInteractive` (tool +
            // mode axis combined) — see `EditorStateMachine`.
            canvas.isUserInteractionEnabled = viewModel.canvasIsInteractive

            // Tap-through for interactive elements. While a drawing tool
            // is active the canvas is interaction-enabled and would
            // otherwise swallow every finger tap — including taps on an
            // audio strip's play button or an image/sticky/text element
            // underneath. Yield finger taps that land on such an element
            // to the overlay below; Pencil keeps drawing everywhere.
            let canvasPageId = page.id
            canvas.shouldYieldTouchToOverlay = { [weak self, weak canvas] point, event in
                guard let self, let canvas else { return false }
                // Pencil must always draw — never yield.
                if let touches = event?.allTouches,
                   touches.contains(where: { $0.type == .pencil }) {
                    return false
                }
                let size = canvas.bounds.size
                guard size.width > 0, size.height > 0 else { return false }
                // Audio play buttons must work under drawing tools.
                if self.pointHitsAudioElement(
                    point, pageId: canvasPageId, pageSize: size
                ) {
                    return true
                }
                // Drawing tools should never yield to image overlays:
                // the overlay has `allowsHitTesting(false)` while a
                // drawing tool is active, so a yield here strands the
                // finger touch between two views that both refuse it.
                if self.viewModel.selectedTool.isDrawingTool {
                    return false
                }
                return self.pointHitsImageElement(
                    point, pageId: canvasPageId, pageSize: size
                )
            }

            // Pencil double-tap is now wired ONCE at the scrollView
            // level during `makeUIView` — no per-canvas interaction
            // here. Attaching one interaction per warm-band canvas
            // produced silent dropouts when the active canvas
            // unmounted during scroll.

            // Hover-recogniser rejection happens inside
            // `CeciliasNotesPKCanvasView.addGestureRecognizer`. No post-hoc walk
            // is required — see the subclass's header comment.

            contentView.addSubview(canvas)

            hosts[i].canvasView = canvas

            // Keep the overlay layer (audio pins + sticky notes) above
            // every newly-mounted canvas in z-order. Without this,
            // PKCanvasView claims finger hit-tests inside its bounds
            // and the overlays never see taps. Pencil events bypass
            // the overlay via `AudioPassthroughContainer.hitTest`'s
            // stylus check, so this doesn't block drawing.
            if let overlayLayer { contentView.bringSubviewToFront(overlayLayer) }

            // Active-page binding — see updateActivePageFromScroll for the
            // primary ownership of `viewModel.canvasView`.
            if hosts[i].pageId == lastActivePageId {
                viewModel.canvasView = canvas
                refreshOverlayInputs()
            }
        }

        private func unmountCanvas(at i: Int, deferStorageSave: Bool = false) {
            guard i < hosts.count, let canvas = hosts[i].canvasView else { return }
            let pageId = hosts[i].pageId
            dlog("[Canvas] unmount idx=\(i) page=\(pageId.uuidString.prefix(8)) deferSave=\(deferStorageSave)")
            if hosts[i].isDirty {
                let drawing = canvas.inkToSave
                StrokeCache.shared.cache(drawing, forPage: pageId)
                hosts[i].isDirty = false
                if deferStorageSave {
                    pendingUnmountDrawings[pageId] = drawing
                } else if let page = page(for: pageId) {
                    // Async: unmounts happen mid-scroll as pages
                    // cross the warm band — encode must not block
                    // the scroll frame.
                    viewModel.savePageAsync(page, drawing: drawing)
                }
            }
            hosts[i].saveTask?.cancel()
            hosts[i].saveTask = nil
            hosts[i].strokeDecodeTask?.cancel()
            hosts[i].strokeDecodeTask = nil
            canvas.removeFromSuperview()
            hosts[i].canvasView = nil
            // The live-ink preview is positioned relative to this
            // canvas — it goes with it. A still-drawing peer's next
            // snapshot recreates it if the page remounts.
            removeLiveInk(pageId: pageId)
            if viewModel.canvasView === canvas {
                viewModel.canvasView = nil
            }
        }

        private func flushPendingUnmountSaves() {
            guard !pendingUnmountDrawings.isEmpty else { return }
            let snapshots = pendingUnmountDrawings
            pendingUnmountDrawings.removeAll()
            for (pageId, snapshot) in snapshots {
                if let i = hosts.firstIndex(where: { $0.pageId == pageId }),
                   let canvas = hosts[i].canvasView {
                    if hosts[i].isDirty, let page = page(for: pageId) {
                        let live = canvas.inkToSave
                        StrokeCache.shared.cache(live, forPage: pageId)
                        viewModel.savePageAsync(page, drawing: live)
                        hosts[i].isDirty = false
                    }
                    continue
                }
                guard let page = page(for: pageId) else { continue }
                StrokeCache.shared.cache(snapshot, forPage: pageId)
                viewModel.savePageAsync(page, drawing: snapshot)
            }
        }

        private func cachedInteractiveRects(
            for pageId: UUID,
            pageSize: CGSize
        ) -> PageInteractiveRects {
            if let cached = interactiveRectCache[pageId] { return cached }
            let ctx = StorageService.shared.container.mainContext
            let descriptor = FetchDescriptor<PageElement>(
                predicate: #Predicate<PageElement> {
                    $0.pageId == pageId && $0.deletedAt == nil
                }
            )
            let elements = (try? ctx.fetch(descriptor)) ?? []
            var rects = PageInteractiveRects()
            for e in elements {
                let w = max(e.normalizedWidth  * pageSize.width,  44)
                let h = max(e.normalizedHeight * pageSize.height, 44)
                let rect = CGRect(
                    x: e.normalizedX * pageSize.width,
                    y: e.normalizedY * pageSize.height,
                    width: w, height: h
                )
                switch e.kind {
                case .audio: rects.audio.append(rect)
                case .image: rects.image.append(rect)
                default: break
                }
            }
            interactiveRectCache[pageId] = rects
            return rects
        }

        // MARK: Active page tracking

        func updateActivePageFromScroll(force: Bool = false) {
            guard let scrollView else { return }
            guard !suppressActivePageUpdates else { return }

            let viewportCentreY = scrollView.contentOffset.y + scrollView.bounds.height / 2
            let scale           = scrollView.zoomScale

            var bestIdx: Int = 0
            var bestDist: CGFloat = .greatestFiniteMagnitude
            for (i, h) in hosts.enumerated() {
                let centreY = (h.frame.midY) * scale
                let dist = abs(centreY - viewportCentreY)
                if dist < bestDist {
                    bestDist = dist
                    bestIdx  = i
                }
            }
            guard bestIdx < hosts.count else { return }
            let activeId = hosts[bestIdx].pageId
            guard force || activeId != lastActivePageId else { return }

            lastActivePageId = activeId
            if let canvas = hosts[bestIdx].canvasView {
                viewModel.canvasView = canvas
            }

            // NOTE (2026-07-15, device-log confirmed): the old "drop
            // the overlay for the page we're leaving mid-scroll" rule
            // that lived here is GONE. It predates band-based overlay
            // membership — once `updateCanvasMembership` started
            // mounting overlays for every in-band page (the element
            // pop-in fix), this unmount was immediately undone by the
            // next membership pass, so every active-page crossing paid
            // a full overlay-tree teardown + rebuild (SwiftData fetch,
            // UITextView, AVAudioPlayer prepare — all on main) for a
            // page still on screen. A 13-page scroll sweep produced 61
            // overlay mounts. Band + keep-band hysteresis owns the
            // overlay lifecycle now.

            // While the user is actively scrolling, skip @Published
            // `currentPageIndex` writes — they re-render every mounted
            // `PageOverlaysContainer` (@ObservedObject viewModel) on
            // every tick and have produced scroll-time ANRs.
            guard !isActivelyScrolling || force else { return }

            if viewModel.currentPageIndex != bestIdx {
                viewModel.currentPageIndex = bestIdx
            }
            installOverlayLayerIntoActivePage(animated: !force)
        }

        // MARK: Overlay layer (Phase 1)

        /// Snap the floating overlay layer to the active page's frame so
        /// existing text-block / media / audio overlays render at that
        /// page's coordinates. They read `viewModel.currentPage` and
        /// re-bind on currentPageIndex change, which we update first.
        ///
        /// Phase 2 will replace this with per-page overlays mounted
        /// directly inside each PageHostState.
        func installOverlayLayerIntoActivePage(animated: Bool) {
            guard let overlayLayer else { return }
            guard let host = hosts.first(where: { $0.pageId == lastActivePageId }) else {
                overlayLayer.frame = .zero
                return
            }
            if animated && !UIAccessibility.isReduceMotionEnabled {
                UIView.animate(withDuration: 0.18) { overlayLayer.frame = host.frame }
            } else {
                overlayLayer.frame = host.frame
            }
        }

        // MARK: Tool / drawing-policy propagation

        func applyToolToAll(_ tool: CeciliasNotesTool, force: Bool = false) {
            if !force, appliedTool == tool { return }
            appliedTool = tool
            for h in hosts {
                if let canvas = h.canvasView { applyTool(tool, to: canvas) }
            }
            refreshOverlayInputs()
        }

        func applyDrawingPolicyToAll(fingerDraws: Bool) {
            if lastFingerDrawingEnabled == fingerDraws { return }
            lastFingerDrawingEnabled = fingerDraws
            let desired: PKCanvasViewDrawingPolicy = fingerDraws ? .anyInput : .pencilOnly
            for h in hosts {
                guard let canvas = h.canvasView else { continue }
                if canvas.drawingPolicy != desired { canvas.drawingPolicy = desired }
            }
        }

        /// Toggle `isUserInteractionEnabled` on every mounted canvas
        /// based on whether the selected tool is a drawing tool.
        /// PencilKit's `drawingPolicy` only controls *drawing* input —
        /// its own gesture recognisers still consume finger taps even
        /// in pencilOnly mode, which prevents the SwiftUI overlays
        /// (text / image / sticky-note) from receiving taps. Disabling
        /// user interaction on the canvas is the only reliable way to
        /// let taps fall through.
        ///
        /// The trade-off: Pencil drawing is also blocked while a
        /// non-drawing tool is active. Acceptable — the user
        /// explicitly switched away from a drawing tool. Switching
        /// back to any drawing tool restores `true`.
        func applyOverlayHitTestingToAll(canvasInteractive desired: Bool) {
            if lastCanvasInteractive == desired { return }
            lastCanvasInteractive = desired
            for h in hosts {
                guard let canvas = h.canvasView else { continue }
                if canvas.isUserInteractionEnabled != desired {
                    canvas.isUserInteractionEnabled = desired
                }
            }
        }

        // OPEN_ISSUES #1: `promoteActiveOverlayToFront` is gone. It
        // existed to shuffle the per-tool z-order of nine separate
        // overlay hosts so the right one's tap-catcher reached the
        // front of the renderer's subview stack. With every overlay
        // now inside one `PageOverlaysContainer`, hit routing happens
        // inside a single SwiftUI tree — SwiftUI delivers each tap to
        // the element actually at the point — so a fixed back-to-front
        // ZStack order in the container replaces all of that.
        //
        // The lasso host no longer needs UIKit-layer interaction
        // gating either: `LassoOverlayView` self-gates with
        // `.allowsHitTesting`, which is honoured now that it sits in
        // the same SwiftUI tree as the overlays it must not absorb.

        private func applyTool(_ tool: CeciliasNotesTool, to canvasView: PKCanvasView) {
            switch tool {
            case .ruler:
                canvasView.isRulerActive = true
                // Ruler is not a PKTool — it overlays a ruler edge
                // on the canvas while the *active* ink tool draws
                // along it. Without an inking tool set, the canvas
                // keeps whatever PKTool it had before (often a stale
                // pen colour the user can't reach with the picker
                // since ruler is selected). Apply the last drawing
                // tool so the colour swatches stay live: the user
                // edits the pen settings via the secondary picker
                // and the ruler-guided stroke inherits them.
                let companion = viewModel.lastDrawingToolBeforeRuler ?? viewModel.selectedTool
                if companion.isDrawingTool {
                    canvasView.tool = companion.makePKTool()
                }
            default:
                canvasView.isRulerActive = false
                canvasView.tool = tool.makePKTool()
            }
        }

        // MARK: Helpers

        private func page(for id: UUID) -> Page? {
            viewModel.pages.first { $0.id == id }
        }

        func scrollToPage(_ index: Int, animated: Bool) {
            guard let scrollView else { return }
            guard index >= 0 && index < hosts.count else { return }
            let host = hosts[index]
            // Centre the page vertically in the viewport.
            let scale = scrollView.zoomScale
            let centreY = host.frame.midY * scale
            let targetY = centreY - scrollView.bounds.height / 2

            // If we're already at (or essentially at) the target, no
            // animation will fire — `scrollViewDidEndScrollingAnimation`
            // never runs, so we'd leave `suppressActivePageUpdates` stuck
            // and the active-page detector wedged. Update synchronously
            // and bail.
            let alreadyThere = abs(scrollView.contentOffset.y - targetY) < 1
            if alreadyThere {
                lastActivePageId = host.pageId
                viewModel.currentPageIndex = index
                if let canvas = host.canvasView { viewModel.canvasView = canvas }
                installOverlayLayerIntoActivePage(animated: false)
                return
            }

            suppressActivePageUpdates = animated
            scrollView.setContentOffset(
                CGPoint(x: scrollView.contentOffset.x, y: targetY),
                animated: animated
            )
            if !animated {
                lastActivePageId = host.pageId
                viewModel.currentPageIndex = index
                if let canvas = host.canvasView { viewModel.canvasView = canvas }
                installOverlayLayerIntoActivePage(animated: false)
            }
        }

        // MARK: Save flush

        func installFlushHandler() {
            viewModel.canvasFlushAllHandler = { [weak self] in
                self?.flushAllDirty()
            }
            viewModel.showInkHandler = { [weak self] pageId, drawing in
                self?.showInk(drawing, forPage: pageId)
            }
            viewModel.hideStrokesHandler = { [weak self] pageId, indices in
                self?.hideStrokes(indices, onPage: pageId)
            }
            viewModel.canvasForPageHandler = { [weak self] pageId in
                self?.hosts.first(where: { $0.pageId == pageId })?.canvasView
            }
            viewModel.canvasHasDirtyPagesHandler = { [weak self] in
                self?.hosts.contains(where: { $0.isDirty }) ?? false
            }
        }

        private func cancelPendingSaves(forPageIds pageIds: [UUID]) {
            viewModel.dropInkSaves(forPageIds: pageIds)
            for pid in pageIds {
                guard let i = hosts.firstIndex(where: { $0.pageId == pid }) else { continue }
                hosts[i].saveTask?.cancel()
                hosts[i].saveTask = nil
            }
        }

        func flushAllDirty() {
            viewModel.finishSavingInk()
            for i in hosts.indices {
                guard hosts[i].isDirty,
                      let canvas = hosts[i].canvasView,
                      let page   = page(for: hosts[i].pageId) else { continue }
                viewModel.savePage(page, drawing: canvas.inkToSave)
                hosts[i].isDirty = false
                hosts[i].saveTask?.cancel()
                hosts[i].saveTask = nil
            }
        }

        /// Reload the mounted PKCanvasViews for pages whose
        /// `StrokeContent` was rewritten outside PencilKit (lasso
        /// move / scale / rotate / delete). Without this the live
        /// canvas keeps rendering the pre-edit drawing, and its next
        /// debounced save would clobber the lasso edit in the model.
        /// Cache first (the lasso ops write through it), storage
        /// fallback, empty drawing when the stroke element is gone
        /// (whole-element delete).
        func reloadCanvases(forPageIds pageIds: [UUID]) {
            for pid in pageIds {
                guard let i = hosts.firstIndex(where: { $0.pageId == pid }),
                      let canvas = hosts[i].canvasView else { continue }
                // Never clobber in-flight ink — lasso only runs in
                // cursor mode, not during an active stroke.
                if hosts[i].isDirty { continue }
                hosts[i].saveTask?.cancel()
                hosts[i].saveTask = nil
                hosts[i].isDirty = false
                if let cached = StrokeCache.shared.drawing(forPage: pid) {
                    dlog("[Canvas] drawing APPLIED (reload cache) page=\(pid.uuidString.prefix(8)) strokes=\(cached.strokes.count)")
                    applyInk(cached, to: canvas)
                    clearLiveInkIfSuperseded(pageId: pid, durableStrokeCount: cached.strokes.count)
                } else if let page = page(for: pid),
                          let data = StorageService.shared.strokeData(for: page),
                          let drawing = try? PKDrawing(data: data) {
                    dlog("[Canvas] drawing APPLIED (reload fetch) page=\(pid.uuidString.prefix(8)) strokes=\(drawing.strokes.count)")
                    applyInk(drawing, to: canvas)
                    StrokeCache.shared.cache(drawing, forPage: pid)
                    clearLiveInkIfSuperseded(pageId: pid, durableStrokeCount: drawing.strokes.count)
                } else {
                    dlog("[Canvas] drawing APPLIED (reload EMPTY) page=\(pid.uuidString.prefix(8))")
                    applyInk(PKDrawing(), to: canvas)
                }
            }
        }

        // MARK: - Live ink (ephemeral peer preview, protocol v2.4)

        /// Stream this page's drawing to live peers — called from
        /// `canvasViewDrawingDidChange` (fires once per committed
        /// stroke). Leading-edge throttled; a burst's final stroke
        /// ships via the trailing task, which re-reads the canvas at
        /// fire time so it never sends stale ink.
        private func broadcastLiveInkIfPeered(pageId: UUID, canvas: PKCanvasView) {
            guard !MultipeerLiveInk.livePeers().isEmpty else { return }
            let notebookId = viewModel.notebook.id
            if MultipeerLiveInk.shouldSendNow(pageId: pageId) {
                liveInkTrailingTasks[pageId]?.cancel()
                liveInkTrailingTasks[pageId] = nil
                let drawing = canvas.drawing
                Task.detached(priority: .utility) {
                    // Encode off-main — it's the expensive step and
                    // this path runs while the user is drawing.
                    let data = drawing.dataRepresentation()
                    await MainActor.run {
                        MultipeerLiveInk.broadcast(
                            notebookId: notebookId, pageId: pageId, drawingData: data
                        )
                    }
                }
            } else if liveInkTrailingTasks[pageId] == nil {
                liveInkTrailingTasks[pageId] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(MultipeerLiveInk.minSendInterval + 0.05))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self else { return }
                        self.liveInkTrailingTasks[pageId] = nil
                        guard let i = self.hosts.firstIndex(where: { $0.pageId == pageId }),
                              let canvas = self.hosts[i].canvasView else { return }
                        self.broadcastLiveInkIfPeered(pageId: pageId, canvas: canvas)
                    }
                }
            }
        }

        /// Receive path: decode off-main, render into a transient
        /// image view sitting directly above the page's durable
        /// canvas. Dropped when the page isn't mounted — the viewer
        /// isn't looking at it, and CloudKit delivers regardless.
        func handleIncomingLiveInk(
            notebookId: UUID,
            pageId: UUID,
            seq: UInt64,
            drawingData: Data
        ) {
            guard notebookId == viewModel.notebook.id else { return }
            guard seq > (liveInkLastSeq[pageId] ?? 0) else { return }
            liveInkLastSeq[pageId] = seq
            guard let i = hosts.firstIndex(where: { $0.pageId == pageId }),
                  hosts[i].canvasView != nil else { return }
            let pageBounds = CGRect(origin: .zero, size: hosts[i].frame.size)
            Task.detached(priority: .userInitiated) {
                guard let drawing = try? PKDrawing(data: drawingData) else { return }
                let strokeCount = drawing.strokes.count
                // Rasterise at 2× — the preview is glanceable ink,
                // not archival; the durable canvas replaces it.
                // Pin LIGHT traits for the render: this detached task
                // has unspecified current traits, and under system
                // dark mode PencilKit resolved black ink to WHITE —
                // the ghost overlay painted washed-out strokes over
                // identical black durable ink ("colors fading"). The
                // durable canvas pins .light for the same reason.
                var rendered: UIImage?
                UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                    rendered = drawing.image(from: pageBounds, scale: 2.0)
                }
                guard let image = rendered else { return }
                await MainActor.run { [weak self] in
                    self?.applyLiveInk(
                        image: image, strokeCount: strokeCount, pageId: pageId
                    )
                }
            }
        }

        private func applyLiveInk(image: UIImage, strokeCount: Int, pageId: UUID) {
            guard let contentView,
                  let i = hosts.firstIndex(where: { $0.pageId == pageId }),
                  let durable = hosts[i].canvasView else {
                removeLiveInk(pageId: pageId)
                return
            }
            let view: UIImageView
            if let existing = liveInkViews[pageId] {
                view = existing
            } else {
                view = UIImageView()
                view.isUserInteractionEnabled = false
                view.contentMode = .scaleToFill
                liveInkViews[pageId] = view
            }
            // Re-sync frame + z-order every apply (2–4/s while the
            // peer draws) — cheaper and simpler than hooking every
            // layout pass, and self-correcting after zoom.
            view.frame = durable.frame
            contentView.insertSubview(view, aboveSubview: durable)
            view.image = image
            liveInkStrokeCount[pageId] = strokeCount
            armLiveInkTTL(pageId: pageId)
        }

        /// The durable drawing caught up — the overlay has nothing
        /// the store doesn't. Called from every "drawing APPLIED"
        /// site (mount decode + reloads).
        func clearLiveInkIfSuperseded(pageId: UUID, durableStrokeCount: Int) {
            guard let liveCount = liveInkStrokeCount[pageId] else { return }
            if durableStrokeCount >= liveCount {
                removeLiveInk(pageId: pageId)
            }
        }

        private func armLiveInkTTL(pageId: UUID) {
            liveInkTTLTasks[pageId]?.cancel()
            liveInkTTLTasks[pageId] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.liveInkTTL))
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.removeLiveInk(pageId: pageId) }
            }
        }

        private func removeLiveInk(pageId: UUID) {
            liveInkViews[pageId]?.removeFromSuperview()
            liveInkViews[pageId] = nil
            liveInkStrokeCount[pageId] = nil
            liveInkTTLTasks[pageId]?.cancel()
            liveInkTTLTasks[pageId] = nil
        }

        func removeAllLiveInk() {
            for pageId in Array(liveInkViews.keys) { removeLiveInk(pageId: pageId) }
            liveInkLastSeq.removeAll()
            for task in liveInkTrailingTasks.values { task.cancel() }
            liveInkTrailingTasks.removeAll()
        }

        // MARK: - UIScrollViewDelegate

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { contentView }

        /// True when `point` (in page-pt canvas coordinates) lands on an
        /// **action** widget — currently audio strips and images — on
        /// the given page. Backs the canvas tap-through so a finger tap
        /// on the audio play button or an image's selection handle
        /// reaches the overlay even while the pen tool keeps the canvas
        /// interactive.
        ///
        /// Text and sticky notes are *not* in this set: a tap on them
        /// opens the keyboard for editing, which would steal focus
        /// mid-drawing every time the user tapped over an existing
        /// text block. Editing text deliberately requires the cursor
        /// tool. Strokes/highlights/PDF pages are drawn content, not
        /// tappable widgets, so they're skipped too.
        ///
        /// Runs only on finger touch-down (Pencil short-circuits in
        /// the caller), so the one-shot SwiftData fetch is off the
        /// drawing hot path.
        func pointHitsAudioElement(
            _ point: CGPoint,
            pageId: UUID,
            pageSize: CGSize
        ) -> Bool {
            cachedInteractiveRects(for: pageId, pageSize: pageSize).audio
                .contains { $0.contains(point) }
        }

        func pointHitsImageElement(
            _ point: CGPoint,
            pageId: UUID,
            pageSize: CGSize
        ) -> Bool {
            cachedInteractiveRects(for: pageId, pageSize: pageSize).image
                .contains { $0.contains(point) }
        }

        private func elementRects(
            on pageId: UUID,
            pageSize: CGSize,
            kinds: Set<ElementKind>
        ) -> [CGRect] {
            let cached = cachedInteractiveRects(for: pageId, pageSize: pageSize)
            if kinds.contains(.audio), kinds.contains(.image) {
                return cached.audio + cached.image
            }
            if kinds.contains(.audio) { return cached.audio }
            if kinds.contains(.image) { return cached.image }
            return []
        }

        /// Legacy wrapper — yields finger taps on audio (always) and
        /// images (non-drawing tools only).
        func pointHitsInteractiveElement(
            _ point: CGPoint,
            pageId: UUID,
            pageSize: CGSize
        ) -> Bool {
            pointHitsAudioElement(point, pageId: pageId, pageSize: pageSize)
                || pointHitsImageElement(point, pageId: pageId, pageSize: pageSize)
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            if !suppressZoomUpdate {
                let z = scrollView.zoomScale
                if abs(viewModel.zoomScale - z) > 0.001 {
                    viewModel.zoomScale = z
                }
            }
            // Re-centre the document as it shrinks/grows under the
            // pinch. `applyContentInset` pads the scroll view so a
            // page narrower than the viewport sits centred rather
            // than pinned to the left edge.
            applyContentInset()
            // Membership mounts/unmounts overlay + canvas hosts. Running
            // the FULL pass on every 120Hz pinch tick flipped mounted
            // text/overlay hosts mounted→unmounted→mounted mid-gesture —
            // the "text flickers while zooming in/out" report.
            // `scrollViewWillBeginZooming` sets the same active flag a
            // scroll fling uses, so throttle to ~10Hz and defer unmounts
            // to zoom-rest; the didEnd callback runs the full settle.
            if isActivelyScrolling {
                let now = CACurrentMediaTime()
                if now - lastMembershipUpdate > 0.1 {
                    lastMembershipUpdate = now
                    updateCanvasMembership()
                }
            } else {
                updateCanvasMembership()
            }
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            setActivelyScrolling(true)
        }

        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            // Reuse the scroll-active flag so membership throttles and
            // defers unmounts during the pinch — see `scrollViewDidZoom`.
            setActivelyScrolling(true)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                setActivelyScrolling(false)
                snapToEdgesIfClose(scrollView)
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            setActivelyScrolling(false)
            snapToEdgesIfClose(scrollView)
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            // Pinch is over — clear the active flag so the full
            // membership settle runs (flush deferred mounts, re-mount
            // the landed page's overlays). Mirrors scroll-rest.
            setActivelyScrolling(false)
            // Only ONE zoom rest-point is magnetic: the device-specific
            // "fit the whole page (with the tool-palette margin)" zoom
            // — state 1 in the product spec, where the page sits
            // centred with breathing room on either side. Every other
            // zoom is left exactly where the user released it (only
            // re-centred via `applyContentInset`); we do NOT snap to
            // native 1.0× as a separate rest point, because when 1.0
            // isn't the fit zoom (e.g. iPhone, where fit ≈ 0.66)
            // yanking the user to it fights an intentional zoom. On
            // iPad the fit zoom already IS 1.0, so the "native size"
            // rest point still exists there — it just isn't a second,
            // independent magnet. Tolerance is 10% so the snap is
            // discoverable without grabbing a deliberate zoom.
            // (State 2 — flush-to-edge when zoomed in — is a PAN snap,
            // handled by `snapToEdgesIfClose` below.)
            let snapTolerance: CGFloat = 0.10
            let fitTarget = currentFitZoom(scrollView)
            var snapTo: CGFloat? = nil
            if let fit = fitTarget,
               abs(scale - fit) > 0.001,
               abs(scale - fit) < snapTolerance {
                snapTo = fit
            }
            if let target = snapTo {
                suppressZoomUpdate = true
                UIView.animate(withDuration: 0.18, delay: 0,
                               options: [.curveEaseOut, .beginFromCurrentState]) {
                    scrollView.zoomScale = target
                } completion: { _ in
                    self.suppressZoomUpdate = false
                    self.viewModel.zoomScale = target
                    self.applyContentInset()
                    self.snapToEdgesIfClose(scrollView)
                }
                HapticManager.shared.toolSwitched()
                return
            }
            applyContentInset()
            snapToEdgesIfClose(scrollView)
        }

        /// The zoom that fits the page width to the viewport,
        /// minus a small breathing margin. Mirrors the formula in
        /// `applyPhoneFitToWidthIfNeeded`. Returns `nil` when the
        /// scrollView hasn't been laid out yet.
        private func currentFitZoom(_ scrollView: UIScrollView) -> CGFloat? {
            guard scrollView.bounds.width > 0,
                  baseContentSize.width > 0 else { return nil }
            let target = (scrollView.bounds.width - 24) / baseContentSize.width
            return max(scrollView.minimumZoomScale, min(1.0, target))
        }

        /// Magnetically snap the document flush to a viewport edge
        /// when the user releases a pan/zoom with that edge within a
        /// small threshold — the page feels like it "clicks" into
        /// place instead of floating a few points off.
        private func snapToEdgesIfClose(_ scrollView: UIScrollView) {
            let threshold: CGFloat = 44
            let inset   = scrollView.contentInset
            let offset  = scrollView.contentOffset
            let scale   = scrollView.zoomScale

            // Scrollable bounds for each axis (the resting offsets at
            // which an edge sits flush against the viewport).
            let minX = -inset.left
            let maxX = baseContentSize.width * scale + inset.right - scrollView.bounds.width
            let minY = -inset.top
            let maxY = baseContentSize.height * scale + inset.bottom - scrollView.bounds.height

            var target = offset
            if maxX > minX {
                if abs(offset.x - minX) < threshold { target.x = minX }
                else if abs(offset.x - maxX) < threshold { target.x = maxX }
            } else {
                // Content fits horizontally (page narrower than viewport
                // after insets). There is exactly ONE valid resting X —
                // the centred position (`minX == -inset.left`) — so snap
                // to it unconditionally. A zoom-out can leave the page
                // drifted well past the 44pt edge threshold yet still
                // fitting; gating on the threshold there left it visibly
                // off-centre ("skewed to the left"). Recentring whenever
                // the page fits keeps it magnetically centred.
                target.x = minX
            }
            if maxY > minY {
                if abs(offset.y - minY) < threshold { target.y = minY }
                else if abs(offset.y - maxY) < threshold { target.y = maxY }
            }
            if target != offset {
                scrollView.setContentOffset(target, animated: true)
            }
        }

        /// Last time the viewport notification was posted — the
        /// minimap (its only consumer) throttles to ~15fps anyway,
        /// so posting on every 120Hz scroll tick just burned main-
        /// thread time on dictionary allocs + delivery.
        private var lastViewportPost: CFTimeInterval = 0

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            let now = CACurrentMediaTime()
            if now - lastViewportPost > (1.0 / 30.0) {
                lastViewportPost = now
                NotificationCenter.default.post(
                    name: .ceciliasNotesCanvasViewportDidChange,
                    object: nil,
                    userInfo: [
                        "offset": scrollView.contentOffset,
                        "zoom":   scrollView.zoomScale,
                    ]
                )
            }
            // Membership scans every host frame — throttle to ~10 Hz
            // while actively scrolling so scroll ticks don't wedge the
            // main thread on band math + pending-mount bookkeeping.
            if isActivelyScrolling {
                if now - lastMembershipUpdate > 0.1 {
                    lastMembershipUpdate = now
                    updateCanvasMembership()
                }
            } else {
                updateCanvasMembership()
            }
            updateActivePageFromScroll()
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            suppressActivePageUpdates = false
            updateActivePageFromScroll(force: true)
            updateCanvasMembership()
        }

        // MARK: - PKCanvasViewDelegate

        /// Non-zero while a `canvas.drawing = …` assignment is OURS —
        /// mount/reload applies of store-derived ink. PencilKit fires
        /// `canvasViewDrawingDidChange` for programmatic sets exactly
        /// as for user strokes; unguarded, every CloudKit stroke
        /// landing on a passively-open same-household device
        /// re-entered the pipeline as if the user had drawn it: full
        /// re-encode + re-save of identical ink, OCR + AI-summary
        /// re-scheduling, a notebook-changed hint back at the sender,
        /// and a live-ink REBROADCAST. The echo painted a ghost copy
        /// of the sender's own page back over its canvas ("faded
        /// ink"), and the per-stroke churn on both ends was drawing
        /// jank. User-initiated programmatic mutations (undo-all,
        /// clear page, lasso deletes, highlighter conversion in
        /// EditorViewModel) stay UNGUARDED on purpose — that ink
        /// genuinely changed and must save + stream.
        private var programmaticDrawingApplyDepth = 0

        /// Every store-derived `canvas.drawing =` assignment goes through here.
        /// The delegate callback fires synchronously inside the
        /// setter, so the depth guard brackets it cleanly.
        private func applyInk(_ drawing: PKDrawing, to canvas: PKCanvasView) {
            programmaticDrawingApplyDepth += 1
            // PencilKit does not redraw a stroke when only its position
            // changed (lasso moves and their undo), so clear it first.
            if EditHistory.movesStrokes(from: canvas.drawing, to: drawing) {
                canvas.drawing = PKDrawing()
            }
            canvas.drawing = drawing
            programmaticDrawingApplyDepth -= 1
            if let canvas = canvas as? CeciliasNotesPKCanvasView {
                canvas.knownInk = drawing
                canvas.showsPartialInk = false
                if !isStrokeInProgress { canvas.hasUserInput = false }
            }
        }

        /// Add the user's latest ink change to the undo list.
        private func recordInkChange(on canvasView: PKCanvasView, pageId: UUID) {
            guard let canvas = canvasView as? CeciliasNotesPKCanvasView else { return }
            let before = canvas.knownInk
            let after = canvas.drawing
            guard before != after else { return }
            canvas.knownInk = after
            EditHistory.recordInk(
                pageId: pageId, before: before, after: after, in: viewModel.history,
                currentInk: { [weak viewModel] in viewModel?.currentInk(forPage: $0) ?? PKDrawing() },
                restore: { [weak viewModel] in viewModel?.restoreInk($1, forPage: $0) }
            )
            // The lasso remembers strokes by position in the drawing.
            if LassoSelectionState.shared.partialStrokeSelections.isEmpty == false {
                LassoSelectionState.shared.clear()
            }
        }

        private func showInk(_ drawing: PKDrawing, forPage pageId: UUID) {
            cancelPendingSaves(forPageIds: [pageId])
            guard let i = hosts.firstIndex(where: { $0.pageId == pageId }),
                  let canvas = hosts[i].canvasView else { return }
            hosts[i].strokeDecodeTask?.cancel()
            hosts[i].isDirty = false
            applyInk(drawing, to: canvas)
        }

        private func hideStrokes(_ indices: Set<Int>?, onPage pageId: UUID) {
            guard let canvas = hosts.first(where: { $0.pageId == pageId })?
                .canvasView as? CeciliasNotesPKCanvasView else { return }
            guard let indices else {
                if canvas.showsPartialInk { applyInk(canvas.knownInk, to: canvas) }
                return
            }
            let all = canvas.knownInk
            let rest = all.strokes.enumerated().filter { !indices.contains($0.offset) }.map(\.element)
            applyInk(PKDrawing(strokes: rest), to: canvas)
            canvas.knownInk = all
            canvas.showsPartialInk = true
        }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            // Store-derived applies carry nothing new to save, index,
            // hint, or stream — only USER ink proceeds past here.
            guard programmaticDrawingApplyDepth == 0 else { return }
            guard let i = hosts.firstIndex(where: { $0.canvasView === canvasView }) else { return }
            if let canvas = canvasView as? CeciliasNotesPKCanvasView,
               !canvas.hasUserInput || canvas.showsPartialInk { return }
            let pageId = hosts[i].pageId
            // Live-ink stream to paired same-household peers — a
            // cheap no-op when none are connected. Runs BEFORE the
            // dirty bookkeeping so a peer sees the stroke on the
            // same beat the save debounce starts.
            broadcastLiveInkIfPeered(pageId: pageId, canvas: canvasView)
            // One undo step per eraser pass, however many strokes it hits.
            if !(isStrokeInProgress && canvasView.tool is PKEraserTool) {
                recordInkChange(on: canvasView, pageId: pageId)
            }
            hosts[i].isDirty = true
            hosts[i].saveTask?.cancel()
            hosts[i].saveTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.2))
                guard !Task.isCancelled, let self else { return }
                await MainActor.run {
                    guard let idx = self.hosts.firstIndex(where: { $0.pageId == pageId }),
                          let canvas = self.hosts[idx].canvasView,
                          let page   = self.page(for: pageId)
                    else { return }
                    // Async: this fires every ~1.2 s while the user
                    // draws — encoding the full drawing on main here
                    // was the "ANR from just ink strokes" report.
                    self.viewModel.savePageAsync(page, drawing: canvas.inkToSave)
                    self.hosts[idx].isDirty = false
                }
            }
        }

        func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
            isStrokeInProgress = true
            (canvasView as? CeciliasNotesPKCanvasView)?.hasUserInput = true
            // Notify the redesigned header's state machine so it can
            // slide out of the way as soon as drawing begins (or, if
            // it was manually revealed, arm the 2-second grace re-hide).
            viewModel.notifyHeaderStrokeBegan()
        }

        func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
            isStrokeInProgress = false
            let hostPageId = hosts.first(where: { $0.canvasView === canvasView })?.pageId
            if hostPageId == lastActivePageId {
                viewModel.canvasView = canvasView
            }
            if canvasView.tool is PKEraserTool, let hostPageId {
                recordInkChange(on: canvasView, pageId: hostPageId)
            }
            viewModel.handleStrokeEnded(on: canvasView, pageId: hostPageId)
            considerAutoAddAfterStroke(on: canvasView)
        }

        /// If the just-finished stroke lands in the lower third of the
        /// *last* page's canvas and auto-add is on, silently append a
        /// blank page after it so one is ready below as the user keeps
        /// writing. The append does NOT scroll — the continuous canvas
        /// reveals the new page when the user reaches it. Throttled to
        /// one fire per second so a flurry of small strokes near the
        /// bottom doesn't spawn multiple pages.
        private func considerAutoAddAfterStroke(on canvasView: PKCanvasView) {
            guard viewModel.autoAddEnabled else { return }
            guard let host = hosts.first(where: { $0.canvasView === canvasView }) else { return }
            guard let lastPageId = viewModel.pages.last?.id, host.pageId == lastPageId else { return }
            guard let stroke = canvasView.drawing.strokes.last else { return }
            let canvasHeight = canvasView.bounds.height
            guard canvasHeight > 0 else { return }
            // Lower third (was bottom 15%) so the user doesn't have to
            // crowd the very bottom edge to grow the canvas. The append
            // is silent, so triggering a little early is harmless — the
            // page just sits ready below.
            let threshold = canvasHeight * 0.66
            guard stroke.renderBounds.maxY >= threshold else { return }
            let now = Date()
            guard now.timeIntervalSince(lastAutoAddDate) > 1.0 else { return }
            lastAutoAddDate = now
            // Defer the mutation to the next runloop tick — mutating
            // `@Published` state from a PencilKit delegate callback is the
            // exact pattern that triggers AttributeGraph cycle warnings.
            let pageId = host.pageId
            Task { @MainActor [weak viewModel] in
                _ = viewModel?.addPage(afterPageId: pageId)  // Task<Void>: Page isn't Sendable
            }
        }

        // MARK: - UIPencilInteractionDelegate

        // Pencil 2 (iPad Pro / iPad Air with original Apple Pencil 2):
        // the system calls this legacy method on double-tap.
        func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
            viewModel.handlePencilDoubleTap()
        }

        // Apple Pencil Pro (iPad Pro M4, iPad Air M2/M3): the system
        // calls this iOS 17.5+ method instead. Without this method, a
        // Pencil Pro double-tap silently doesn't fire — the legacy
        // `pencilInteractionDidTap(_:)` is only consulted for older
        // Pencil hardware. Both delegate methods must be implemented
        // so the editor works across the full Pencil matrix. See Bug 5.
        @available(iOS 17.5, *)
        func pencilInteraction(
            _ interaction: UIPencilInteraction,
            didReceiveTap tap: UIPencilInteraction.Tap
        ) {
            // `UIPencilInteraction.Tap` is a discrete event (no
            // `phase` member). One delegate call = one user-perceived
            // double-tap — fire the action once and exit.
            viewModel.handlePencilDoubleTap()
        }

        // MARK: - Gestures

        /// Walks the responder chain looking for a UITextView. Used
        /// by the double-tap delegate to leave text-editing touches
        /// alone (single-tap word-select).
        private static func isInsideTextView(_ view: UIView?) -> Bool {
            var node = view
            while let v = node {
                if v is UITextView { return true }
                node = v.superview
            }
            return false
        }

        // MARK: UIGestureRecognizerDelegate (zoom + dismiss)

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldReceive touch: UITouch
        ) -> Bool {
            // Refuse double-tap zoom and the dismiss-tap on text views —
            // double-tap is word-select, dismiss is handled separately
            // when the tap lands elsewhere.
            if Self.isInsideTextView(touch.view) {
                if gestureRecognizer is UITapGestureRecognizer {
                    return false
                }
            }
            return true
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView else { return }
            // Toggle between fit-to-width and 1.0 — same convention as
            // CanvasContainerView.
            let target: CGFloat
            if abs(scrollView.zoomScale - 1.0) > 0.05 {
                target = 1.0
            } else if let widest = hosts.map({ $0.frame.width }).max(), widest > 0 {
                target = scrollView.bounds.width / widest
            } else {
                target = 1.0
            }
            scrollView.setZoomScale(min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, target)),
                                     animated: true)
        }

        @objc func handleTwoFingerDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView else { return }
            scrollView.setZoomScale(1.0, animated: true)
        }

    }
}

// MARK: - EditorViewModel additions used by ContinuousCanvasView

extension EditorViewModel {

    /// Append a fresh page at the END of the notebook. Reserved for
    /// explicit user action (page-strip "Insert Page Below" on the last
    /// page, etc.). Auto-add no longer calls this — auto-extend on the
    /// last page is the default behaviour.
    func appendPageForContinuousScroll() {
        guard let last = pages.last else { return }
        guard let _ = try? StorageService.shared.createPage(
            in: notebook,
            after: last.pageNumber,
            pageSize: notebook.pageSize,
            backgroundTemplate: notebook.defaultTemplate
        ) else { return }
        refreshPages()
        HapticManager.shared.pageAdded()
    }

}
