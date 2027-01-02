import SwiftData
import SwiftUI
import UIKit

/// Per-page render layer for V6 `PageElement`s of kind `.audio`.
/// Fourth PageElement-backed overlay (after text Step 3, image
/// Step 4, PDF Step 4.5); same template shape.
///
/// Step 5: replaces the legacy `AudioAnnotationCardsOverlayView`
/// (which rendered `AudioRecord` cards stacked from the top of the
/// page) and `LectureBlocksOverlayView` (which rendered
/// `lecture:<uuid>`-prefixed `TextBlock`s as expandable lecture
/// cards). Both legacy entities are gone; both legacy overlays are
/// retired in the same commit.
///
/// A recording is played, moved and deleted the same way with every
/// tool: tap, press and drag, press and hold (`ElementHold`).
struct AudioElementsOverlayView: View, Equatable {

    let inputs: EditorPageOverlayInputs
    let pageId: UUID
    let coordinateSpace: PageCoordinateSpace

    private var modelContext: ModelContext {
        StorageService.shared.container.mainContext
    }

    @State private var cachedElements: [PageElement] = []

    private var pageSize: CGSize { coordinateSpace.baseSize }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pageId == rhs.pageId
            && lhs.coordinateSpace.baseSize == rhs.coordinateSpace.baseSize
            && lhs.inputs == rhs.inputs
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(cachedElements, id: \.id) { element in
                if let content = element.audioContent {
                    AudioElementView(element: element, content: content, pageSize: pageSize)
                }
            }
        }
        .frame(width: pageSize.width, height: pageSize.height, alignment: .topLeading)
        .onAppear { reloadElements() }
        .onReceive(
            NotificationCenter.default.publisher(for: .audioElementsChanged)
        ) { _ in
            reloadElements()
        }
    }

    // MARK: - Fetch

    private func reloadElements() {
        let audioOnly = PageElementOverlayFetch.elements(
            pageId: pageId,
            kind: .audio,
            context: modelContext
        )
        #if DEBUG
        if !audioOnly.isEmpty {
            dlog("[AudioPlayback] overlay elements fetch — pageId=\(pageId) audioElements=\(audioOnly.count) ids=\(audioOnly.map { $0.id.uuidString.prefix(8) })")
        }
        #endif
        cachedElements = audioOnly
    }
}

// AudioSeekKey + .audioSeekRequested live in AudioElementCommit.swift
