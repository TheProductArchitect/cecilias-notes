import Combine
import SwiftData
import SwiftUI

/// Notices when the device is running out of space. Saving fails then, often
/// with nothing to see, so the app says so and saves again once there is room.
@MainActor
final class StorageSpace: ObservableObject {
    static let shared = StorageSpace()
    @Published private(set) var isLow = false
    nonisolated private static let enough: Int64 = 50_000_000

    nonisolated static func available(at url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        // The second counts what the system can clear away, but is 0 on some disks.
        let free = [values.volumeAvailableCapacity.map(Int64.init), values.volumeAvailableCapacityForImportantUsage]
        return free.compactMap { $0 }.max()
    }

    func watch() async {
        while !Task.isCancelled {
            let low = await Task.detached(priority: .utility) {
                (Self.available(at: StorageService.ceciliasNotesDirectoryURL) ?? .max) < Self.enough
            }.value
            if isLow, !low { try? StorageService.shared.context.save() }
            if low != isLow { isLow = low }
            try? await Task.sleep(for: .seconds(low ? 3 : 15))
        }
    }
}

private var deviceName: String {
    #if os(macOS)
    "Mac"
    #else
    UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    #endif
}

private struct LowStorageBanner: ViewModifier {
    @ObservedObject private var space = StorageSpace.shared
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if space.isLow {
                    Text("Your \(deviceName) is almost full. Free up some space so your notes can be saved.")
                        .font(.system(size: 13, weight: .medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(theme.danger, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 16).padding(.bottom, 24)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("low-storage")
                }
            }
            .task { await space.watch() }
    }
}

extension View {
    func lowStorageBanner() -> some View { modifier(LowStorageBanner()) }
}

/// Shown instead of the library when it can't be opened.
struct StorageProblemView: View {
    let problem: StorageProblem
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: problem == .full ? "externaldrive.badge.exclamationmark" : "lock")
                .font(.system(size: 36, weight: .light))
            Text(problem == .full ? "Your \(deviceName) is full" : "Your notes can't be opened right now")
                .font(.system(size: 20, weight: .semibold))
            Text(problem == .full
                 ? "Your notes are still here. Free up some space, then open Cecilia's Notes again."
                 : "Your notes are still here. Unlock your \(deviceName), then open Cecilia's Notes again. If this keeps happening, restart it.")
                .font(.system(size: 15))
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(theme.foreground)
        .padding(32)
        .frame(maxWidth: 460, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        .background(theme.background)
        .accessibilityIdentifier("storage-problem")
    }
}
