import Foundation

/// Drives dynamic File-menu entries (Open Recent) from live library data.
@MainActor
final class MacMenuState: ObservableObject {
    static let shared = MacMenuState()

    struct RecentItem: Identifiable {
        let id: UUID
        let title: String
    }

    @Published private(set) var recentNotebooks: [RecentItem] = []

    /// True while at least one notebook editor is on screen. The
    /// editor-only menu commands (Insert, Page, Zoom, Export, Print…)
    /// are disabled without it — they used to stay enabled and
    /// silently do nothing from the library.
    @Published private(set) var editorIsOpen = false
    private var openEditors = 0

    func editorDidAppear() {
        openEditors += 1
        if !editorIsOpen { editorIsOpen = true }
    }

    func editorDidDisappear() {
        openEditors = max(0, openEditors - 1)
        if openEditors == 0, editorIsOpen { editorIsOpen = false }
    }

    func refresh() {
        recentNotebooks = StorageService.shared
            .fetchRecentNotebooks(limit: 10)
            .map { RecentItem(id: $0.id, title: $0.title) }
    }

    func openMostRecent() {
        guard let first = recentNotebooks.first else { return }
        openNotebook(id: first.id)
    }

    func openNotebook(id: UUID) {
        NotificationCenter.default.post(
            name: .macOpenNotebook,
            object: nil,
            userInfo: [CeciliasNotesIntentKeys.notebookId: id]
        )
    }
}
