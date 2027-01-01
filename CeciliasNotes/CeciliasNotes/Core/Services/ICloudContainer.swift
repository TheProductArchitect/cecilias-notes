import Foundation
import os

/// The app's iCloud Drive folder.
///
/// `FileManager.url(forUbiquityContainerIdentifier:)` can take seconds the
/// first time on a device, and Apple says not to call it on the main thread.
/// Everything goes through here so it is asked once, in the background, and
/// remembered.
nonisolated enum ICloudContainer {

    private static let identifier = "iCloud.app.ceciliasnotes"

    private struct Cached: @unchecked Sendable {
        let token: any NSObjectProtocol
        let url: URL
    }
    private static let cache = OSAllocatedUnfairLock<Cached?>(initialState: nil)

    /// The folder if it is already known. Never waits.
    static var knownURL: URL? {
        // Nil when signed out; changes when the account does. Quick to read.
        guard let token = FileManager.default.ubiquityIdentityToken,
              let cached = cache.withLock({ $0 }), cached.token.isEqual(token) else { return nil }
        return cached.url
    }

    /// May wait on the system: for background work only.
    static func resolve() -> URL? {
        #if DEBUG
        if let slow = slowTestContainer() { return slow }
        #endif
        if let knownURL { return knownURL }
        guard let token = FileManager.default.ubiquityIdentityToken,
              let url = FileManager.default.url(forUbiquityContainerIdentifier: identifier) else { return nil }
        let found = Cached(token: token, url: url)
        cache.withLock { $0 = found }
        return url
    }

    /// For main-actor code: waits without blocking.
    static func url() async -> URL? {
        if let knownURL { return knownURL }
        return await Task.detached(priority: .userInitiated) { resolve() }.value
    }

    #if DEBUG
    /// Test aid: `-CNSlowICloud <seconds>` makes every lookup that slow and
    /// returns a temporary folder, since simulators have no iCloud account.
    /// Lookups made on the main thread are listed in `<CNStallLog>.main`.
    private static func slowTestContainer() -> URL? {
        let seconds = UserDefaults.standard.double(forKey: "CNSlowICloud")
        guard seconds > 0 else { return nil }
        if Thread.isMainThread, let path = UserDefaults.standard.string(forKey: "CNStallLog") {
            let stack = Thread.callStackSymbols.dropFirst(2).prefix(8).joined(separator: "\n")
            let old = (try? String(contentsOfFile: path + ".main", encoding: .utf8)) ?? ""
            try? (old + stack + "\n\n").write(toFile: path + ".main", atomically: true, encoding: .utf8)
        }
        Thread.sleep(forTimeInterval: seconds)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SlowICloud")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    #endif
}
