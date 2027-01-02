import CloudKit
import Combine
import CoreData

/// What iCloud itself reports about the notes: each upload and download,
/// and why one failed.
@MainActor
final class CloudEvents: ObservableObject {
    static let shared = CloudEvents()

    enum Kind { case setup, upload, download }

    enum Trouble: Equatable {
        case offline
        case message(String)
    }

    @Published private(set) var working = 0
    /// Downloads can work while uploads fail, so each keeps its own.
    @Published private var troubles: [Kind: Trouble] = [:]
    var trouble: Trouble? { troubles[.upload] ?? troubles[.download] ?? troubles[.setup] }
    @Published private(set) var finished: Date?

    /// Called before the library opens, so the first event is not missed.
    nonisolated static func listen() { listening }

    nonisolated private static let listening: Void = { _ = NotificationCenter.default.addObserver(
        forName: NSPersistentCloudKitContainer.eventChangedNotification, object: nil, queue: .main
    ) { note in
        guard let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
            as? NSPersistentCloudKitContainer.Event else { return }
        let ended = event.endDate
        let kind: Kind = switch event.type {
        case .export: .upload
        case .import: .download
        default: .setup
        }
        let trouble = event.succeeded ? nil : event.error.map(describe) ?? .message("iCloud could not sync. Your notes are safe on this device.")
        MainActor.assumeIsolated { shared.take(kind, ended: ended, trouble: trouble) }
    } }()

    func take(_ kind: Kind, ended: Date?, trouble: Trouble?) {
        guard let ended else { working += 1; return }
        working = max(0, working - 1)
        troubles[kind] = trouble
        if kind != .setup, self.trouble == nil { finished = ended }
    }

    nonisolated static func describe(_ error: Error) -> Trouble {
        let codes = codes(in: error as NSError)
        if codes.contains(.quotaExceeded) { return .message("Your iCloud storage is full.") }
        if codes.contains(.notAuthenticated) || codes.contains(.accountTemporarilyUnavailable) {
            return .message("Sign in to iCloud again in your device's settings.")
        }
        if !codes.isDisjoint(with: [.networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy]) {
            return .offline
        }
        let error = error as NSError
        return .message("iCloud could not sync (\(error.domain == CKErrorDomain ? "CK" : error.domain) \(error.code)). Your notes are safe on this device.")
    }

    /// The reasons inside an error, which is often one "some items failed".
    nonisolated private static func codes(in error: NSError, depth: Int = 0) -> Set<CKError.Code> {
        guard depth < 4 else { return [] }
        var found: Set<CKError.Code> = []
        if error.domain == CKErrorDomain, let code = CKError.Code(rawValue: error.code) { found.insert(code) }
        let parts = (error.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Any])?.values.compactMap { $0 as? NSError } ?? []
        for part in parts + [error.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap({ $0 }) {
            found.formUnion(codes(in: part, depth: depth + 1))
        }
        return found
    }
}
