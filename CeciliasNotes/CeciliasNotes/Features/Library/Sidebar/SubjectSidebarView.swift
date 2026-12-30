import SwiftUI
import SwiftData

/// Recessive 118pt-wide sidebar. No header, no logo, no panel tint —
/// it sits beside the masthead and recedes until the user reaches for
/// it. Two sections (subjects, recent), then a bottom bar with
/// "+ new subject" and the iCloud status indicator. Pinned subjects
/// surface at the top of the SUBJECTS list with the pin glyph; there
/// is no separate PINNED section.
///
/// Section labels are 7.5pt tracked uppercase quaternary recessive.
/// Subject rows are 11pt primary recessive (#aaa-equivalent), with the
/// active subject promoted to near-black + leading 1.5pt rule. No
/// coloured dots on subjects per the redesign.
struct SubjectSidebarView: View {
    @ObservedObject var viewModel: LibraryViewModel
    @EnvironmentObject private var cloudSync: CloudSyncManager
    // The sidebar bottom bar now opts out of keyboard avoidance
    // unconditionally via `.ignoresSafeArea(.keyboard)` — see
    // `bottomBar`. The `KeyboardObserver` dependency the earlier
    // floating-only gate required is no longer needed here.

    /// Session-local edit mode. Toggled by the "Edit" button in the
    /// subjects section label row. In edit mode the drag handles
    /// become more prominent and a minus delete button appears on
    /// each row. Not persisted — leaving and re-entering the sidebar
    /// resets to the default browse state.
    @State private var isEditingSubjects: Bool = false
    @Environment(\.theme) private var theme

    /// Settings → Intelligence → "quiz generation". When OFF the
    /// quiz section disappears from the sidebar entirely. This key
    /// previously had no reader — the toggle was a no-op.
    @AppStorage("ceciliasnotes.quiz.enabled") private var quizEnabled: Bool = true

    private static let horizontalInset: CGFloat = 13

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    subjectsSection
                    sectionDivider
#if os(macOS)
                    macSmartListsSection
                    sectionDivider
#endif
                    recentContextRow
                    trashContextRow
                    if quizEnabled {
                        sectionDivider
                        QuizListView(viewModel: viewModel)
                        allQuizzesRow
                    }
                }
                .padding(.top, 24)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            // Allow the user to dismiss the floating keyboard by
            // scrolling the sidebar — matches iOS conventions and
            // prevents a stuck keyboard from blocking the bottomBar.
            .scrollDismissesKeyboard(.immediately)

            bottomBar
        }
        // Ignore keyboard avoidance for the entire sidebar layout.
        // Without this, the floating keyboard shifts the whole VStack
        // (including the bottomBar's "+ new notebook" / "+ new subject"
        // buttons) upward, even though `bottomBar` itself already
        // declares `.ignoresSafeArea(.keyboard)` — SwiftUI applies
        // keyboard inset to the closest enclosing scrollable container,
        // which is this outer VStack. See Bug 3.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background(theme.surface)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(theme.recessiveQuinary)
                .frame(width: 0.5)
                .ignoresSafeArea()
        }
    }

    // MARK: Subjects

    private var subjectsSection: some View {
        // Subjects arrive from the VM already pinned-first via
        // `fetchSubjects()` (sorted by `isPinned` descending). Splitting
        // here lets us slip a hairline between the two groups without
        // re-sorting client-side.
        let pinned   = viewModel.subjects.filter { $0.isPinned }
        let unpinned = viewModel.subjects.filter { !$0.isPinned }
        return VStack(alignment: .leading, spacing: 0) {
            subjectsSectionHeader
            // "All Notes" — kept as the first row so the cross-subject
            // view stays reachable. Italicised so it reads as a meta
            // entry rather than a real subject.
            allNotesRow
            // Sibling meta entry — opens AllSubjectsView, the file-
            // system style multi-select surface for bulk subject ops.
            allSubjectsRow
            ForEach(pinned) { subject in
                subjectRow(for: subject)
            }
            // Hairline separator between pinned and unpinned groups.
            // Only rendered when at least one subject is pinned —
            // an empty-pinned sidebar shows no extra rule.
            if !pinned.isEmpty && !unpinned.isEmpty {
                Rectangle()
                    .fill(theme.recessiveQuinary)
                    .frame(height: 0.5)
                    .padding(.horizontal, Self.horizontalInset)
                    .padding(.vertical, 6)
            }
            ForEach(unpinned) { subject in
                subjectRow(for: subject)
            }
        }
    }

    /// "subjects" label paired with an Edit / Done text button on the
    /// right. The button is hidden when there are no subjects yet —
    /// reordering and deleting both require existing rows.
    private var subjectsSectionHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text("subjects")
                .font(.system(size: 7.5, weight: .regular))
                .tracking(0.08)
                .textCase(.uppercase)
                .foregroundStyle(theme.recessiveQuaternary)
            Spacer(minLength: 0)
            if !viewModel.subjects.isEmpty {
                Button {
                    withAnimation(.ceciliasNotesSpring(CeciliasNotesSpring.snappy)) {
                        isEditingSubjects.toggle()
                    }
                } label: {
                    Text(isEditingSubjects ? "done" : "edit")
                        .font(.system(size: 9, weight: .regular))
                        .foregroundStyle(theme.recessiveTertiary)
                        .padding(.vertical, 2)
                        .padding(.horizontal, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Self.horizontalInset)
        .padding(.bottom, 8)
    }

    private var allNotesRow: some View {
        AllNotesListRow(
            viewModel: viewModel,
            countColor: theme.foregroundSubtle
        )
    }

    private var allSubjectsRow: some View {
        AllSubjectsListRow(
            viewModel: viewModel,
            countColor: theme.foregroundSubtle
        )
    }

    private var allQuizzesRow: some View {
        AllQuizzesListRow(
            viewModel: viewModel,
            countColor: theme.foregroundSubtle
        )
    }

    private func subjectRow(for subject: Subject) -> some View {
        SubjectListRow(
            subject: subject,
            viewModel: viewModel,
            countColor: theme.foregroundSubtle,
            isEditing: isEditingSubjects
        )
    }

#if os(macOS)
    private var macSmartListsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("smart lists")
                .font(.system(size: 7.5, weight: .regular))
                .tracking(0.08)
                .textCase(.uppercase)
                .foregroundStyle(theme.recessiveQuaternary)
                .padding(.horizontal, Self.horizontalInset)
                .padding(.bottom, 8)

            ForEach(MacSmartList.allCases) { list in
                MacSmartListRow(
                    list: list,
                    isSelected: viewModel.macSmartList == list,
                    viewModel: viewModel
                )
            }
        }
    }
#endif

    // MARK: Recent (context switcher)

    /// Single row at the bottom of the sidebar's scroll content that
    /// switches the grid into `.recent` context — the spec's default
    /// home view. Replaces the older "RECENT" section that listed
    /// individual recent notebooks; the grid is the canonical surface
    /// for that list now.
    private var recentContextRow: some View {
        // Grid-context rows must also unhighlight when a non-grid
        // surface is showing (trash, a selected quiz). Without
        // these guards, tapping "trash" leaves the previously
        // active context (recent / all notes / a subject) still
        // bolded — two rows look "selected" at once.
        let isSelected = viewModel.selectedContext == .recent
            && viewModel.selectedQuizID == nil
            && !viewModel.isShowingTrash
        return SidebarRow(
            isSelected: isSelected,
            onTap: {
                viewModel.clearMacSmartList()
                viewModel.selectedContext = .recent
            },
            accessibilityLabel: "Recently opened"
        ) {
            HStack(spacing: 0) {
                Text("recent")
                    .font(.system(size: 11, weight: isSelected ? .bold : .regular))
                    .foregroundStyle(isSelected ? theme.foreground : theme.recessivePrimary)
                Spacer(minLength: 0)
            }
        }
    }

    /// Permanent sidebar entry point to the Trash UI. Italic
    /// "trash" label paired with a live count badge from
    /// `LibraryViewModel.trashCount`. Selecting it sets
    /// `isShowingTrash`, which `LibraryView` reads to swap the
    /// notebook grid for `TrashView`. Mirrors the recessive style
    /// of `recentContextRow`.
    private var trashContextRow: some View {
        let isSelected = viewModel.isShowingTrash
        return SidebarRow(
            isSelected: isSelected,
            onTap: { viewModel.isShowingTrash = true },
            accessibilityLabel: viewModel.trashCount > 0
                ? "Trash, \(viewModel.trashCount) items"
                : "Trash"
        ) {
            HStack(spacing: 0) {
                Text("trash")
                    .font(.system(size: 11, weight: isSelected ? .bold : .regular).italic())
                    .foregroundStyle(isSelected ? theme.foreground : theme.recessivePrimary)
                Spacer(minLength: 0)
                if viewModel.trashCount > 0 {
                    Text("\(viewModel.trashCount)")
                        .font(.system(size: 9, weight: .regular))
                        .foregroundStyle(theme.foregroundSubtle)
                }
            }
        }
    }

    // MARK: Bottom

    private var bottomBar: some View {
        bottomBarContent
            // The sidebar is a fixed-position panel — it should
            // never reflow for any keyboard, floating or docked.
            // Unconditional `.ignoresSafeArea(.keyboard)` keeps
            // "+ new notebook" / "+ new subject" anchored at the
            // bottom of the sidebar regardless of keyboard state.
            .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    private var bottomBarContent: some View {
        VStack(spacing: 0) {
            sidebarDivider

            // "+ new notebook" — only visible when a specific subject
            // is selected. From `.recent` or `.allNotes` it would be
            // ambiguous which subject the new notebook would land in,
            // so the affordance is hidden until the user picks a
            // subject from the list above. "+ new subject" stays
            // visible always — subject creation is context-free.
            //
            // Read-only devices (iPhone) never see any of these
            // create affordances: the entire bottom bar's create
            // section is gated on `canCreateInLibrary`. The bar
            // itself still mounts so the iCloud status indicator
            // (if added later) keeps its anchor.
            if case .subject = viewModel.selectedContext,
               DeviceCapabilities.canCreateInLibrary {
                Button {
                    createNewNotebook()
                } label: {
                    Text("+ new notebook")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Self.horizontalInset)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                sidebarDivider
            }

            if DeviceCapabilities.canCreateInLibrary {
                // "+ new quiz" — sits directly above "+ new subject".
                // Opens the three-step builder sheet (presented by
                // `LibraryView`).
                Button {
                    viewModel.isShowingQuizBuilder = true
                } label: {
                    Text("+ new quiz")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Self.horizontalInset)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                sidebarDivider

                Button {
                    viewModel.createSubject()
                } label: {
                    Text("+ new subject")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Self.horizontalInset)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                sidebarDivider
            }

            HStack(spacing: 6) {
                iCloudStatusView(syncStatus: cloudSync.syncStatus)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Self.horizontalInset)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
    }

    private var sidebarDivider: some View {
        Rectangle()
            .fill(theme.recessiveQuinary)
            .frame(height: 0.5)
            .opacity(0.4)
            .padding(.horizontal, Self.horizontalInset)
    }

    /// Bridge for the "+ new notebook" button. The VM's
    /// `createNotebookWithFallback` handles the "no subject selected"
    /// case by promoting the inferred subject; from `.subject(...)`
    /// it just routes to the existing creation flow.
    private func createNewNotebook() {
        viewModel.createNotebookWithFallback()
    }

    // MARK: Helpers

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 7.5, weight: .regular))
            .tracking(0.08)
            .textCase(.uppercase)
            .foregroundStyle(theme.recessiveQuaternary)
            .padding(.horizontal, Self.horizontalInset)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(theme.recessiveQuinary)
            .frame(height: 0.5)
            .opacity(0.4)
            .padding(.horizontal, Self.horizontalInset)
            .padding(.vertical, 12)
    }

}

// MARK: - Generic recessive row

/// A subject / All-Notes row with optional active-state treatment:
/// leading 1.5pt black rule + near-black promoted text, applied by the
/// parent via the `isSelected` flag. The row provides the tap target,
/// hover styling (none — this is recessive), and content-shape so taps
/// near the right edge still register.
private struct SidebarRow<Content: View>: View {
    let isSelected: Bool
    let onTap: () -> Void
    var accessibilityLabel: String?
    var accessibilityHint: String?
    @ViewBuilder var content: () -> Content
    @Environment(\.theme) private var theme

    var body: some View {
        let base = content()
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                if isSelected {
                    Rectangle()
                        .fill(theme.foreground)
                        .frame(width: 2)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)

        if let accessibilityLabel {
            base
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityHint(accessibilityHint ?? "")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        } else {
            base
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        }
    }
}

// MARK: - All Notes row

/// "all notes" entry at the top of the sidebar. Mirrors
/// `SubjectListRow` — owns its own SwiftData `@Query` for the count
/// badge so it stays live across creates / deletes / cross-session
/// writes without depending on `LibraryViewModel.refresh()`.
private struct AllNotesListRow: View {
    @ObservedObject var viewModel: LibraryViewModel
    let countColor: Color
    @Environment(\.theme) private var theme

    @Query(filter: #Predicate<Notebook> { $0.isDeleted == false && $0.deletedAt == nil })
    private var notebooks: [Notebook]

    private var isSelected: Bool {
        viewModel.selectedContext == .allNotes
            && viewModel.selectedQuizID == nil
            && !viewModel.isShowingTrash
    }

    var body: some View {
        SidebarRow(
            isSelected: isSelected,
            onTap: {
                viewModel.clearMacSmartList()
                viewModel.selectedContext = .allNotes
            },
            accessibilityLabel: A11y.subjectLabel(name: "All notes", notebookCount: notebooks.count)
        ) {
            HStack(spacing: 0) {
                Text("all notes")
                    .font(.system(size: 11, weight: isSelected ? .bold : .regular).italic())
                    .foregroundStyle(isSelected ? theme.foreground : theme.recessivePrimary)
                Spacer(minLength: 0)
                Text("\(notebooks.count)")
                    .font(.system(size: 9, weight: .regular))
                    .foregroundStyle(countColor)
            }
        }
        .dropDestination(for: Data.self) { items, _ in
            var landed = false
            for data in items {
                if let decoded = try? JSONDecoder().decode(NotebookTransferID.self, from: data) {
                    viewModel.moveNotebook(id: decoded.id, to: nil)
                    landed = true
                }
            }
            if landed { HapticManager.shared.dragReorderDropped() }
            return landed
        }
    }
}

// MARK: - Subject list row

/// Single sidebar row for one subject. Owns its own SwiftData
/// `@Query` so the count badge stays live with store changes — the
/// older approach (computing the count inside `SubjectSidebarView`'s
/// row body via a manual `storage.fetchNotebooks(...).count`) was
/// only re-evaluated when the parent view's `@Published subjects`
/// array changed, which produced a visible lag on app launch and
/// after cross-context creates.
private struct SubjectListRow: View {
    let subject: Subject
    @ObservedObject var viewModel: LibraryViewModel
    let countColor: Color
    let isEditing: Bool

    @Query private var notebooks: [Notebook]
    @Environment(\.theme) private var theme
    @State private var confirmDelete = false

    init(
        subject: Subject,
        viewModel: LibraryViewModel,
        countColor: Color,
        isEditing: Bool
    ) {
        self.subject     = subject
        self.viewModel   = viewModel
        self.countColor  = countColor
        self.isEditing   = isEditing

        let subjectId = subject.id
        _notebooks = Query(
            filter: #Predicate<Notebook> { notebook in
                notebook.subjectId == subjectId && notebook.isDeleted == false && notebook.deletedAt == nil
            }
        )
    }

    private var isSelected: Bool {
        viewModel.selectedContext == .subject(subject.id)
            && viewModel.selectedQuizID == nil
            && !viewModel.isShowingTrash
    }

    /// Drag payload for subject reorder. Distinct from
    /// `NotebookTransferID` so a single Data-typed drop destination
    /// on this row can route notebook-moves vs subject-reorders by
    /// trying each decode in turn.
    private var subjectDragData: Data {
        (try? JSONEncoder().encode(SubjectTransferID(subjectId: subject.id))) ?? Data()
    }

    var body: some View {
        SidebarRow(
            isSelected: isSelected,
            onTap: {
                #if DEBUG
                dlog("[Sidebar] subject tap id=\(subject.id) name=\(subject.name)")
                #endif
                viewModel.clearMacSmartList()
                viewModel.selectedContext = .subject(subject.id)
            },
            accessibilityLabel: A11y.subjectLabel(name: subject.name, notebookCount: notebooks.count),
            accessibilityHint: "Shows notebooks in this subject"
        ) {
            HStack(spacing: 4) {
                // Edit-mode delete affordance — a standard iOS red
                // minus circle that soft-deletes the subject and
                // returns the user to All Notes if the deleted one
                // was active.
                if isEditing {
                    Button {
                        confirmDelete = true
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(theme.danger)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete \(subject.name)")
                    .transition(.scale.combined(with: .opacity))
                }

                // Pinned indicator — small filled pin in the brand
                // accent. The icon is the *only* visual distinction
                // for pinned rows; no separate "Pinned" section label.
                if subject.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(theme.accent)
                }

                Circle()
                    .fill(Color(hex: subject.colorHex))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                // Inline rename when `viewModel.renamingSubjectId` matches.
                // Driven by the context-menu "Rename" action and the
                // auto-rename hand-off after a fresh `createSubject()`.
                // Without this branch the rename flag was set but nothing
                // surfaced the editor — the user saw no prompt and several
                // subjects ended up named "New Subject". See Reg 4.
                if viewModel.renamingSubjectId == subject.id {
                    SubjectInlineRename(
                        initialName: subject.name,
                        onCommit: { newName in
                            viewModel.renameSubject(subject, name: newName)
                            viewModel.renamingSubjectId = nil
                        },
                        onCancel: {
                            viewModel.renamingSubjectId = nil
                        }
                    )
                } else {
                    Text(subject.name.lowercased())
                        .font(.system(size: 11, weight: isSelected ? .bold : .regular))
                        .foregroundStyle(isSelected ? theme.foreground : theme.recessivePrimary)
                        .lineLimit(1)
                        #if os(macOS)
                        .onTapGesture(count: 2) {
                            viewModel.renamingSubjectId = subject.id
                        }
                        #endif
                }
                Spacer(minLength: 0)
                Text("\(notebooks.count)")
                    .font(.system(size: 9, weight: .regular))
                    .foregroundStyle(countColor)

                // Drag handle — always present, brighter + larger
                // in edit mode. The `.draggable` lives on the handle
                // so a long-press anywhere else on the row falls
                // through to the existing context menu and tap
                // gesture stays clean.
                subjectDragHandle
            }
        }
        // Single Data-typed drop destination dispatches by payload
        // kind: notebook ID → move into this subject (existing); a
        // subject ID → reorder (new). The decoders are mutually
        // exclusive on JSON keys so the first successful decode
        // wins.
        .dropDestination(for: Data.self) { items, _ in
            var landed = false
            for data in items {
                if let decoded = try? JSONDecoder().decode(NotebookTransferID.self, from: data) {
                    viewModel.moveNotebook(id: decoded.id, to: subject.id)
                    landed = true
                } else if let decoded = try? JSONDecoder().decode(SubjectTransferID.self, from: data) {
                    viewModel.reorderSubject(movedId: decoded.subjectId, before: subject.id)
                    landed = true
                }
            }
            if landed { HapticManager.shared.dragReorderDropped() }
            return landed
        }
        .contextMenu {
            Button {
                viewModel.togglePinSubject(subject)
            } label: {
                Label(
                    subject.isPinned ? "Unpin" : "Pin",
                    systemImage: subject.isPinned ? "pin.slash" : "pin"
                )
            }
            Button {
                viewModel.renamingSubjectId = subject.id
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Menu("Color") {
                ForEach(CeciliasNotesColorPresets.subjectColors, id: \.self) { hex in
                    Button {
                        viewModel.recolourSubject(subject, hex: hex)
                    } label: {
                        Label {
                            Text(subject.colorHex == hex ? "selected" : "")
                        } icon: {
                            Image(systemName: "circle.fill")
                                .foregroundStyle(Color(hex: hex))
                        }
                    }
                }
            }
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .confirmationDialog(
            "Delete \(subject.name)?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            if notebooks.isEmpty {
                Button("Delete Subject", role: .destructive) {
                    HapticManager.shared.destructiveConfirmed()
                    viewModel.deleteSubject(subject)
                }
            } else {
                Button("Move \(notebooks.count) Notebook\(notebooks.count == 1 ? "" : "s") to Unfiled") {
                    viewModel.deleteSubject(subject, moveNotebooksToUnfiled: true)
                }
                Button("Delete Subject and Notebooks", role: .destructive) {
                    HapticManager.shared.destructiveConfirmed()
                    viewModel.deleteSubject(subject)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if notebooks.isEmpty {
                Text("This subject is empty. It will be moved to trash.")
            } else {
                Text("Choose whether to keep the notebooks in Unfiled or delete them with the subject.")
            }
        }
    }

    /// 6-dot grip. Default rendering is recessive-quinary; edit mode
    /// bumps to recessive-secondary with a slightly larger dot to
    /// make the affordance "grabbable" without changing the row
    /// height. The handle is itself the drag origin.
    private var subjectDragHandle: some View {
        let dotSize: CGFloat = isEditing ? 2.5 : 2.0
        let dotColor: Color  = isEditing
            ? theme.recessiveSecondary
            : theme.recessiveQuinary
        return VStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2) {
                    Circle().frame(width: dotSize, height: dotSize)
                    Circle().frame(width: dotSize, height: dotSize)
                }
            }
        }
        .foregroundStyle(dotColor)
        .frame(width: 14, height: 14)
        .contentShape(Rectangle())
        .accessibilityLabel("Drag to reorder")
        .draggable(subjectDragData) {
            // Drag preview — minimal pill showing the subject name.
            Text(subject.name.lowercased())
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(theme.foreground)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(theme.surfaceElevated)
                        .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 2)
                )
                .onAppear { HapticManager.shared.dragReorderStarted() }
        }
    }
}

// MARK: - iCloud status indicator

struct iCloudStatusView: View {
    let syncStatus: CloudSyncManager.SyncStatus
    @Environment(\.theme) private var theme

    var body: some View {
        Image(systemName: symbolName)
            .font(.system(size: 11))
            .fontWeight(.regular)
            .foregroundStyle(symbolColor)
            .symbolEffect(.pulse, isActive: isPulsing)
            .ceciliasNotesAnimation(CeciliasNotesSpring.smooth, value: symbolName)
    }

    /// SF Symbol per the spec — green check for synced, blue pulsing
    /// arrow for syncing, grey slash for offline / waiting, orange
    /// warning for error.
    private var symbolName: String {
        switch syncStatus {
        case .disabled:          return "cloud"
        case .checking:          return "arrow.clockwise.icloud"
        case .upToDate:          return "checkmark.icloud"
        case .syncing:           return "arrow.clockwise.icloud"
        case .waitingForNetwork: return "cloud.slash"
        case .error:             return "exclamationmark.icloud"
        }
    }

    private var symbolColor: Color {
        switch syncStatus {
        case .disabled, .waitingForNetwork:
            return theme.recessiveTertiary
        case .checking, .syncing:
            return theme.accent
        case .upToDate:
            return Color(light: Color(hex: "#34c759"),
                         dark:  Color(hex: "#30d158"))
        case .error:
            return Color(light: Color(hex: "#ff9500"),
                         dark:  Color(hex: "#ff9f0a"))
        }
    }

    private var isPulsing: Bool {
        if case .syncing = syncStatus { return true }
        if case .checking = syncStatus { return true }
        return false
    }
}


// MARK: - Mac smart list row

#if os(macOS)
private struct MacSmartListRow: View {
    let list: MacSmartList
    let isSelected: Bool
    @ObservedObject var viewModel: LibraryViewModel
    @Environment(\.theme) private var theme

    var body: some View {
        SidebarRow(
            isSelected: isSelected,
            onTap: { viewModel.selectMacSmartList(list) },
            accessibilityLabel: "Smart list, \(list.label)",
            accessibilityHint: "Filters notebooks in the grid"
        ) {
            HStack(spacing: 6) {
                Image(systemName: list.systemImage)
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(isSelected ? theme.foreground : theme.recessiveTertiary)
                Text(list.label)
                    .font(.system(size: 11, weight: isSelected ? .bold : .regular))
                    .foregroundStyle(isSelected ? theme.foreground : theme.recessivePrimary)
                Spacer(minLength: 0)
            }
        }
    }
}
#endif

// MARK: - SubjectInlineRename

/// Inline text-field editor used by both flows that surface
/// `viewModel.renamingSubjectId`:
///   • Long-press → context-menu → "Rename"
///   • Fresh subject created via "+ New Subject" (auto-focused so
///     the user types the name without an extra tap).
///
/// Matches the inline-edit styling pattern used elsewhere in the
/// editor (small SF Pro, near-black foreground, hairline underline).
/// Commit on Return; cancel on Escape or focus loss with no edits.
private struct SubjectInlineRename: View {

    let initialName: String
    let onCommit: (String) -> Void
    let onCancel: () -> Void
    @Environment(\.theme) private var theme

    @State private var draft: String
    @FocusState private var focused: Bool

    init(
        initialName: String,
        onCommit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialName = initialName
        self.onCommit = onCommit
        self.onCancel = onCancel
        _draft = State(initialValue: initialName.lowercased())
    }

    var body: some View {
        TextField("subject name", text: $draft)
            .font(.system(size: 11, weight: .regular))
            .foregroundStyle(theme.foreground)
            .focused($focused)
            .submitLabel(.done)
            .onSubmit {
                let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { onCancel() } else { onCommit(trimmed) }
            }
            .onAppear {
                focused = true
#if os(iOS)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.selectAll(_:)),
                        to: nil, from: nil, for: nil
                    )
                }
#endif
            }
            .onChange(of: focused) { _, isFocused in
                // Focus-loss commits if there is content; cancels otherwise.
                guard !isFocused else { return }
                let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed == initialName {
                    onCancel()
                } else {
                    onCommit(trimmed)
                }
            }
    }
}

// MARK: - All subjects / quizzes meta rows

/// "all subjects" — bulk-ops surface paired with `allNotesRow`.
private struct AllSubjectsListRow: View {
    @ObservedObject var viewModel: LibraryViewModel
    let countColor: Color
    @Environment(\.theme) private var theme

    @Query(filter: #Predicate<Subject> { $0.isDeleted == false && $0.deletedAt == nil })
    private var subjects: [Subject]

    private var isSelected: Bool {
        viewModel.selectedContext == .allSubjects
            && viewModel.selectedQuizID == nil
            && !viewModel.isShowingTrash
    }

    var body: some View {
        SidebarRow(
            isSelected: isSelected,
            onTap: {
                viewModel.clearMacSmartList()
                viewModel.selectedContext = .allSubjects
            }
        ) {
            HStack(spacing: 0) {
                Text("all subjects")
                    .font(.system(size: 11, weight: isSelected ? .bold : .regular).italic())
                    .foregroundStyle(isSelected ? theme.foreground : theme.recessivePrimary)
                Spacer(minLength: 0)
                Text("\(subjects.count)")
                    .font(.system(size: 9, weight: .regular))
                    .foregroundStyle(countColor)
            }
        }
    }
}

/// "all quizzes" — bulk-ops surface for the quizzes section.
private struct AllQuizzesListRow: View {
    @ObservedObject var viewModel: LibraryViewModel
    let countColor: Color
    @Environment(\.theme) private var theme

    @Query(filter: #Predicate<Quiz> { $0.isArchived == false })
    private var quizzes: [Quiz]

    private var isSelected: Bool {
        viewModel.selectedContext == .allQuizzes
            && viewModel.selectedQuizID == nil
            && !viewModel.isShowingTrash
    }

    var body: some View {
        SidebarRow(
            isSelected: isSelected,
            onTap: { viewModel.selectedContext = .allQuizzes }
        ) {
            HStack(spacing: 0) {
                Text("all quizzes")
                    .font(.system(size: 11, weight: isSelected ? .bold : .regular).italic())
                    .foregroundStyle(isSelected ? theme.foreground : theme.recessivePrimary)
                Spacer(minLength: 0)
                Text("\(quizzes.count)")
                    .font(.system(size: 9, weight: .regular))
                    .foregroundStyle(countColor)
            }
        }
    }
}
