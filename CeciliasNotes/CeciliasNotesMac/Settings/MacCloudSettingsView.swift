import SwiftData
import SwiftUI

/// iCloud, and separately sending to a device nearby.
struct MacCloudSettingsView: View {
    @EnvironmentObject private var cloudSync: CloudSyncManager
    @Environment(\.theme) private var theme

    @State private var pendingDisable = false

    var body: some View {
        Form {
            Section {
                Toggle("Sync with iCloud", isOn: Binding(
                    get: { cloudSync.isEnabled },
                    set: { if $0 { cloudSync.setEnabled(true) } else { pendingDisable = true } }
                ))

                if cloudSync.needsReopen || isPaused {
                    HStack {
                        Text("Reopen Cecilia's Notes to finish.")
                            .foregroundStyle(theme.foregroundMuted)
                        Spacer()
                        Button("Reopen") { relaunchApp() }
                            .macSuppressFocusRing()
                    }
                } else if cloudSync.isEnabled {
                    LabeledContent("Status", value: statusLabel)
                    if let date = cloudSync.lastSyncedAt {
                        LabeledContent("Last synced") { Text(date, format: .relative(presentation: .named)) }
                    }
                    Button("Sync Now") { cloudSync.syncNow() }
                        .macSuppressFocusRing()
                }
            }

            Section {
                MacMultipeerPairingSection()
            } header: {
                Text("Send to iPad")
            } footer: {
                Text("Pair on the same Wi‑Fi to send pages to a nearby device. Separate from iCloud sync.")
            }

            Section("Merge conflicts") {
                MacCloudConflictSummary()
            }
        }
        .formStyle(.grouped)
        .macFormFocusChrome()
        .alert("Turn off iCloud sync?", isPresented: $pendingDisable) {
            Button("Cancel", role: .cancel) {}
            Button("Turn Off", role: .destructive) { cloudSync.setEnabled(false) }
        } message: {
            Text("Changes will stay on this Mac only.")
        }
    }

    /// Spawn a fresh instance, then terminate this one. The button
    /// says "Relaunch" — making the user quit by hand after a promise
    /// of relaunching reads as a broken button.
    private func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { _, _ in
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
    }

    /// It opened without iCloud after closing unexpectedly; the next time is normal.
    private var isPaused: Bool {
        cloudSync.isEnabled && CloudKitContainerState.status == .localOnlyFallback && !CloudKitContainerState.signedOut
    }

    private var statusLabel: String {
        switch cloudSync.syncStatus {
        case .disabled: return "Off"
        case .checking: return "Checking…"
        case .upToDate: return "Up to date"
        case .syncing: return "Syncing…"
        case .waitingForNetwork: return "Waiting for network"
        case .error(let reason): return reason
        }
    }
}

/// Compact conflict log — no wall of explanatory text.
private struct MacCloudConflictSummary: View {
    @State private var records: [SyncConflictLog.Record] = []
    @Environment(\.theme) private var theme

    var body: some View {
        Group {
            if records.isEmpty {
                Text("No recent merge conflicts")
                    .font(.caption)
                    .foregroundStyle(theme.foregroundSubtle)
            } else {
                ForEach(records.prefix(5)) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.notebookTitle)
                            .font(.subheadline)
                        Text(item.resolution)
                            .font(.caption)
                            .foregroundStyle(theme.foregroundSubtle)
                    }
                }
                Button("Clear History") {
                    SyncConflictLog.clear()
                    refresh()
                }
                .font(.caption)
                .macSuppressFocusRing()
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: .syncConflictLogChanged)) { _ in
            refresh()
        }
    }

    private func refresh() {
        records = SyncConflictLog.records
    }
}
