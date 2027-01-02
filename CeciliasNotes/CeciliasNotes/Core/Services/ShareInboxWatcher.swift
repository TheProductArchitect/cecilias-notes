import Foundation
import UIKit

/// Watches the shared app-group `ShareInbox` folder for files
/// dropped in by the share extension and hands them off to the
/// main app for ingest. Mirrors the design of the iCloud-Inbox
/// `CeciliasNotesFileWatcher`, but reads from the synchronous
/// app-group container instead of an asynchronously-syncing
/// ubiquity container — files dropped by the extension show up
/// immediately, so a foreground-driven sweep is enough; no
/// NSMetadataQuery needed.
///
/// Lifecycle:
///   • Started from app launch with `start()`; the first sweep waits
///     for the library (`libraryDidAppear()`).
///   • Sweeps on `UIApplication.didBecomeActiveNotification` so a
///     file shared while the app was in the background is picked up
///     the moment the user returns.
///
/// Ingest routing:
///   • `.pdf` → posts `.shareInboxPDFArrived` with the file URL.
///     LibraryView observes and presents the PDF page picker.
///   • image extensions → posts `.shareInboxImageArrived` with the
///     file URL. The existing image-import path takes over.
///   • `.cnshare` → text / URL quick-capture JSON from the share
///     extension → `.shareInboxCaptureArrived`.
///
/// After a successful ingest the watcher deletes the file so the
/// next sweep doesn't re-process it.
@MainActor
final class ShareInboxWatcher {

    static let shared = ShareInboxWatcher()
    private init() {}

    private static let appGroupID = "group.app.ceciliasnotes"
    private static let inboxFolderName = "ShareInbox"

    private var didStart = false
    private var libraryIsReady = false
    /// Archives whose import is still running. Every foreground event
    /// sweeps the inbox, and a large archive takes seconds to import —
    /// a second sweep in that window imported the same file again and
    /// left two copies of the notebook.
    private var importingArchives: Set<String> = []

    func start() {
        guard !didStart else { return }
        didStart = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    /// Call once the library is on screen. It presents the pickers, so
    /// anything announced earlier (during the splash) would be missed.
    func libraryDidAppear() {
        libraryIsReady = true
        sweepNow()
    }

    @objc private func handleDidBecomeActive() {
        sweepNow()
    }

    /// Files stay here, however old, until they are imported or cancelled:
    /// the share sheet has already told the user they are saved.
    func sweepNow() {
        guard libraryIsReady, let inbox = inboxURL() else { return }
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: inbox,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        // Each PDF or image needs its own picker, so offer one at a time,
        // after any links and text (those open a note straight away).
        // The library asks for the next one when it is free again.
        let hasCaptures = contents.contains { $0.pathExtension.lowercased() == "cnshare" }
        var offeredPicker = hasCaptures
        for file in contents {
            let ext = file.pathExtension.lowercased()
            switch ext {
            case "pdf":
                guard !offeredPicker else { continue }
                offeredPicker = true
                NotificationCenter.default.post(
                    name: .shareInboxPDFArrived,
                    object: nil,
                    userInfo: ["fileURL": file]
                )
            case "png", "jpg", "jpeg", "heic", "heif":
                guard !offeredPicker else { continue }
                offeredPicker = true
                NotificationCenter.default.post(
                    name: .shareInboxImageArrived,
                    object: nil,
                    userInfo: ["fileURL": file]
                )
            case "cnshare":
                NotificationCenter.default.post(
                    name: .shareInboxCaptureArrived,
                    object: nil,
                    userInfo: ["fileURL": file]
                )
            case "ceciliabook":
                // Full-fidelity archive shared into the extension
                // (see ShareViewController.ingestURL's file detour).
                // Import as a fresh editable copy, then OPEN it —
                // previously we only imported and deep-linked to
                // `ceciliasnotes://library`, so tapping "Cecilia's
                // Notes" in the share sheet dumped the notebook into
                // the library without ever opening it.
                let key = file.lastPathComponent
                guard importingArchives.insert(key).inserted else { continue }
                Task { @MainActor in
                    defer { self.importingArchives.remove(key) }
                    if let nb = await NotebookArchiveIO.importArchive(from: file) {
                        MultipeerNotebookHint.broadcastNotebookChanged(notebookId: nb.id)
                        NotificationCenter.default.post(
                            name: .ceciliasNotesOpenNotebook,
                            object: nil,
                            userInfo: [CeciliasNotesIntentKeys.notebookId: nb.id]
                        )
                        self.consume(file)
                        return
                    }
                    // Keep the file if the device is full: it can work later.
                    guard NotebookArchiveIO.canRead(file) == false else { return }
                    self.consume(file)
                    NotificationCenter.default.post(name: .shareInboxProblem, object: DeepLinkRouter.unreadableNotebook)
                }
            default:
                // Unknown payload — leave it alone so we don't
                // silently drop the user's content. They can clear
                // the inbox via app reinstall if it ever piles up.
                continue
            }
        }
    }

    /// Called by the consumer once it's finished with the file so
    /// the next sweep doesn't see it again. Centralised here so the
    /// "delete" step lives next to the "read" step.
    func consume(_ fileURL: URL) {
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// UI tests only: start with an empty inbox.
    func removeAll() {
        guard let inbox = inboxURL() else { return }
        try? FileManager.default.removeItem(at: inbox)
    }

    private func inboxURL() -> URL? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: Self.appGroupID
        ) else { return nil }
        return container.appendingPathComponent(
            Self.inboxFolderName,
            isDirectory: true
        )
    }
}

extension Notification.Name {
    static let shareInboxPDFArrived = Notification.Name("ShareInbox.pdfArrived")
    static let shareInboxImageArrived = Notification.Name("ShareInbox.imageArrived")
    /// `object` is the sentence to show.
    static let shareInboxProblem = Notification.Name("ShareInbox.problem")
    static let shareInboxCaptureArrived = Notification.Name("ShareInbox.captureArrived")
}
