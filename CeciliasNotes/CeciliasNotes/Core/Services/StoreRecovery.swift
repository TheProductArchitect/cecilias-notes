import Foundation
import SQLite3
import SwiftData

/// Why the library could not be opened. The notes are still on the device.
enum StorageProblem: Error {
    /// No space left.
    case full
    /// Still locked since it was switched on, or otherwise not readable now.
    case unavailable
}

/// Opens the library without ever deleting it. A library that cannot be read
/// because the device is full or locked is left alone; one that is damaged, or
/// from an incompatible version, is moved aside and kept.
nonisolated enum StoreRecovery {

    static func open(_ storeURL: URL, schema: Schema) throws -> ModelContainer {
        func attempt() throws -> ModelContainer {
            try ModelContainer(
                for: schema,
                configurations: ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)
            )
        }
        if let container = try? attempt() { return container }
        if let problem = problem(at: storeURL) { throw problem }
        // Once more, in case it was momentary.
        if let container = try? attempt() { return container }
        do {
            try setAside(storeURL)
            return try attempt()
        } catch {
            throw problem(at: storeURL) ?? .unavailable
        }
    }

    /// Nil when the file can be read, or is damaged: waiting won't help then.
    static func problem(at storeURL: URL) -> StorageProblem? {
        if let free = StorageSpace.available(at: storeURL.deletingLastPathComponent()), free < 2_000_000 { return .full }
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return nil }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        var code = sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READONLY, nil)
        if code == SQLITE_OK {
            code = sqlite3_exec(db, "SELECT count(*) FROM sqlite_master;", nil, nil, nil)
        }
        switch code & 0xff {
        case SQLITE_OK, SQLITE_CORRUPT, SQLITE_NOTADB: return nil
        case SQLITE_FULL: return .full
        default: return .unavailable
        }
    }

    /// Signing in to a different iCloud account replaces the notes on the device
    /// with that account's. Keep a copy first. (On these disks a copy takes no
    /// space until the original changes.) The two latest are kept.
    static func keepCopyIfAccountChanged(_ storeURL: URL, defaults: UserDefaults = .standard,
                                         account: Any? = FileManager.default.ubiquityIdentityToken) {
        let key = "ceciliasnotes.icloud.account"
        guard let account, let now = try? NSKeyedArchiver.archivedData(withRootObject: account, requiringSecureCoding: false) else { return }
        let before = defaults.data(forKey: key)
        defer { defaults.set(now, forKey: key) }
        guard let before, before != now else { return }
        let fm = FileManager.default
        let folder = storeURL.deletingLastPathComponent(), copies = folder.appendingPathComponent("AccountCopies")
        let copy = copies.appendingPathComponent(String(Int(Date().timeIntervalSince1970)))
        try? fm.createDirectory(at: copy, withIntermediateDirectories: true)
        for item in files(of: storeURL) { try? fm.copyItem(at: folder.appendingPathComponent(item), to: copy.appendingPathComponent(item)) }
        let old = ((try? fm.contentsOfDirectory(atPath: copies.path)) ?? []).sorted().dropLast(2)
        for name in old { try? fm.removeItem(at: copies.appendingPathComponent(name)) }
    }

    static func hasKeptLibraries(in folder: URL) -> Bool {
        ["Kept", "AccountCopies"].contains {
            !((try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent($0).path)) ?? []).isEmpty
        }
    }

    private static func files(of storeURL: URL) -> [String] {
        let name = storeURL.lastPathComponent
        return [name + "-wal", name + "-shm", name + "-journal",
                ".\(storeURL.deletingPathExtension().lastPathComponent)_SUPPORT", name]
    }

    /// Moves the library, with its journal and attachments, to a dated folder.
    static func setAside(_ storeURL: URL) throws {
        let fm = FileManager.default
        let folder = storeURL.deletingLastPathComponent()
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let kept = folder.appendingPathComponent("Kept/\(stamp)-\(UUID().uuidString.prefix(4))")
        try fm.createDirectory(at: kept, withIntermediateDirectories: true)
        for item in files(of: storeURL) {
            let from = folder.appendingPathComponent(item)
            if fm.fileExists(atPath: from.path) { try fm.moveItem(at: from, to: kept.appendingPathComponent(item)) }
        }
    }
}
