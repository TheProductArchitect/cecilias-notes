import SwiftData
import XCTest
@testable import CeciliasNotes

/// USER_FLOWS coverage: library_search. Words the user typed, dictated
/// or put on a sticky note must be findable, along with titles and audio
/// transcripts. Uses StorageService.shared (the test host's local-only
/// store) because SearchIndexService indexes through it; each test
/// deletes what it creates.
@MainActor
final class SearchFlowTests: XCTestCase {

    private var storage: StorageService { .shared }
    private var search: SearchIndexService { .shared }
    private var created: [Notebook] = []

    override func setUp() async throws {
        try await super.setUp()
        await search.loadAsync()
    }

    override func tearDown() async throws {
        for nb in created {
            search.removeNotebook(id: nb.id)
            try? storage.deleteNotebook(nb)
        }
        created = []
        try await super.tearDown()
    }

    /// Unique word per test so other notebooks in the host store never match.
    private func word() -> String { "zq" + UUID().uuidString.prefix(8).lowercased() }

    private func notebook(title: String = "Search fixture") throws -> (Notebook, Page) {
        let nb = try storage.createNotebook(
            title: title, subjectId: nil, coverColorHex: "#000000",
            coverTexture: .none, pageSize: .a4, template: .blank)
        created.append(nb)
        return (nb, try XCTUnwrap(storage.fetchPages(in: nb).first))
    }

    private func add(_ kind: ElementKind, on page: Page, configure: (PageElement) -> Void) throws {
        let el = PageElement(pageId: page.id, notebookId: page.notebookId, kind: kind,
                             normalizedX: 0.1, normalizedY: 0.1, normalizedWidth: 0.5, normalizedHeight: 0.2)
        configure(el)
        storage.context.insert(el)
        try storage.context.save()
    }

    private func hits(_ query: String, in nb: Notebook) -> [SearchResult] {
        search.search(query: query).filter { $0.notebookId == nb.id }
    }

    func test_titleIsSearchable() throws {
        let w = word()
        let (nb, _) = try notebook(title: "Biology \(w)")
        search.rebuildSynchronousMetadata(for: nb)
        XCTAssertFalse(hits(w, in: nb).isEmpty)
    }

    func test_typedTextElement_isSearchable() throws {
        let w = word()
        let (nb, page) = try notebook()
        try add(.text, on: page) { $0.textContent = TextContent(text: "notes on \(w) today", source: .typed, size: .body) }
        search.rebuildSynchronousMetadata(for: nb)
        let r = hits(w, in: nb)
        XCTAssertFalse(r.isEmpty, "typed text on a page must be findable")
        XCTAssertEqual(r.first?.pageId, page.id)
    }

    func test_dictatedTextElement_isSearchable() throws {
        let w = word()
        let (nb, page) = try notebook()
        try add(.text, on: page) { $0.textContent = TextContent(text: "lecture about \(w)", source: .dictated) }
        search.rebuildSynchronousMetadata(for: nb)
        XCTAssertFalse(hits(w, in: nb).isEmpty, "dictated text must be findable")
    }

    func test_stickyNote_isSearchable() throws {
        let w = word()
        let (nb, page) = try notebook()
        try add(.stickyNote, on: page) { el in
            let c = StickyNoteContent()
            c.text = "remember \(w)"
            el.stickyNoteContent = c
        }
        search.rebuildSynchronousMetadata(for: nb)
        XCTAssertFalse(hits(w, in: nb).isEmpty, "sticky note text must be findable")
    }

    func test_audioTranscript_isSearchable() throws {
        let w = word()
        let (nb, page) = try notebook()
        let id = UUID()
        try add(.audio, on: page) {
            $0.audioContent = AudioContent(id: id, filename: "\(id.uuidString).m4a",
                                           durationSeconds: 3, transcript: "the professor said \(w)")
        }
        search.rebuildSynchronousMetadata(for: nb)
        XCTAssertFalse(hits(w, in: nb).isEmpty)
    }

    func test_deletedTextElement_isNotSearchable() throws {
        let w = word()
        let (nb, page) = try notebook()
        try add(.text, on: page) {
            $0.textContent = TextContent(text: "gone \(w)", source: .typed, size: .body)
            $0.deletedAt = Date()
        }
        search.rebuildSynchronousMetadata(for: nb)
        XCTAssertTrue(hits(w, in: nb).isEmpty, "deleted text must not be findable")
    }

    func test_search_isCaseInsensitive() throws {
        let w = word()
        let (nb, page) = try notebook()
        try add(.text, on: page) { $0.textContent = TextContent(text: "Topic \(w.uppercased())", source: .typed, size: .body) }
        search.rebuildSynchronousMetadata(for: nb)
        XCTAssertFalse(hits(w, in: nb).isEmpty)
    }

    /// "İ" (Turkish capital dotted I) is 2 UTF-8 bytes but lowercases to
    /// "i̇" (3 bytes). The snippet builder found the match in the
    /// lowercased copy and then applied that index to the original
    /// string; with enough such letters before the match the index ran
    /// past the end of the original and trapped. Must return a snippet,
    /// not crash.
    func test_search_textWithLengthChangingLowercase_doesNotCrash() throws {
        let w = word()
        let (nb, page) = try notebook()
        let text = String(repeating: "İ", count: 12) + " İstanbul notları " + w
        try add(.text, on: page) { $0.textContent = TextContent(text: text, source: .typed, size: .body) }
        search.rebuildSynchronousMetadata(for: nb)
        let r = hits(w, in: nb)
        XCTAssertFalse(r.isEmpty)
        XCTAssertTrue(r.first?.context.contains(w) == true, "snippet should show the match: \(r.first?.context ?? "nil")")
    }

    /// The results list bolds exactly the matched characters, even after
    /// letters whose lowercase has a different length.
    func test_highlight_boldsExactlyTheMatch_afterTurkishCapitals() {
        let text = "İİİİ notları Photosynthesis and photosynthesis"
        let ranges = SearchHighlight.ranges(of: "photosynthesis", in: text)
        XCTAssertEqual(ranges.map { String(text[$0]) }, ["Photosynthesis", "photosynthesis"])
    }

    func test_highlight_emptyQuery_highlightsNothing() {
        XCTAssertTrue(SearchHighlight.ranges(of: "", in: "anything").isEmpty)
    }
}
