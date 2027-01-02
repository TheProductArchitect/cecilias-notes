import CloudKit
import SwiftData
import XCTest
#if os(iOS)
@testable import CeciliasNotes
#else
@testable import CeciliasNotesMac
#endif

/// The switch and the status say what iCloud is really doing.
@MainActor
final class CloudSyncStatusMacTests: XCTestCase {
    private let keys = ["ceciliasnotes.icloud.sync.lastSyncedAt", ModelContainer.swiftDataCloudKitDisabledKey, ModelContainer.dirtyLaunchStreakKey]
    private var saved: [String: Any] = [:]
    override func setUp() async throws { for k in keys { saved[k] = UserDefaults.standard.object(forKey: k); UserDefaults.standard.removeObject(forKey: k) } }
    override func tearDown() async throws { for k in keys { UserDefaults.standard.set(saved[k], forKey: k) }; CloudKitContainerState.signedOut = false }

    func test_status_followsICloud() {
        let events = CloudEvents(), cloud = CloudSyncManager(events: events, container: { .privateDatabase })
        cloud.refresh(); XCTAssertEqual(cloud.syncStatus, .checking)
        func happens(_ trouble: CloudEvents.Trouble?, ended: Bool = true) { events.take(.upload, ended: ended ? Date() : nil, trouble: trouble); cloud.refresh() }
        happens(nil, ended: false); XCTAssertEqual(cloud.syncStatus, .syncing)
        happens(.message("refused")); XCTAssertEqual(cloud.syncStatus, .error("refused")); XCTAssertNil(cloud.lastSyncedAt, "a refusal is not a sync")
        happens(.offline); XCTAssertEqual(cloud.syncStatus, .waitingForNetwork)
        happens(nil); XCTAssertEqual(cloud.syncStatus, .upToDate); XCTAssertNotNil(cloud.lastSyncedAt)
        cloud.syncNow(); XCTAssertEqual(cloud.syncStatus, .upToDate)
    }

    func test_aDownload_doesNotHideAFailedUpload() {
        let events = CloudEvents()
        events.take(.upload, ended: Date(), trouble: .message("full"))
        events.take(.download, ended: Date(), trouble: nil)
        XCTAssertEqual(events.trouble, .message("full")); XCTAssertNil(events.finished)
        events.take(.upload, ended: Date(), trouble: nil)
        XCTAssertNil(events.trouble); XCTAssertNotNil(events.finished)
    }

    func test_switch_staysWhereItIsPut_andAsksToReopen() {
        var open = CloudKitContainerStatus.privateDatabase
        let cloud = CloudSyncManager(events: CloudEvents(), container: { open })
        XCTAssertTrue(cloud.isEnabled, "on from the start"); XCTAssertFalse(cloud.needsReopen)
        cloud.setEnabled(false); XCTAssertFalse(cloud.isEnabled); XCTAssertEqual(cloud.syncStatus, .disabled); XCTAssertTrue(cloud.needsReopen)
        open = .localOnlyIntentional
        let next = CloudSyncManager(events: CloudEvents(), container: { open })
        XCTAssertFalse(next.isEnabled); XCTAssertFalse(next.needsReopen)
        next.setEnabled(true); XCTAssertTrue(next.isEnabled); XCTAssertTrue(next.needsReopen)
    }

    /// What the pill says is what the settings and the menu say.
    func test_withoutICloud_everyPlaceSaysTheSame() {
        for signedOut in [true, false] {
            CloudKitContainerState.signedOut = signedOut
            let cloud = CloudSyncManager(events: CloudEvents(), container: { .localOnlyFallback }); cloud.refresh()
            XCTAssertEqual(cloud.syncStatus, .error(CloudSyncManager.reason(signedOut: signedOut)))
        }
    }

    func test_reasonsInsideAnErrorAreFound() {
        func partial(_ code: CKError.Code) -> NSError {
            NSError(domain: NSCocoaErrorDomain, code: 134_000, userInfo: [NSUnderlyingErrorKey: NSError(domain: CKErrorDomain, code: CKError.Code.partialFailure.rawValue,
                userInfo: [CKPartialErrorsByItemIDKey: [CKRecord.ID(recordName: "a"): NSError(domain: CKErrorDomain, code: code.rawValue)]])])
        }
        XCTAssertEqual(CloudEvents.describe(partial(.quotaExceeded)), .message("Your iCloud storage is full."))
        XCTAssertEqual(CloudEvents.describe(partial(.networkFailure)), .offline)
        guard case .message(let text) = CloudEvents.describe(partial(.invalidArguments)) else { return XCTFail() }
        XCTAssertTrue(text.contains("could not sync"))
    }
}
