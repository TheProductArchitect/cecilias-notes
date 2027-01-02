import PencilKit
import SwiftData
import SwiftUI

/// One page as it is exported and printed: in page points, on light paper,
/// with everything where it was placed.
struct MacDocExportPageView: View {
    let page: Page
    let elements: [PageElement]
    let ink: Data?
    /// PDF pages, drawn beforehand because that takes time.
    let pdfPages: [UUID: NSImage]

    private let theme = Theme.default
    private var size: CGSize { page.pageSize.pointSize }

    /// Lowest first; handwriting goes over pictures and under text.
    private func layer(_ kinds: [ElementKind]) -> [PageElement] {
        kinds.flatMap { kind in elements.filter { $0.kind == kind }.sorted { $0.zIndex < $1.zIndex } }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            MacTemplateBackground(template: page.backgroundTemplate, theme: theme)
            ForEach(layer([.pdfPage, .image, .highlight])) { placed($0) }
            if let ink, let drawing = try? PKDrawing(data: ink) {
                Image(nsImage: drawing.image(from: CGRect(origin: .zero, size: size), scale: 2, onDarkPaper: false))
                    .resizable()
                    .frame(width: size.width, height: size.height)
            }
            ForEach(layer([.shape, .stickyNote, .text, .audio])) { placed($0) }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .environment(\.colorScheme, .light)
    }

    private func placed(_ element: PageElement) -> some View {
        let rect = frame(of: element)
        return block(element, size: rect.size)
            .frame(width: rect.width, height: rect.height, alignment: .topLeading)
            .rotationEffect(.radians(element.rotation))
            .offset(x: rect.minX, y: rect.minY)
    }

    private func source(of mark: HighlightContent) -> PageElement? {
        elements.first { $0.pdfPageContent?.id == mark.pdfPageContentId }
    }

    private func frame(of element: PageElement) -> CGRect {
        var x = element.normalizedX, y = element.normalizedY, width = element.normalizedWidth, height = element.normalizedHeight
        // A highlight is placed on its PDF, wherever that is on the page.
        if let mark = element.highlightContent, let pdf = source(of: mark) {
            (x, y) = (pdf.normalizedX + mark.rectOriginX * pdf.normalizedWidth, pdf.normalizedY + mark.rectOriginY * pdf.normalizedHeight)
            (width, height) = (mark.rectWidth * pdf.normalizedWidth, mark.rectHeight * pdf.normalizedHeight)
        }
        if element.kind == .text {
            x = MacDocPageLayout.normalizedHorizontalMargin(pageWidth: size.width)
            width = MacDocPageLayout.normalizedContentWidth(pageWidth: size.width)
        }
        return CGRect(x: x * size.width, y: y * size.height, width: max(1, width * size.width), height: max(1, height * size.height))
    }

    @ViewBuilder
    private func block(_ element: PageElement, size: CGSize) -> some View {
        switch element.kind {
        case .text:
            if let content = element.textContent { textImage(content, width: size.width) }
        case .stickyNote:
            if let note = element.stickyNoteContent {
                Text(note.text)
                    .font(.system(size: 13))
                    .foregroundStyle(Color(white: 0.15))
                    .padding(8)
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                    .background(theme.stickyNotePalette[note.colorVariant] ?? .yellow)
            }
        case .image:
            if let content = element.imageContent, let image = MacImageCropMath.image(for: content) {
                Image(nsImage: image).resizable()
            }
        case .pdfPage:
            if let image = pdfPages[element.id] { Image(nsImage: image).resizable() }
        case .shape:
            if let content = element.shapeContent { MacDocShapePreview(content: content).environment(\.theme, theme) }
        case .highlight:
            if let mark = element.highlightContent, source(of: mark) != nil { highlight(mark) }
        case .audio:
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "waveform").foregroundStyle(theme.accent)
                Text(element.audioContent?.transcript ?? "").font(.system(size: 9)).foregroundStyle(theme.foregroundMuted)
            }
        case .stroke:
            EmptyView()
        }
    }

    /// Drawn by AppKit, which keeps every style; an `NSView` cannot be exported.
    private func textImage(_ content: TextContent, width: CGFloat) -> some View {
        let text = NoteTextCodec.decode(content.attributedTextData, ink: .black).flatMap { $0.string == content.text ? $0 : nil }
            ?? NSAttributedString(string: content.text, attributes: [.font: NSFont.systemFont(ofSize: content.size.pointSize), .foregroundColor: NSColor.black])
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let height = ceil(text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: options).height)
        let image = NSImage(size: CGSize(width: width, height: max(1, height)), flipped: true) { rect in
            text.draw(with: rect, options: options)
            return true
        }
        return Image(nsImage: image).fixedSize()
    }

    @ViewBuilder
    private func highlight(_ mark: HighlightContent) -> some View {
        let colour = theme.highlightPalette[mark.colorVariant] ?? theme.highlightPalette["yellow"] ?? .yellow
        switch mark.style {
        case .highlight: colour.opacity(0.4)
        case .underline: colour.frame(height: 1.5).frame(maxHeight: .infinity, alignment: .bottom)
        case .strikethrough: colour.frame(height: 1.5).frame(maxHeight: .infinity, alignment: .center)
        }
    }
}
