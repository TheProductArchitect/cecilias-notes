import Combine
import Foundation
import SwiftData

/// The one iCloud switch and the one iCloud status, for every screen.
/// Notes, photos, recordings and PDFs all travel with the notes database,
/// which uses iCloud or not from the moment the app opens; a change of the
/// switch takes effect the next time.
@MainActor
final class CloudSyncManager: ObservableObject {

    enum SyncStatus: Equatable {
        case disabled
        case checking
        case upToDate
        case syncing
        /// iCloud can't be reached; it goes on by itself later.
        case waitingForNetwork
        case error(String)
    }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var syncStatus: SyncStatus = .checking
    @Published private(set) var lastSyncedAt: Date?

    private static let lastSyncedKey = "ceciliasnotes.icloud.sync.lastSyncedAt"
    private let defaults = UserDefaults.standard
    private let events: CloudEvents
    private let container: () -> CloudKitContainerStatus
    private var watching: Set<AnyCancellable> = []

    init(events: CloudEvents = .shared, container: @escaping () -> CloudKitContainerStatus = { CloudKitContainerState.status }) {
        self.events = events
        self.container = container
        isEnabled = !UserDefaults.standard.bool(forKey: ModelContainer.swiftDataCloudKitDisabledKey)
        lastSyncedAt = defaults.object(forKey: Self.lastSyncedKey).flatMap { $0 as? TimeInterval }.map(Date.init(timeIntervalSince1970:))
        // After the change, not before it as `objectWillChange` alone would.
        events.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.refresh() }.store(in: &watching)
        fetchOldFiles()
        // The library is opened right after this is made.
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    /// Earlier versions could move notebook files to iCloud Drive. Where that
    /// was done they are still read from there, so they must be here.
    private func fetchOldFiles() {
        guard defaults.bool(forKey: "ceciliasnotes.icloud.sync.enabled") else { return }
        Task {
            guard let folder = await ICloudContainer.url()?.appendingPathComponent("Documents/Notebooks") else { return }
            await Task.detached(priority: .utility) {
                let fm = FileManager.default
                for item in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                    try? fm.startDownloadingUbiquitousItem(at: item)
                }
            }.value
        }
    }

    /// Turned on or off, but the open library still does the opposite.
    var needsReopen: Bool {
        switch container() {
        case .privateDatabase: return !isEnabled
        case .localOnlyIntentional: return isEnabled
        case .localOnlyFallback, .uninitialized: return false
        }
    }

    /// Why notes don't sync although the switch is on.
    static func reason(signedOut: Bool) -> String {
        signedOut ? "Sign in to iCloud to sync your notes."
            : "Sync is paused because the app closed unexpectedly. Reopen the app to resume."
    }

    func setEnabled(_ on: Bool) {
        defaults.set(!on, forKey: ModelContainer.swiftDataCloudKitDisabledKey)
        if on { defaults.set(0, forKey: ModelContainer.dirtyLaunchStreakKey) }
        isEnabled = on
        refresh()
    }

    /// iCloud chooses when to send; this hands it everything not yet saved.
    func syncNow() {
        let context = StorageService.shared.context
        if context.hasChanges { try? context.save() }
        refresh()
    }

    func refresh() {
        let status: SyncStatus
        if !isEnabled {
            status = .disabled
        } else {
            switch container() {
            case .uninitialized: status = .checking
            case .localOnlyFallback: status = .error(Self.reason(signedOut: CloudKitContainerState.signedOut))
            case .localOnlyIntentional: status = .disabled
            case .privateDatabase:
                switch events.trouble {
                case .message(let text): status = .error(text)
                case .offline: status = .waitingForNetwork
                case nil: status = events.working > 0 ? .syncing : events.finished ?? lastSyncedAt == nil ? .checking : .upToDate
                }
            }
        }
        if let finished = events.finished, finished != lastSyncedAt {
            lastSyncedAt = finished
            defaults.set(finished.timeIntervalSince1970, forKey: Self.lastSyncedKey)
        }
        if status != syncStatus { syncStatus = status }
    }
}
