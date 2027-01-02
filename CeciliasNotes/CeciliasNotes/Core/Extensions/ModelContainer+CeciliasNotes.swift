import CloudKit
import Foundation
import os
import Security
import SQLite3
import SwiftData

/// Runtime visibility into whether the production ModelContainer
/// came up on the CloudKit path or fell back to a local-only
/// store. Read by the Library to surface a "your other devices'
/// notes won't appear here" banner when sync is silently disabled
/// — historically this only got logged in DEBUG, so a user on a
/// new iPhone install would see an empty library and no
/// explanation. Written exactly once during launch by
/// `ceciliasNotesContainer()`.
enum CloudKitContainerStatus: String {
    case uninitialized
    case privateDatabase
    /// CloudKit was expected but unavailable — the library shows the
    /// "iCloud sync unavailable" banner for this state only.
    case localOnlyFallback
    /// Local-only on purpose (user preference toggle or `-uiTesting`
    /// runs). No banner: the user asked for this, and during UI tests
    /// the banner shifts the library layout and swallows taps meant
    /// for the toolbar (it deep-links to system Settings).
    case localOnlyIntentional
}

enum CloudKitContainerState {
    /// The view layer reads this directly. `nonisolated(unsafe)`
    /// because writes only happen during launch (before any view
    /// can observe) and reads on the main actor afterwards.
    nonisolated(unsafe) static var status: CloudKitContainerStatus = .uninitialized
    /// Why it is `.localOnlyFallback`.
    nonisolated(unsafe) static var signedOut = false

    /// The iCloud Drive token is also missing when only iCloud Drive is off,
    /// and notes don't need that, so then the account itself is asked.
    nonisolated static func isSignedIn() -> Bool {
        if FileManager.default.ubiquityIdentityToken != nil { return true }
        #if DEBUG
        // Unsigned builds stop inside CloudKit.
        #if targetEnvironment(simulator)
        return false
        #elseif os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) != nil else { return false }
        #endif
        #endif
        // No answer in time is not a no: go by the last one.
        let key = "ceciliasnotes.icloud.signedIn", defaults = UserDefaults.standard
        let answer = OSAllocatedUnfairLock<Bool?>(initialState: nil), done = DispatchSemaphore(value: 0)
        CKContainer(identifier: "iCloud.app.ceciliasnotes").accountStatus { status, _ in
            let signedIn: Bool? = switch status {
            case .available, .temporarilyUnavailable: true
            case .noAccount, .restricted: false
            default: nil
            }
            if let signedIn { UserDefaults.standard.set(signedIn, forKey: key) }
            answer.withLock { $0 = signedIn }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
        return answer.withLock { $0 } ?? defaults.object(forKey: key) as? Bool ?? true
    }
}

extension ModelContainer {

    /// Production container backed by `ceciliasnotes.sqlite` in
    /// Application Support/CeciliasNotes/.
    ///
    /// CloudKit private database — schema audited for compatibility
    /// in Prompt 7 (every non-optional property has an inline
    /// default, every parent-child relationship has a matching
    /// `inverse:`). Conflict resolution is CloudKit's native
    /// last-write-wins; no custom merge logic.
    ///
    /// **Graceful fallback to local-only.** If the CloudKit
    /// container fails to register at runtime — entitlements
    /// missing, wrong container ID, user not signed into iCloud,
    /// device offline during first launch with sync enabled — we
    /// re-init the container with `cloudKitDatabase: .none` so the
    /// app never crashes at launch. The error is logged to the
    /// console only; the user just sees a non-syncing app and
    /// Settings → iCloud surfaces "sign in to iCloud to sync your
    /// notes" via `CloudSyncManager`.
    /// UserDefaults key for the user-controllable "disable SwiftData
    /// CloudKit sync" escape hatch. Toggled from Settings → iCloud
    /// → "Disable SwiftData CloudKit sync". When set, the container
    /// is initialised with `cloudKitDatabase: .none` regardless of
    /// the user's iCloud account state, sidestepping the chronic
    /// CloudKit-stuck-export scenario that pins the SwiftData
    /// metadata lock for the full sync round and freezes every
    /// mainContext read on the main runloop.
    ///
    /// Use case: a user whose CloudKit container has entered a
    /// stuck-export loop (same `com.apple.coredata.cloudkit.activity.export.<UUID>`
    /// retrying for days). Disabling the SwiftData CloudKit sync
    /// stops fighting that loop; their on-device data remains in
    /// the same `ceciliasnotes.sqlite` and survives the toggle.
    /// File-asset iCloud sync (media/audio via the ubiquity
    /// container) is unaffected — that's managed by
    /// `CloudSyncManager`.
    static let swiftDataCloudKitDisabledKey = "ceciliasnotes.swiftdata.cloudkitDisabled"
    static let dirtyLaunchStreakKey = "ceciliasnotes.swiftdata.dirtyLaunchStreak"

    /// Truncate the SQLite WAL log before SwiftData opens the store.
    /// Safe to call when the WAL sidecar is absent (no-op). Call from a
    /// background queue at launch — never on the main runloop.
    nonisolated static func truncateWALIfPresent(at storeURL: URL) {
        let walURL = URL(fileURLWithPath: storeURL.path + "-wal")
        guard FileManager.default.fileExists(atPath: walURL.path) else { return }
        let walSize = (try? FileManager.default.attributesOfItem(atPath: walURL.path)[.size] as? Int) ?? 0
        #if DEBUG
        dlog("[ModelContainer] WAL log present — sizeBytes=\(walSize)")
        #endif
        var db: OpaquePointer?
        if sqlite3_open(storeURL.path, &db) == SQLITE_OK {
            _ = sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
            sqlite3_close(db)
            #if DEBUG
            let newSize = (try? FileManager.default.attributesOfItem(atPath: walURL.path)[.size] as? Int) ?? 0
            dlog("[ModelContainer] WAL checkpoint(TRUNCATE) done — newSizeBytes=\(newSize)")
            #endif
        } else {
            #if DEBUG
            dlog("[ModelContainer] WAL checkpoint skipped — sqlite3_open failed")
            #endif
            sqlite3_close(db)
        }
    }

    static func ceciliasNotesContainer() throws -> ModelContainer {
        let storeURL = StorageService.ceciliasNotesDirectoryURL
            .appendingPathComponent("ceciliasnotes.sqlite")
        try FileManager.default.createDirectory(
            at: StorageService.ceciliasNotesDirectoryURL,
            withIntermediateDirectories: true
        )

        // WAL truncate before open — always, regardless of sidecar size.
        // Deferring large journals let SwiftData open against a multi-MB
        // WAL and wedge every mainContext read on relaunch. Run off the
        // main runloop; the caller may already have truncated in the
        // app delegate, in which case this is a fast no-op.
        DispatchQueue.global(qos: .userInitiated).sync {
            truncateWALIfPresent(at: storeURL)
        }

        // V6 = the active schema. Step 1 of the unified PageElement
        // migration: adds `PageElement` and 7 polymorphic content
        // entities alongside the existing V5 entities. The V5
        // entities stay in the V6 model list so the existing
        // rendering paths keep working through Steps 2-9. See
        // `CeciliasNotesSchemas.swift` for the duplicate-checksum
        // trap that forces single-version operation.
        let schema = Schema(versionedSchema: CeciliasNotesSchemaV6.self)

        // Under UI tests (`-uiTesting` launch arg) the app resets its
        // UserDefaults, so the user-preference key is always false.
        // But CloudKit's first-save handshake can hold the writer lock
        // long enough to freeze the main thread past the test's timeout
        // budget. Force local-only so tests get a deterministic, fast
        // store with no network dependency.
        var isUITesting = ProcessInfo.processInfo.arguments.contains("-uiTesting")
        // Unit-test hosts too: XCTest launches the real app as the
        // test host, without `-uiTesting`. CI runs tests with code
        // signing disabled, which strips the CloudKit entitlement —
        // the DEBUG `CKContainer(identifier:)` diagnostic below then
        // traps inside CloudKit and the runner dies before the first
        // test ("crashed before establishing connection"). Tests
        // should be hermetic anyway; force the local-only store.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil {
            isUITesting = true
        }
        #if DEBUG
        // Hermetic test launch (-CNHermeticRoot <dir>): throwaway local
        // store, no CloudKit (unsigned builds trap in CKContainer), and no
        // dirty-launch streak bump in the user's real defaults domain.
        if UserDefaults.standard.string(forKey: "CNHermeticRoot") != nil {
            isUITesting = true
        }
        #endif

        // Escape hatch 1: user-set preference. A chronic stuck
        // CloudKit export loop is an iOS-side bug we can't recover
        // from on our own, but the user can route around it by
        // turning the database sync off from Settings → iCloud.
        let disabledByUser = UserDefaults.standard.bool(
            forKey: swiftDataCloudKitDisabledKey
        )

        // Escape hatch 2: dirty-launch auto-fallback. If the
        // previous shutdown was abnormal (force-quit, watchdog kill,
        // crash) AND it had happened TWICE in a row, the most likely
        // cause is the launch itself wedging on a stuck CloudKit
        // sync. Open the container without CloudKit so the user can
        // at least reach the editor + Settings to toggle the
        // preference durably. A single dirty launch isn't enough —
        // a one-off force-quit during normal use shouldn't downgrade
        // sync. Two in a row means the recovery path is needed.
        let dirtyCountKey = dirtyLaunchStreakKey
        let dirtyStreak = UserDefaults.standard.integer(forKey: dirtyCountKey)
        let autoFallback = dirtyStreak >= 2
        // Bump the streak now — when launch completes cleanly the
        // app delegate clears it back to 0 (see CeciliasNotesAppDelegate).
        // Skip the bump during UI tests: XCTest kills the app process
        // abruptly (no background callback), which would leave the
        // streak at 1. A subsequent crashed-test can then push it to 2,
        // triggering the CloudKit auto-fallback on a real user's launch.
        if !isUITesting {
            // After one launch without iCloud, start over: sync must never
            // stay off by itself.
            UserDefaults.standard.set(autoFallback ? 0 : dirtyStreak + 1, forKey: dirtyCountKey)
        }

        // Signed out of iCloud: open the same notes without it. Apple's sync
        // erases the local copy at the next launch after signing out, along
        // with anything it had not uploaded yet.
        let signedOut = !isUITesting && !disabledByUser && !CloudKitContainerState.isSignedIn()
        if !isUITesting, !signedOut {
            StoreRecovery.keepCopyIfAccountChanged(storeURL)
        }

        if isUITesting || disabledByUser || autoFallback || signedOut {
            #if DEBUG
            if disabledByUser {
                dlog("[ModelContainer] SwiftData CloudKit sync DISABLED by user preference — opening with cloudKitDatabase: .none")
            } else {
                dlog("[ModelContainer] SwiftData CloudKit sync auto-disabled after \(dirtyStreak) consecutive dirty launches — opening with cloudKitDatabase: .none")
            }
            #endif
            // Deliberate local-only (test run / user toggle) is not a
            // failure — don't trigger the library's "iCloud sync
            // unavailable" banner. The dirty-launch auto-fallback IS
            // a failure state the user should see.
            CloudKitContainerState.status = (isUITesting || disabledByUser)
                ? .localOnlyIntentional
                : .localOnlyFallback
            CloudKitContainerState.signedOut = signedOut
            return try StoreRecovery.open(storeURL, schema: schema)
        }

        // First attempt: CloudKit private database. The container
        // identifier matches the iCloud capability provisioned in
        // the app's entitlements.
        let cloudConfig = ModelConfiguration(
            schema: schema,
            url: storeURL,
            cloudKitDatabase: .private("iCloud.app.ceciliasnotes")
        )
        CloudEvents.listen()
        do {
            let container = try ModelContainer(
                for: schema,
                configurations: cloudConfig
            )
            #if DEBUG
            // Diagnostic 4 — confirm the production container
            // actually came up on the CloudKit path (not silently
            // demoted to local-only by the catch branch below). The
            // CKContainer account-status check runs async; logs the
            // user's iCloud sign-in state so we know whether sync
            // even has the prerequisites to fire.
            dlog("[CloudKit] container initialised on private database (iCloud.app.ceciliasnotes)")
            CKContainer(identifier: "iCloud.app.ceciliasnotes").accountStatus { status, err in
                let label: String
                switch status {
                case .available:           label = "available"
                case .noAccount:           label = "noAccount (user not signed in)"
                case .restricted:          label = "restricted"
                case .couldNotDetermine:   label = "couldNotDetermine"
                case .temporarilyUnavailable: label = "temporarilyUnavailable"
                @unknown default:          label = "unknown(\(status.rawValue))"
                }
                dlog("[CloudKit] account status: \(label) err=\(err?.localizedDescription ?? "nil")")
            }
            #endif
            CloudKitContainerState.status = .privateDatabase
            return container
        } catch {
            // Local-only fallback. The Library reads
            // `CloudKitContainerState.status` and surfaces a
            // user-visible banner so a fresh iPhone install
            // missing iCloud sign-in / CloudKit entitlements
            // doesn't look like "the app has no data" — it
            // explains why other devices' notes aren't showing.
            CloudKitContainerState.status = .localOnlyFallback
            #if DEBUG
            dlog("[ModelContainer] CloudKit init failed, falling back to local: \(error)")
            dlog("[CloudKit] *** SYNC DISABLED *** container ran on local-only path; verify (1) iCloud + CloudKit capabilities in app target, (2) iCloud container 'iCloud.app.ceciliasnotes' exists in Apple Dev portal, (3) user signed into iCloud on device, (4) Cecilia's Notes toggle ON in Settings → Apple ID → iCloud")
            #endif
            return try StoreRecovery.open(storeURL, schema: schema)
        }
    }

    /// In-memory container for unit tests — no disk I/O, no CloudKit.
    /// Tracks whichever schema version the production container is
    /// on so test fixtures stay in sync.
    static func ceciliasNotesTestContainer() throws -> ModelContainer {
        let schema = Schema(versionedSchema: CeciliasNotesSchemaV6.self)
        let config = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: schema, configurations: config)
    }
}

extension ModelContext {
    /// Deletes an element and what it holds. The cascade rule alone leaves
    /// the content row (image data, text, ink) behind on iOS 17.
    func deleteElement(_ element: PageElement) {
        let held: [(any PersistentModel)?] = [
            element.strokeContent, element.imageContent, element.audioContent, element.textContent,
            element.stickyNoteContent, element.pdfPageContent, element.shapeContent, element.highlightContent,
        ]
        for case let content? in held { delete(content) }
        delete(element)
    }
}
